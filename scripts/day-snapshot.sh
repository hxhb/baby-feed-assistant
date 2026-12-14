#!/usr/bin/env bash

# Composable deterministic single-day snapshot for Baby Feed interactive queries.
# Built on top of query-api.sh: resolves the target baby safely, prefers the
# backend's declarative /api/stats/day?include=... and /api/stats?includeHistory=false
# fast paths (with automatic fallback to concurrent atomic endpoints on older
# servers), converts UTC timestamps to Beijing time, aligns sleep metrics with
# the UI's wake-up-day (sleepCycleTrend) and bedtime-night (nightSleepTrend)
# semantics, and prunes null/redundant fields.
#
# Usage:
#   bash day-snapshot.sh [--baby ID_OR_NAME] [--date YYYY-MM-DD] [--include LIST]
#
# Default --include: stats,feeding,health,sleep,growth
# Available sections: summary, stats, growth, feeding, health, diaper, ad, sleep, memo

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QUERY_API_SCRIPT="${BABY_FEED_QUERY_SCRIPT:-$SCRIPT_DIR/query-api.sh}"

python3 - "$QUERY_API_SCRIPT" "$@" <<'PYEOF'
import argparse
import calendar
import concurrent.futures
import json
import re
import subprocess
import sys
from datetime import date, datetime, timedelta, timezone
from typing import Any

BEIJING = timezone(timedelta(hours=8))
MAX_SLEEP_MINUTES = 24 * 60
VALID_SECTIONS = (
    "summary",
    "stats",
    "growth",
    "feeding",
    "health",
    "diaper",
    "ad",
    "sleep",
    "memo",
)
DEFAULT_SECTIONS = ("stats", "feeding", "health", "sleep", "growth")
DROP_RECORD_KEYS = {"baby", "babyId", "createdBy", "createdAt", "updatedAt"}
DAY_INCLUDE_KEYS = {"feeding", "health", "sleepSegments", "sleepCycle", "growth", "memo"}


def fail(message: str, code: int = 2) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(code)


def parse_iso(raw: Any) -> datetime | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    text = raw.strip()
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=BEIJING)
    return parsed.astimezone(BEIJING)


def fmt_beijing(raw: Any, target_date: str | None = None) -> str | None:
    dt = parse_iso(raw)
    if dt is None:
        return None
    if target_date and dt.date().isoformat() == target_date:
        return dt.strftime("%H:%M")
    return dt.strftime("%Y-%m-%d %H:%M")


def fmt_beijing_full(raw: Any) -> str | None:
    dt = parse_iso(raw)
    if dt is None:
        return None
    return dt.strftime("%Y-%m-%d %H:%M")


def add_months(source: date, months: int) -> date:
    absolute_month = source.year * 12 + source.month - 1 + months
    year, month_zero = divmod(absolute_month, 12)
    month = month_zero + 1
    day = min(source.day, calendar.monthrange(year, month)[1])
    return date(year, month, day)


def calc_age(birth_raw: Any, ref_date: date) -> str | None:
    dt = parse_iso(birth_raw)
    if dt is None:
        return None
    birth = dt.date()
    if ref_date < birth:
        return None
    months = (ref_date.year - birth.year) * 12 + ref_date.month - birth.month
    if add_months(birth, months) > ref_date:
        months -= 1
    anchor = add_months(birth, months)
    days = (ref_date - anchor).days
    years, remaining_months = divmod(months, 12)
    parts = []
    if years:
        parts.append(f"{years}岁")
    if remaining_months or not years:
        parts.append(f"{remaining_months}个月")
    if days or not parts:
        parts.append(f"{days}天")
    return "".join(parts)


def call_api(query_script: str, endpoint: str) -> Any:
    proc = subprocess.run(
        ["bash", query_script, "GET", endpoint],
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        raise RuntimeError(f"GET {endpoint} failed: {detail}")
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"GET {endpoint} returned invalid JSON: {exc}") from exc


def fetch_parallel(query_script: str, requests_map: dict[str, str]) -> tuple[dict[str, Any], dict[str, str]]:
    if not requests_map:
        return {}, {}
    responses: dict[str, Any] = {}
    errors: dict[str, str] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(requests_map))) as executor:
        futures = {
            executor.submit(call_api, query_script, endpoint): key
            for key, endpoint in requests_map.items()
        }
        for future in concurrent.futures.as_completed(futures):
            key = futures[future]
            try:
                responses[key] = future.result()
            except Exception as exc:  # noqa: BLE001
                errors[key] = str(exc)
    return responses, errors


def prune_record(record: dict[str, Any], target_date: str) -> dict[str, Any]:
    cleaned: dict[str, Any] = {}
    for key, value in record.items():
        if key in DROP_RECORD_KEYS or value is None:
            continue
        if key == "toothEruptions" and value == []:
            continue
        cleaned[key] = value

    if "startTime" in cleaned:
        cleaned["timeBeijing"] = fmt_beijing(cleaned["startTime"], target_date)
        cleaned["startTimeBeijing"] = fmt_beijing_full(cleaned["startTime"])
    if "endTime" in cleaned:
        cleaned["endTimeBeijing"] = fmt_beijing_full(cleaned["endTime"])
    if "recordedAt" in cleaned:
        cleaned["timeBeijing"] = fmt_beijing(cleaned["recordedAt"], target_date)
        cleaned["recordedAtBeijing"] = fmt_beijing_full(cleaned["recordedAt"])
    if "sleepStartTime" in cleaned:
        cleaned["sleepStartBeijing"] = fmt_beijing_full(cleaned["sleepStartTime"])
    if "sleepEndTime" in cleaned:
        cleaned["sleepEndBeijing"] = fmt_beijing_full(cleaned["sleepEndTime"])
    if "scheduledAt" in cleaned:
        cleaned["scheduledAtBeijing"] = fmt_beijing_full(cleaned["scheduledAt"])
    if "dueDate" in cleaned:
        cleaned["dueDateBeijing"] = fmt_beijing_full(cleaned["dueDate"])
    return cleaned


def find_active_ongoing_sleep(health_rows: list[dict[str, Any]], now_dt: datetime) -> dict[str, Any] | None:
    """Mirror lib/sleep-trend.ts findActiveOngoingSleep: ignore ghost open sleeps
    superseded by a later-ending completed sleep or older than 24 hours."""
    now_ts = now_dt.timestamp()
    completed_bounds: list[tuple[float, float]] = []
    for row in health_rows:
        if row.get("type") != "SLEEP":
            continue
        start_dt = parse_iso(row.get("sleepStartTime"))
        end_dt = parse_iso(row.get("sleepEndTime"))
        if start_dt is None or end_dt is None:
            continue
        s_ts, e_ts = start_dt.timestamp(), end_dt.timestamp()
        if e_ts <= s_ts:
            continue
        if round((e_ts - s_ts) / 60) > MAX_SLEEP_MINUTES:
            continue
        completed_bounds.append((s_ts, e_ts))

    latest: tuple[float, dict[str, Any]] | None = None
    for row in health_rows:
        if row.get("type") != "SLEEP" or row.get("sleepEndTime") is not None:
            continue
        start_dt = parse_iso(row.get("sleepStartTime"))
        if start_dt is None:
            continue
        s_ts = start_dt.timestamp()
        if s_ts >= now_ts:
            continue
        if round((now_ts - s_ts) / 60) > MAX_SLEEP_MINUTES:
            continue
        if any(cs <= now_ts and ce > s_ts for cs, ce in completed_bounds):
            continue
        if latest is None or s_ts > latest[0]:
            latest = (
                s_ts,
                {
                    "id": row.get("id"),
                    "startTime": row.get("sleepStartTime"),
                    "startTimeBeijing": fmt_beijing_full(row.get("sleepStartTime")),
                },
            )
    return latest[1] if latest is not None else None


def shape_sleep_cycle(cycle: dict[str, Any] | None) -> dict[str, Any] | None:
    if not isinstance(cycle, dict):
        return None
    out: dict[str, Any] = {
        "date": cycle.get("date"),
        "nightDate": cycle.get("nightDate"),
        "nightMinutes": cycle.get("nightMinutes", 0),
        "nightSegmentCount": cycle.get("nightSegmentCount", 0),
        "daytimeMinutes": cycle.get("daytimeMinutes", 0),
        "daytimeCount": cycle.get("daytimeCount", 0),
        "totalMinutes": cycle.get("totalMinutes", 0),
        "sleepCount": cycle.get("sleepCount", 0),
        "nightCrossesMidnight": bool(cycle.get("nightCrossesMidnight")),
        "isNightOngoing": bool(cycle.get("isNightOngoing")),
        "isIncomplete": bool(cycle.get("isIncomplete")),
    }
    if cycle.get("nightBedtime"):
        out["nightBedtimeBeijing"] = fmt_beijing_full(cycle["nightBedtime"])
    if cycle.get("nightWakeTime"):
        out["nightWakeTimeBeijing"] = fmt_beijing_full(cycle["nightWakeTime"])
    return out


def shape_night_sleep(night: dict[str, Any] | None) -> dict[str, Any] | None:
    if not isinstance(night, dict):
        return None
    segments = []
    for seg in night.get("segments") or []:
        item: dict[str, Any] = {
            "id": seg.get("id"),
            "startTimeBeijing": fmt_beijing_full(seg.get("startTime")),
            "endTimeBeijing": fmt_beijing_full(seg.get("endTime")),
            "durationMinutes": seg.get("durationMinutes"),
            "beforeMidnightMinutes": seg.get("beforeMidnightMinutes"),
            "afterMidnightMinutes": seg.get("afterMidnightMinutes"),
            "crossesMidnight": bool(seg.get("crossesMidnight")),
        }
        if seg.get("quality") is not None:
            item["quality"] = seg["quality"]
        if seg.get("notes") is not None:
            item["notes"] = seg["notes"]
        segments.append(item)
    return {
        "nightDate": night.get("nightDate"),
        "bedtimeBeijing": fmt_beijing_full(night.get("bedtime")),
        "wakeTimeBeijing": fmt_beijing_full(night.get("wakeTime")),
        "totalMinutes": night.get("totalMinutes", 0),
        "beforeMidnightMinutes": night.get("beforeMidnightMinutes", 0),
        "afterMidnightMinutes": night.get("afterMidnightMinutes", 0),
        "segmentCount": night.get("segmentCount", len(segments)),
        "wakeGapMinutes": night.get("wakeGapMinutes", 0),
        "crossesMidnight": bool(night.get("crossesMidnight")),
        "isOngoing": bool(night.get("isOngoing")),
        "segments": segments,
    }


def shape_sleep(
    sleep_summary: dict[str, Any],
    health_rows: list[dict[str, Any]] | None,
    target_date: str,
    cycle_row: dict[str, Any] | None,
    night_row: dict[str, Any] | None,
    active_ongoing_from_api: dict[str, Any] | None,
    now_dt: datetime,
) -> dict[str, Any]:
    segments = []
    for seg in sleep_summary.get("segments") or []:
        item = {
            "id": seg.get("id"),
            "sleepStartBeijing": fmt_beijing_full(seg.get("sleepStart")),
            "sleepEndBeijing": fmt_beijing_full(seg.get("sleepEnd")),
            "segmentStartBeijing": fmt_beijing(seg.get("segmentStart"), target_date),
            "segmentEndBeijing": fmt_beijing(seg.get("segmentEnd"), target_date),
            "segmentMinutes": seg.get("segmentMinutes"),
            "isFullRecord": seg.get("isFullRecord"),
        }
        if seg.get("quality") is not None:
            item["quality"] = seg["quality"]
        if seg.get("note") is not None:
            item["note"] = seg["note"]
        segments.append(item)

    natural_day: dict[str, Any] = {
        "date": sleep_summary.get("date") or target_date,
        "totalMinutes": sleep_summary.get("totalMinutes", 0),
        "count": sleep_summary.get("count", len(segments)),
        "segments": segments,
    }

    if isinstance(active_ongoing_from_api, dict) and active_ongoing_from_api.get("startTime"):
        active_ongoing = {
            "id": active_ongoing_from_api.get("id"),
            "startTime": active_ongoing_from_api.get("startTime"),
            "startTimeBeijing": fmt_beijing_full(active_ongoing_from_api.get("startTime")),
        }
    elif health_rows is not None:
        active_ongoing = find_active_ongoing_sleep(health_rows, now_dt)
    else:
        active_ongoing = None

    result: dict[str, Any] = {}
    shaped_cycle = shape_sleep_cycle(cycle_row)
    if shaped_cycle is not None:
        result["cycle"] = shaped_cycle
    shaped_night = shape_night_sleep(night_row)
    if shaped_night is not None:
        result["night"] = shaped_night
    result["naturalDay"] = natural_day
    if active_ongoing is not None:
        result["activeOngoingSleep"] = active_ongoing
    return result


def shape_growth_from_included(growth_data: dict[str, Any]) -> dict[str, Any]:
    growth: dict[str, Any] = {"latestWeight": None, "latestHeight": None}
    w = growth_data.get("latestWeight")
    if isinstance(w, dict):
        growth["latestWeight"] = {
            "date": w.get("date"),
            "weight": w.get("weight"),
            "recordedAtBeijing": fmt_beijing_full(w.get("recordedAt")),
        }
    h = growth_data.get("latestHeight")
    if isinstance(h, dict):
        growth["latestHeight"] = {
            "date": h.get("date"),
            "height": h.get("height"),
            "recordedAtBeijing": fmt_beijing_full(h.get("recordedAt")),
        }
    return growth


def shape_growth_from_stats(stats_data: dict[str, Any]) -> dict[str, Any]:
    growth: dict[str, Any] = {"latestWeight": None, "latestHeight": None}
    weights = stats_data.get("weightTrend") or []
    if weights:
        w = weights[-1]
        growth["latestWeight"] = {
            "date": w.get("date"),
            "weight": w.get("weight"),
            "recordedAtBeijing": fmt_beijing_full(w.get("recordedAt")),
        }
    heights = stats_data.get("heightTrend") or []
    if heights:
        h = heights[-1]
        growth["latestHeight"] = {
            "date": h.get("date"),
            "height": h.get("height"),
            "recordedAtBeijing": fmt_beijing_full(h.get("recordedAt")),
        }
    return growth


def shape_growth_from_health(weights: list[dict[str, Any]], heights: list[dict[str, Any]]) -> dict[str, Any]:
    growth: dict[str, Any] = {"latestWeight": None, "latestHeight": None}
    if weights:
        w = weights[0]
        dt = parse_iso(w.get("recordedAt"))
        growth["latestWeight"] = {
            "date": dt.date().isoformat() if dt else None,
            "weight": w.get("weight"),
            "recordedAtBeijing": fmt_beijing_full(w.get("recordedAt")),
        }
    if heights:
        h = heights[0]
        dt = parse_iso(h.get("recordedAt"))
        growth["latestHeight"] = {
            "date": dt.date().isoformat() if dt else None,
            "height": h.get("height"),
            "recordedAtBeijing": fmt_beijing_full(h.get("recordedAt")),
        }
    return growth


def format_baby_candidate(baby: dict[str, Any], ref_date: date) -> dict[str, Any]:
    birth_dt = parse_iso(baby.get("birthDate"))
    return {
        "id": baby.get("id"),
        "name": baby.get("name"),
        "gender": baby.get("gender"),
        "birthDate": birth_dt.date().isoformat() if birth_dt else baby.get("birthDate"),
        "age": calc_age(baby.get("birthDate"), ref_date),
    }


def resolve_baby(babies: list[dict[str, Any]], query: str | None, ref_date: date) -> tuple[str, dict[str, Any] | None, list[dict[str, Any]]]:
    candidates = [format_baby_candidate(b, ref_date) for b in babies]
    if not babies:
        return ("no_babies", None, [])
    if not query:
        if len(babies) == 1:
            return ("ok", candidates[0], candidates)
        return ("multiple_babies", None, candidates)

    needle = query.strip()
    for baby, cand in zip(babies, candidates):
        if baby.get("id") == needle:
            return ("ok", cand, candidates)

    exact_name = [cand for baby, cand in zip(babies, candidates) if (baby.get("name") or "").strip() == needle]
    if len(exact_name) == 1:
        return ("ok", exact_name[0], candidates)
    if len(exact_name) > 1:
        return ("ambiguous_baby", None, exact_name)

    lowered = needle.lower()
    partial = [cand for baby, cand in zip(babies, candidates) if lowered in (baby.get("name") or "").lower()]
    if len(partial) == 1:
        return ("ok", partial[0], candidates)
    if len(partial) > 1:
        return ("ambiguous_baby", None, partial)
    return ("baby_not_found", None, candidates)


def extract_cycle_and_night_from_stats(
    stats_data: dict[str, Any] | None, target_date_str: str
) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    if not isinstance(stats_data, dict):
        return None, None
    cycle_rows = stats_data.get("sleepCycleTrend") or []
    cycle_row = next((row for row in cycle_rows if row.get("date") == target_date_str), None)
    night_rows = stats_data.get("nightSleepTrend") or []
    night_row = None
    if cycle_row and cycle_row.get("nightDate"):
        night_row = next((entry for entry in night_rows if entry.get("nightDate") == cycle_row["nightDate"]), None)
    if night_row is None:
        night_row = next((entry for entry in night_rows if entry.get("nightDate") == target_date_str and entry.get("isOngoing")), None)
    return cycle_row, night_row


def main() -> None:
    query_script = sys.argv[1]
    parser = argparse.ArgumentParser(prog="day-snapshot.sh", add_help=True)
    parser.add_argument("--baby", default=None, help="Baby ID or name (auto-selected if only one baby exists)")
    parser.add_argument("--date", default=None, help="Beijing date YYYY-MM-DD (defaults to Beijing today)")
    parser.add_argument(
        "--include",
        default=",".join(DEFAULT_SECTIONS),
        help=f"Comma-separated sections from: {', '.join(VALID_SECTIONS)}",
    )
    ns = parser.parse_args(sys.argv[2:])

    now_dt = datetime.now(BEIJING)
    today_date = now_dt.date()
    today_str = today_date.isoformat()

    if ns.date is None:
        target_date = today_date
        target_date_str = today_str
    else:
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", ns.date):
            fail(f"invalid --date (expected YYYY-MM-DD): {ns.date}")
        try:
            target_date = date.fromisoformat(ns.date)
        except ValueError:
            fail(f"invalid calendar --date: {ns.date}")
        target_date_str = target_date.isoformat()

    sections: list[str] = []
    for raw_token in ns.include.split(","):
        token = raw_token.strip().lower()
        if not token:
            continue
        if token not in VALID_SECTIONS:
            fail(f"unknown --include section '{token}'; valid sections: {', '.join(VALID_SECTIONS)}")
        if token not in sections:
            sections.append(token)
    if not sections:
        fail("at least one --include section is required")

    try:
        babies = call_api(query_script, "/api/babies")
    except RuntimeError as exc:
        fail(str(exc), code=1)

    if not isinstance(babies, list):
        fail("unexpected /api/babies response (expected JSON array)", code=1)

    status, selected, candidates = resolve_baby(babies, ns.baby, target_date)
    if status != "ok" or selected is None:
        payload: dict[str, Any] = {
            "status": status,
            "date": target_date_str,
            "babies": candidates,
        }
        if ns.baby:
            payload["query"] = ns.baby
        print(json.dumps(payload, ensure_ascii=False))
        return

    baby_id = selected["id"]
    is_today = target_date_str == today_str
    section_set = set(sections)

    day_includes: list[str] = []
    if "feeding" in section_set:
        day_includes.append("feeding")
    if section_set & {"health", "diaper", "ad", "sleep"}:
        day_includes.append("health")
    if "sleep" in section_set:
        day_includes.append("sleepSegments")
        day_includes.append("sleepCycle")
    if "growth" in section_set:
        day_includes.append("growth")
    if "memo" in section_set:
        day_includes.append("memo")

    use_day_fast_path = (
        "summary" in section_set
        or "growth" in section_set
        or "sleep" in section_set
        or len(day_includes) >= 2
    )

    stats_ep = (
        f"/api/stats?babyId={baby_id}&days=1&includeHistory=false"
        if is_today
        else f"/api/stats?babyId={baby_id}&startDate={target_date_str}&endDate={target_date_str}&includeHistory=false"
    )

    primary_requests: dict[str, str] = {}
    if use_day_fast_path:
        day_ep = f"/api/stats/day?babyId={baby_id}&date={target_date_str}"
        if day_includes:
            day_ep += "&include=" + ",".join(day_includes)
        primary_requests["stats_day"] = day_ep
    if "stats" in section_set:
        primary_requests["stats"] = stats_ep

    if not use_day_fast_path:
        if "feeding" in section_set:
            primary_requests["feeding"] = f"/api/feeding?babyId={baby_id}&date={target_date_str}"
        if "health" in section_set:
            primary_requests["health"] = f"/api/health?babyId={baby_id}&date={target_date_str}"
        elif "diaper" in section_set:
            primary_requests["diaper"] = f"/api/health?babyId={baby_id}&type=DIAPER&date={target_date_str}"
        elif "ad" in section_set:
            primary_requests["ad"] = f"/api/health?babyId={baby_id}&type=AD_VITAMIN&date={target_date_str}"
        if "memo" in section_set:
            primary_requests["memo"] = f"/api/memo?babyId={baby_id}&completed=false&date={target_date_str}&rangeDays=1"

    responses, errors = fetch_parallel(query_script, primary_requests)

    stats_day_data: dict[str, Any] | None = None
    if use_day_fast_path:
        if "stats_day" in responses and isinstance(responses["stats_day"], dict):
            stats_day_data = responses["stats_day"]
        elif "stats_day" in errors and "summary" not in section_set:
            errors.pop("stats_day", None)

    if errors:
        fail("; ".join(errors.values()), code=1)

    fallback_requests: dict[str, str] = {}
    if use_day_fast_path:
        has_day_feeding = stats_day_data is not None and isinstance(stats_day_data.get("feeding"), list)
        has_day_health = stats_day_data is not None and isinstance(stats_day_data.get("health"), list)
        has_day_sleep = stats_day_data is not None and isinstance(stats_day_data.get("sleepSegments"), list)
        has_day_sleep_cycle = stats_day_data is not None and isinstance(stats_day_data.get("sleepCycle"), dict)
        has_day_growth = stats_day_data is not None and isinstance(stats_day_data.get("growth"), dict)
        has_day_memo = stats_day_data is not None and isinstance(stats_day_data.get("memo"), list)

        if "feeding" in section_set and not has_day_feeding:
            fallback_requests["feeding"] = f"/api/feeding?babyId={baby_id}&date={target_date_str}"
        if "health" in section_set and not has_day_health:
            fallback_requests["health"] = f"/api/health?babyId={baby_id}&date={target_date_str}"
        else:
            if "diaper" in section_set and not has_day_health:
                fallback_requests["diaper"] = f"/api/health?babyId={baby_id}&type=DIAPER&date={target_date_str}"
            if "ad" in section_set and not has_day_health:
                fallback_requests["ad"] = f"/api/health?babyId={baby_id}&type=AD_VITAMIN&date={target_date_str}"
            if "sleep" in section_set and not has_day_health:
                fallback_requests["sleep_health"] = f"/api/health?babyId={baby_id}&type=SLEEP&date={target_date_str}"
        if "sleep" in section_set and not has_day_sleep:
            fallback_requests["sleep_summary"] = f"/api/sleep-summary?babyId={baby_id}&date={target_date_str}"
        if "sleep" in section_set and not has_day_sleep_cycle and "stats" not in responses:
            fallback_requests["stats"] = stats_ep
        if "growth" in section_set and not has_day_growth:
            stats_resp = responses.get("stats") or {}
            if not (isinstance(stats_resp, dict) and ("weightTrend" in stats_resp or "heightTrend" in stats_resp)):
                fallback_requests["weight_history"] = f"/api/health?babyId={baby_id}&type=WEIGHT"
                fallback_requests["height_history"] = f"/api/health?babyId={baby_id}&type=HEIGHT"
        if "memo" in section_set and not has_day_memo:
            fallback_requests["memo"] = f"/api/memo?babyId={baby_id}&completed=false&date={target_date_str}&rangeDays=1"

    if fallback_requests:
        fb_responses, fb_errors = fetch_parallel(query_script, fallback_requests)
        if fb_errors:
            fail("; ".join(fb_errors.values()), code=1)
        responses.update(fb_responses)

    output: dict[str, Any] = {
        "status": "ok",
        "date": target_date_str,
        "isToday": is_today,
        "baby": selected,
    }

    if "summary" in section_set and stats_day_data is not None:
        output["summary"] = {
            k: v for k, v in stats_day_data.items() if k not in DAY_INCLUDE_KEYS
        }

    stats_data = responses.get("stats") if isinstance(responses.get("stats"), dict) else None
    if "stats" in section_set:
        last_days = (stats_data or {}).get("lastDays") or []
        day_row = next((row for row in last_days if row.get("date") == target_date_str), None)
        if day_row is None and last_days:
            day_row = last_days[-1]
        stats_out: dict[str, Any] = {"day": day_row}
        cycle_row, _ = extract_cycle_and_night_from_stats(stats_data, target_date_str)
        if cycle_row is not None:
            stats_out["sleepCycle"] = shape_sleep_cycle(cycle_row)
        output["stats"] = stats_out

    raw_feeding = (
        stats_day_data["feeding"]
        if stats_day_data is not None and isinstance(stats_day_data.get("feeding"), list)
        else responses.get("feeding")
    )
    if "feeding" in section_set:
        output["feeding"] = [prune_record(row, target_date_str) for row in (raw_feeding or [])]

    raw_health = (
        stats_day_data["health"]
        if stats_day_data is not None and isinstance(stats_day_data.get("health"), list)
        else responses.get("health")
    )
    if "health" in section_set:
        health_rows = raw_health or []
        output["health"] = [prune_record(row, target_date_str) for row in health_rows]
        output["hasTemperatureOnDate"] = any(row.get("type") == "TEMPERATURE" for row in health_rows)

    if "diaper" in section_set:
        if raw_health is not None:
            diaper_rows = [row for row in raw_health if row.get("type") == "DIAPER"]
        else:
            diaper_rows = responses.get("diaper") or []
        output["diaper"] = [prune_record(row, target_date_str) for row in diaper_rows]

    if "ad" in section_set:
        if raw_health is not None:
            ad_rows = [row for row in raw_health if row.get("type") == "AD_VITAMIN"]
        else:
            ad_rows = responses.get("ad") or []
        output["ad"] = [prune_record(row, target_date_str) for row in ad_rows]

    if "sleep" in section_set:
        sleep_health_rows = raw_health if raw_health is not None else (responses.get("sleep_health") or [])
        if stats_day_data is not None and isinstance(stats_day_data.get("sleepSegments"), list):
            sleep_summary = {
                "date": stats_day_data.get("date") or target_date_str,
                "totalMinutes": stats_day_data.get("sleepDurationMinutes", 0),
                "count": stats_day_data.get("sleepCount", len(stats_day_data["sleepSegments"])),
                "segments": stats_day_data["sleepSegments"],
            }
        else:
            sleep_summary = responses.get("sleep_summary") or {}

        sleep_cycle_bundle = (
            stats_day_data["sleepCycle"]
            if stats_day_data is not None and isinstance(stats_day_data.get("sleepCycle"), dict)
            else None
        )
        if sleep_cycle_bundle is not None:
            cycle_row = sleep_cycle_bundle.get("cycle")
            night_row = sleep_cycle_bundle.get("night")
            active_ongoing = sleep_cycle_bundle.get("activeOngoingSleep")
        else:
            cycle_row, night_row = extract_cycle_and_night_from_stats(stats_data, target_date_str)
            active_ongoing = None

        output["sleep"] = shape_sleep(
            sleep_summary,
            sleep_health_rows,
            target_date_str,
            cycle_row,
            night_row,
            active_ongoing,
            now_dt,
        )

    if "growth" in section_set:
        if stats_day_data is not None and isinstance(stats_day_data.get("growth"), dict):
            output["growth"] = shape_growth_from_included(stats_day_data["growth"])
        elif stats_data is not None and ("weightTrend" in stats_data or "heightTrend" in stats_data):
            output["growth"] = shape_growth_from_stats(stats_data)
        else:
            output["growth"] = shape_growth_from_health(
                responses.get("weight_history") or [],
                responses.get("height_history") or [],
            )

    if "memo" in section_set:
        raw_memo = (
            stats_day_data["memo"]
            if stats_day_data is not None and isinstance(stats_day_data.get("memo"), list)
            else responses.get("memo")
        )
        output["memo"] = [prune_record(row, target_date_str) for row in (raw_memo or [])]

    print(json.dumps(output, ensure_ascii=False))


if __name__ == "__main__":
    main()
PYEOF
