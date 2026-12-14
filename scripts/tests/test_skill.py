#!/usr/bin/env python3

import json
import os
import stat
import subprocess
import tempfile
from pathlib import Path

SKILL_DIR = Path(__file__).resolve().parents[2]
SCRIPTS = SKILL_DIR / "scripts"


def run(
    *args: str,
    env: dict[str, str] | None = None,
    check: bool = True,
    input_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    result = subprocess.run(args, text=True, capture_output=True, env=merged_env, input=input_text)
    if check and result.returncode != 0:
        raise AssertionError(
            f"command failed ({result.returncode}): {' '.join(args)}\n"
            f"stdout: {result.stdout}\nstderr: {result.stderr}"
        )
    return result


def time_helper(*args: str) -> str:
    return run("bash", str(SCRIPTS / "time-helper.sh"), *args).stdout.strip()


def test_time_helper() -> None:
    assert time_helper("ensure-tz", "2026-06-04T07:00:00Z") == "2026-06-04T15:00:00+08:00"
    assert time_helper("ensure-tz", "2026-06-04T07:00:00+00:00") == "2026-06-04T15:00:00+08:00"
    assert time_helper("ensure-tz", "2026-06-04T15:00") == "2026-06-04T15:00:00+08:00"
    assert time_helper("date-of", "2026-05-14T23:30:00Z") == "2026-05-15"
    assert time_helper("shift", "2026-06-04T15:00:00+08:00", "-120") == "2026-06-04T13:00:00+08:00"
    assert time_helper("date-shift", "2026-06-04", "-1") == "2026-06-03"
    assert time_helper("age", "2025-12-20T00:00:00+08:00", "2026-08-03T12:00:00+08:00") == "7个月14天"

    invalid = run("bash", str(SCRIPTS / "time-helper.sh"), "ensure-tz", "not-a-date", check=False)
    assert invalid.returncode != 0
    naive = run("bash", str(SCRIPTS / "time-helper.sh"), "to-beijing", "2026-06-04T07:00:00", check=False)
    assert naive.returncode != 0

    batch = time_helper("to-beijing", "2026-06-04T07:00:00Z", "2026-06-04T09:30:00Z").splitlines()
    assert batch == ["2026-06-04 15:00", "2026-06-04 17:30"]
    stdin_batch = run(
        "bash",
        str(SCRIPTS / "time-helper.sh"),
        "date-of",
        "-",
        input_text="2026-05-14T23:30:00Z\n2026-05-14T15:30:00Z\n",
    ).stdout.strip().splitlines()
    assert stdin_batch == ["2026-05-15", "2026-05-14"]


def test_decode_json() -> None:
    with tempfile.TemporaryDirectory() as directory:
        payload = Path(directory) / "payload.json"
        payload.write_text(r'{"name":"\u70c1\u70c1"}', encoding="utf-8")
        os.chmod(payload, 0o644)
        run("bash", str(SCRIPTS / "decode-json.sh"), str(payload))
        assert json.loads(payload.read_text(encoding="utf-8"))["name"] == "烁烁"
        assert stat.S_IMODE(payload.stat().st_mode) == 0o600

        link = Path(directory) / "payload-link.json"
        link.symlink_to(payload)
        rejected = run("bash", str(SCRIPTS / "decode-json.sh"), str(link), check=False)
        assert rejected.returncode != 0


def test_query_api() -> None:
    with tempfile.TemporaryDirectory() as directory:
        temp_dir = Path(directory)
        config = temp_dir / "config.local"
        config.write_text(
            "BABY_FEED_BASE_URL=https://baby-feed.test\n"
            "BABY_FEED_API_KEY=test-key\n",
            encoding="utf-8",
        )

        fake_curl = temp_dir / "curl"
        fake_curl.write_text(
            r'''#!/usr/bin/env bash
set -euo pipefail
authorized="false"
response='[{"id":"first","meta":{"value":1}},{"id":"second"}]'
while (($#)); do
  case "$1" in
    --header)
      [[ "${2:-}" == "Authorization: Bearer test-key" ]] && authorized="true"
      shift 2
      ;;
    --data-binary)
      response="${2:-}"
      shift 2
      ;;
    *) shift ;;
  esac
done
if [[ "$authorized" != "true" ]]; then
  printf '%s\n%s' '{"error":"unauthorized"}' '401'
else
  printf '%s\n%s' "$response" '200'
fi
''',
            encoding="utf-8",
        )
        fake_curl.chmod(0o700)

        env = {
            "BABY_FEED_CONFIG_PATH": str(config),
            "PATH": f"{temp_dir}{os.pathsep}{os.environ['PATH']}",
        }
        query = str(SCRIPTS / "query-api.sh")

        first_id = run("bash", query, "GET", "/api/test", "", "0.id", env=env)
        assert first_id.stdout.strip() == "first"
        sliced = run("bash", query, "GET", "/api/test", "", "[:1]", env=env)
        assert json.loads(sliced.stdout) == [{"id": "first", "meta": {"value": 1}}]

        body_file = temp_dir / "body.json"
        body_file.write_text('{"title":"中文备忘"}', encoding="utf-8")
        posted = run("bash", query, "POST", "/api/test", f"@{body_file}", env=env)
        assert json.loads(posted.stdout) == {"title": "中文备忘"}

        injection = run(
            "bash", query, "GET", "/api/test", "", "__import__('os')", env=env, check=False
        )
        assert injection.returncode != 0
        bad_path = run("bash", query, "GET", "/not-api", env=env, check=False)
        assert bad_path.returncode != 0

        # Direct environment variables (no config file needed)
        env_direct = {
            "BABY_FEED_CONFIG_PATH": "",
            "BABY_FEED_BASE_URL": "https://baby-feed.test",
            "BABY_FEED_API_KEY": "test-key",
            "PATH": f"{temp_dir}{os.pathsep}{os.environ['PATH']}",
        }
        via_env = run("bash", query, "GET", "/api/test", "", "0.id", env=env_direct)
        assert via_env.stdout.strip() == "first"

        # XDG config fallback when $SCRIPT_DIR/config.local is absent
        isolated_scripts = temp_dir / "isolated-scripts"
        isolated_scripts.mkdir()
        isolated_query = isolated_scripts / "query-api.sh"
        isolated_query.write_text((SCRIPTS / "query-api.sh").read_text(encoding="utf-8"), encoding="utf-8")
        xdg_dir = temp_dir / "xdg"
        xdg_config = xdg_dir / "baby-feed-assistant" / "config.local"
        xdg_config.parent.mkdir(parents=True)
        xdg_config.write_text(
            "BABY_FEED_BASE_URL=https://baby-feed.test\n"
            "BABY_FEED_API_KEY=test-key\n",
            encoding="utf-8",
        )
        env_xdg = {
            "BABY_FEED_CONFIG_PATH": "",
            "BABY_FEED_BASE_URL": "",
            "BABY_FEED_API_KEY": "",
            "XDG_CONFIG_HOME": str(xdg_dir),
            "HOME": str(temp_dir / "empty-home"),
            "PATH": f"{temp_dir}{os.pathsep}{os.environ['PATH']}",
        }
        via_xdg = run("bash", str(isolated_query), "GET", "/api/test", "", "0.id", env=env_xdg)
        assert via_xdg.stdout.strip() == "first"

        missing = run(
            "bash",
            str(isolated_query),
            "GET",
            "/api/test",
            env={**env_xdg, "XDG_CONFIG_HOME": str(temp_dir / "missing-xdg")},
            check=False,
        )
        assert missing.returncode != 0
        assert "BABY_FEED_CONFIG_PATH" in missing.stderr


def test_check_update() -> None:
    with tempfile.TemporaryDirectory() as directory:
        temp_dir = Path(directory)
        fetch_log = temp_dir / "fetch.log"
        cache_path = temp_dir / "update-cache.json"
        fake_git = temp_dir / "git"
        fake_git.write_text(
            r'''#!/usr/bin/env bash
set -euo pipefail
args="$*"
case "$args" in
  *"rev-parse --git-dir"*) printf '%s\n' '.git' ;;
  *"remote get-url origin"*) printf '%s\n' "${FAKE_REMOTE_URL:-git@github.com:hxhb/baby-feed-assistant.git}" ;;
  *"status --porcelain"*) ;;
  *"fetch --quiet --no-tags"*) printf 'fetch\n' >> "$FAKE_FETCH_LOG" ;;
  *"rev-parse --verify HEAD"*) printf '%s\n' '1111111111111111111111111111111111111111' ;;
  *"rev-parse --verify refs/remotes/origin/master"*) printf '%s\n' '2222222222222222222222222222222222222222' ;;
  *"rev-list --left-right --count"*) printf '%s\n' '0 3' ;;
  *"show refs/remotes/origin/master:SKILL.md"*)
    printf '%s\n' '---' 'name: baby-feed-assistant' 'metadata:' "  version: \"${FAKE_REMOTE_VERSION:-2.15.0}\"" 'description: test' '---'
    ;;
  *) printf 'unexpected git call: %s\n' "$args" >&2; exit 1 ;;
esac
''',
            encoding="utf-8",
        )
        fake_git.chmod(0o700)
        env = {
            "PATH": f"{temp_dir}{os.pathsep}{os.environ['PATH']}",
            "FAKE_FETCH_LOG": str(fetch_log),
            "BABY_FEED_UPDATE_CACHE_PATH": str(cache_path),
        }

        result = run("bash", str(SCRIPTS / "check-update.sh"), env=env)
        update = json.loads(result.stdout)
        assert update["status"] == "update_available"
        assert update["updateAvailable"] is True
        assert update["versionChanged"] is True
        assert update["cached"] is False
        assert update["localVersion"] == "2.14.0"
        assert update["remoteVersion"] == "2.15.0"
        assert update["behind"] == 3
        assert len(fetch_log.read_text(encoding="utf-8").splitlines()) == 1

        # Second call hits cache and avoids network fetch
        cached_result = run("bash", str(SCRIPTS / "check-update.sh"), env=env)
        cached_update = json.loads(cached_result.stdout)
        assert cached_update["cached"] is True
        assert cached_update["remoteVersion"] == "2.15.0"
        assert len(fetch_log.read_text(encoding="utf-8").splitlines()) == 1

        # --force bypasses cache and distinguishes same-version commits
        forced = run(
            "bash",
            str(SCRIPTS / "check-update.sh"),
            "--force",
            env={**env, "FAKE_REMOTE_VERSION": "2.14.0"},
        )
        forced_update = json.loads(forced.stdout)
        assert forced_update["cached"] is False
        assert forced_update["updateAvailable"] is True
        assert forced_update["versionChanged"] is False
        assert len(fetch_log.read_text(encoding="utf-8").splitlines()) == 2

        untrusted = run(
            "bash",
            str(SCRIPTS / "check-update.sh"),
            env={**env, "FAKE_REMOTE_URL": "https://example.com/untrusted.git"},
        )
        rejected = json.loads(untrusted.stdout)
        assert rejected["status"] == "unavailable"
        assert rejected["reason"] == "untrusted_origin"


MOCK_QUERY = r'''#!/usr/bin/env bash
set -euo pipefail
endpoint="${2:-}"
if [[ "$endpoint" == *"/api/reminders?"* ]]; then
  printf '%s\n' '[{"id":"vaccine-rule","triggerType":"event_window","triggerConfig":{"anchorTime":"2026-08-04T01:35:00Z","windowHours":72,"repeatIntervalMinutes":300}}]'
elif [[ "$endpoint" == *"/api/stats?"* ]]; then
  printf '%s\n' '{"lastDays":[{"formulaCount":2,"totalFormulaAmount":200}],"todayStats":{}}'
elif [[ "$endpoint" == *"/api/feeding?"* ]]; then
  printf '%s\n' '[{"id":"feed-current","type":"FORMULA","startTime":"2026-06-04T06:00:00Z","formulaAmount":120},{"id":"feed-previous","type":"FORMULA","startTime":"2026-06-04T03:00:00Z","formulaAmount":80}]'
elif [[ "$endpoint" == *"/api/sleep-summary?"* ]]; then
  printf '%s\n' '{"totalMinutes":90,"count":1,"segments":[{"segmentStart":"2026-06-04T05:00:00Z","segmentEnd":"2026-06-04T06:30:00Z","segmentMinutes":90}]}'
elif [[ "$endpoint" == *"type=DIAPER"* ]]; then
  printf '%s\n' '[{"id":"health-1","type":"DIAPER","diaperType":"POOP","diaperStatus":"正常","recordedAt":"2026-06-04T06:00:00Z"}]'
elif [[ "$endpoint" == *"type=TEMPERATURE"* ]]; then
  printf '%s\n' '[{"id":"temp-old","type":"TEMPERATURE","temperature":37.0,"recordedAt":"2026-07-11T10:06:00Z"}]'
else
  printf '%s\n' '[]'
fi
'''


def analyze(mock_query: Path, command: str, payload: dict[str, object]) -> dict[str, object]:
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".json", delete=False) as handle:
        json.dump(payload, handle, ensure_ascii=False)
        path = handle.name
    try:
        result = run(
            "bash",
            str(SCRIPTS / "analyze-event.sh"),
            command,
            f"@{path}",
            env={"BABY_FEED_QUERY_SCRIPT": str(mock_query)},
        )
        return json.loads(result.stdout)
    finally:
        os.unlink(path)


def test_analyze_event() -> None:
    with tempfile.TemporaryDirectory() as directory:
        mock_query = Path(directory) / "mock-query.sh"
        mock_query.write_text(MOCK_QUERY, encoding="utf-8")

        feeding = analyze(
            mock_query,
            "feeding",
            {
                "id": "delivery-id",
                "type": "feeding.created",
                "data": {
                    "recordId": "feed-current",
                    "babyId": "baby-id",
                    "type": "FORMULA",
                    "startTime": "2026-06-04T06:00:00Z",
                    "formulaAmount": 120,
                },
            },
        )
        assert feeding["event"]["value_display"] == "120 ml"
        assert feeding["interval"]["previous_value_display"] == "80 ml"
        assert feeding["interval"]["minutes"] == 180
        assert feeding["day"]["same_type_sessions"] == 2
        assert feeding["day"]["date"] == "2026-06-04"
        assert feeding["day"]["is_today"] is False
        assert feeding["day"]["display"].startswith("2026-06-04累计")
        assert feeding["week_avg"] is None
        assert feeding["status"] == "ok"

        today = time_helper("today")
        current_feeding = analyze(
            mock_query,
            "feeding",
            {
                "type": "feeding.created",
                "data": {
                    "recordId": "feed-current",
                    "babyId": "baby-id",
                    "type": "FORMULA",
                    "startTime": f"{today}T14:00:00+08:00",
                    "formulaAmount": 120,
                },
            },
        )
        assert current_feeding["day"]["is_today"] is True
        assert current_feeding["day"]["display"].startswith("今天累计")
        assert current_feeding["week_avg"]["value"] == 100.0

        generic_cron = analyze(
            mock_query,
            "reminder",
            {
                "type": "reminder.fired",
                "data": {
                    "triggerType": "cron",
                    "ruleName": "喝水提醒",
                    "babyId": "baby-id",
                    "babyName": "烁烁",
                    "title": "记得喝水",
                    "body": None,
                    "context": {"cronExpr": "0 11 * * *"},
                },
            },
        )
        assert generic_cron["scenario"] == "cron"
        assert generic_cron["generic"] is True
        assert generic_cron["title"] == "记得喝水"

        sleep = analyze(
            mock_query,
            "reminder",
            {
                "type": "reminder.fired",
                "data": {
                    "triggerType": "interval",
                    "ruleName": "小睡提醒",
                    "babyId": "baby-id",
                    "babyName": "烁烁",
                    "title": "该睡觉了",
                    "body": "",
                    "context": {"elapsedMinutes": 120},
                },
            },
        )
        assert sleep["scenario"] == "sleep_timeout"
        assert sleep["last_sleep"]["duration_display"] == "1小时30分钟"

        # Cross-midnight sleep_timeout uses full sleepStart->sleepEnd and wake-up-day sleepCycleTrend
        cross_midnight_query = Path(directory) / "cross-midnight-query.sh"
        cross_midnight_query.write_text(
            MOCK_QUERY.replace(
                '{"totalMinutes":90,"count":1,"segments":[{"segmentStart":"2026-06-04T05:00:00Z","segmentEnd":"2026-06-04T06:30:00Z","segmentMinutes":90}]}',
                '{"totalMinutes":410,"count":1,"segments":[{"sleepStart":"2026-12-13T13:10:00Z","sleepEnd":"2026-12-13T22:50:00Z","segmentStart":"2026-12-13T16:00:00Z","segmentEnd":"2026-12-13T22:50:00Z","segmentMinutes":410}]}',
            ).replace(
                '{"lastDays":[{"formulaCount":2,"totalFormulaAmount":200}],"todayStats":{}}',
                '{"lastDays":[{"formulaCount":2,"totalFormulaAmount":200}],"todayStats":{},"sleepCycleTrend":[{"date":"' + today + '","nightMinutes":580,"daytimeMinutes":0,"totalMinutes":580,"sleepCount":1}]}',
            ),
            encoding="utf-8",
        )
        cross_sleep = analyze(
            cross_midnight_query,
            "reminder",
            {
                "type": "reminder.fired",
                "data": {
                    "triggerType": "interval",
                    "ruleName": "小睡提醒",
                    "babyId": "baby-id",
                    "babyName": "烁烁",
                    "title": "该睡觉了",
                    "body": "",
                    "context": {"elapsedMinutes": 120},
                },
            },
        )
        assert cross_sleep["last_sleep"]["duration_display"] == "9小时40分钟"
        assert cross_sleep["last_sleep"]["range_display"] == "12-13 21:10 → 12-14 06:50"
        assert cross_sleep["today"]["display"] == "今天累计睡1段，共9小时40分钟"

        generic_window = analyze(
            mock_query,
            "reminder",
            {
                "type": "reminder.fired",
                "data": {
                    "triggerType": "event_window",
                    "ruleName": "通用观察窗口",
                    "babyId": "baby-id",
                    "babyName": "烁烁",
                    "title": "观察时间到了",
                    "body": "记录一下情况",
                    "context": {"slot": 2, "windowEnd": "2026-06-05T00:00:00Z"},
                },
            },
        )
        assert generic_window["scenario"] == "generic_event_window"

        health = analyze(
            mock_query,
            "reminder",
            {
                "type": "reminder.fired",
                "data": {
                    "triggerType": "interval",
                    "ruleName": "健康定期提醒",
                    "babyId": "baby-id",
                    "babyName": "烁烁",
                    "title": "该关注大小便了",
                    "body": "定期提醒：大小便",
                    "context": {"elapsedMinutes": 1440},
                },
            },
        )
        assert health["scenario"] == "health_regular"
        assert health["items"][0]["type"] == "DIAPER"
        assert health["items"][0]["latest_value_display"] == "大便 正常"

        vaccine_without_new_temperature = analyze(
            mock_query,
            "reminder",
            {
                "type": "reminder.fired",
                "data": {
                    "ruleId": "vaccine-rule",
                    "triggerType": "event_window",
                    "ruleName": "疫苗后测体温 · 流脑ACYW 第2针",
                    "babyId": "baby-id",
                    "babyName": "烁烁",
                    "title": "该给烁烁测体温了",
                    "body": "疫苗接种后体温监测 · 流脑ACYW 第2针",
                    "context": {"slot": 1, "windowEnd": "2026-08-07T01:35:00Z"},
                },
            },
        )
        assert vaccine_without_new_temperature["scenario"] == "vaccine_event_window"
        assert vaccine_without_new_temperature["temperature_observation"] == {
            "status": "none_in_window",
            "anchor_time_display": "08-04 09:35",
        }
        assert "latest_temperature" not in vaccine_without_new_temperature

        positive_query = Path(directory) / "positive-query.sh"
        positive_query.write_text(
            MOCK_QUERY.replace(
                '[{"id":"temp-old","type":"TEMPERATURE","temperature":37.0,"recordedAt":"2026-07-11T10:06:00Z"}]',
                '[{"id":"temp-after-window","type":"TEMPERATURE","temperature":39.0,"recordedAt":"2026-08-08T01:36:00Z"},'
                '{"id":"temp-current-window","type":"TEMPERATURE","temperature":37.2,"recordedAt":"2026-08-04T01:36:00Z"},'
                '{"id":"temp-old","type":"TEMPERATURE","temperature":37.0,"recordedAt":"2026-07-11T10:06:00Z"}]',
            ),
            encoding="utf-8",
        )
        vaccine_with_new_temperature = analyze(
            positive_query,
            "reminder",
            {
                "type": "reminder.fired",
                "data": {
                    "ruleId": "vaccine-rule",
                    "triggerType": "event_window",
                    "ruleName": "疫苗后测体温 · 流脑ACYW 第2针",
                    "babyId": "baby-id",
                    "babyName": "烁烁",
                    "title": "该给烁烁测体温了",
                    "body": "疫苗接种后体温监测 · 流脑ACYW 第2针",
                    "context": {
                        "anchorTime": "2026-08-04T01:35:00Z",
                        "slot": 1,
                        "windowEnd": "2026-08-07T01:35:00Z",
                    },
                },
            },
        )
        assert vaccine_with_new_temperature["temperature_observation"]["status"] == "recorded_in_window"
        assert vaccine_with_new_temperature["latest_temperature"] == {
            "value_display": "37.2°C",
            "time_display": "08-04 09:36",
            "status": "正常",
            "status_label": "正常",
        }


def test_day_snapshot() -> None:
    with tempfile.TemporaryDirectory() as directory:
        temp_dir = Path(directory)
        call_log = temp_dir / "calls.log"
        mock_query = temp_dir / "mock-query.sh"
        mock_query.write_text(
            r'''#!/usr/bin/env bash
set -euo pipefail
endpoint="${2:-}"
printf '%s\n' "$endpoint" >> "$MOCK_CALL_LOG"
case "$endpoint" in
  "/api/babies")
    if [[ "${MOCK_MULTI_BABY:-false}" == "true" ]]; then
      printf '%s\n' '[{"id":"baby-1","name":"烁烁","birthDate":"2026-01-01T00:00:00Z","gender":"MALE"},{"id":"baby-2","name":"暖暖","birthDate":"2025-01-01T00:00:00Z","gender":"FEMALE"}]'
    else
      printf '%s\n' '[{"id":"baby-1","name":"烁烁","birthDate":"2026-01-01T00:00:00Z","gender":"MALE"}]'
    fi
    ;;
  "/api/stats/day?"*)
    if [[ "${MOCK_LEGACY_SERVER:-false}" == "true" ]]; then
      printf '%s\n' '{"date":"2026-06-04","breastFeedingCount":2,"totalBreastDuration":20,"solidFoodCount":1,"adGiven":true,"vitaminDGiven":true,"peeCount":1,"poopCount":0,"sleepDurationMinutes":490,"sleepCount":2}'
    else
      printf '%s\n' '{"date":"2026-06-04","breastFeedingCount":2,"totalBreastDuration":20,"solidFoodCount":1,"adGiven":true,"vitaminDGiven":true,"peeCount":1,"poopCount":0,"sleepDurationMinutes":490,"sleepCount":2,"feeding":[{"id":"f1","babyId":"baby-1","type":"SOLID_FOOD","startTime":"2026-06-04T01:10:00Z","solidFoodName":"鸡蛋","solidFoodAmount":"半个","formulaAmount":null}],"health":[{"id":"h1","babyId":"baby-1","type":"DIAPER","diaperType":"PEE","diaperStatus":null,"recordedAt":"2026-06-04T05:18:00Z","toothEruptions":[]},{"id":"h-ghost","babyId":"baby-1","type":"SLEEP","sleepStartTime":"2026-06-04T01:00:00Z","sleepEndTime":null,"recordedAt":"2026-06-04T01:00:00Z","toothEruptions":[]},{"id":"h-done","babyId":"baby-1","type":"SLEEP","sleepStartTime":"2026-06-04T02:45:00Z","sleepEndTime":"2026-06-04T04:05:00Z","recordedAt":"2026-06-04T04:05:00Z","toothEruptions":[]}],"sleepSegments":[{"id":"s-night","sleepStart":"2026-06-03T13:10:00Z","sleepEnd":"2026-06-03T22:50:00Z","segmentStart":"2026-06-03T16:00:00Z","segmentEnd":"2026-06-03T22:50:00Z","segmentMinutes":410,"quality":null,"note":null,"isFullRecord":false},{"id":"s1","sleepStart":"2026-06-04T02:45:00Z","sleepEnd":"2026-06-04T04:05:00Z","segmentStart":"2026-06-04T02:45:00Z","segmentEnd":"2026-06-04T04:05:00Z","segmentMinutes":80,"quality":null,"note":null,"isFullRecord":true}],"sleepCycle":{"cycle":{"date":"2026-06-04","nightDate":"2026-06-03","daytimeMinutes":80,"daytimeCount":1,"nightMinutes":580,"nightSegmentCount":1,"totalMinutes":660,"sleepCount":2,"nightBedtime":"2026-06-03T13:10:00Z","nightWakeTime":"2026-06-03T22:50:00Z","nightCrossesMidnight":true,"isNightOngoing":false,"isIncomplete":false},"night":{"nightDate":"2026-06-03","bedtime":"2026-06-03T13:10:00Z","wakeTime":"2026-06-03T22:50:00Z","totalMinutes":580,"beforeMidnightMinutes":170,"afterMidnightMinutes":410,"segmentCount":1,"wakeGapMinutes":0,"crossesMidnight":true,"isOngoing":false,"segments":[{"id":"s-night","startTime":"2026-06-03T13:10:00Z","endTime":"2026-06-03T22:50:00Z","durationMinutes":580,"beforeMidnightMinutes":170,"afterMidnightMinutes":410,"crossesMidnight":true,"quality":null,"notes":null}]},"activeOngoingSleep":null},"growth":{"latestWeight":{"date":"2026-06-01","weight":9.1,"recordedAt":"2026-06-01T01:00:00Z"},"latestHeight":{"date":"2026-06-01","height":70,"recordedAt":"2026-06-01T01:00:00Z"}}}'
    fi
    ;;
  "/api/stats?"*)
    if [[ "${MOCK_LEGACY_SERVER:-false}" == "true" ]]; then
      printf '%s\n' '{"lastDays":[{"date":"2026-06-04","breastFeedingCount":2,"totalBreastDuration":20}],"sleepCycleTrend":[{"date":"2026-06-04","nightDate":"2026-06-03","daytimeMinutes":80,"daytimeCount":1,"nightMinutes":580,"nightSegmentCount":1,"totalMinutes":660,"sleepCount":2,"nightBedtime":"2026-06-03T13:10:00Z","nightWakeTime":"2026-06-03T22:50:00Z","nightCrossesMidnight":true,"isNightOngoing":false,"isIncomplete":false}],"nightSleepTrend":[{"nightDate":"2026-06-03","bedtime":"2026-06-03T13:10:00Z","wakeTime":"2026-06-03T22:50:00Z","totalMinutes":580,"beforeMidnightMinutes":170,"afterMidnightMinutes":410,"segmentCount":1,"wakeGapMinutes":0,"crossesMidnight":true,"isOngoing":false,"segments":[]}],"weightTrend":[{"date":"2026-05-01","weight":8.5,"recordedAt":"2026-05-01T01:00:00Z"},{"date":"2026-06-01","weight":9.1,"recordedAt":"2026-06-01T01:00:00Z"}],"heightTrend":[{"date":"2026-06-01","height":70,"recordedAt":"2026-06-01T01:00:00Z"}]}'
    else
      printf '%s\n' '{"lastDays":[{"date":"2026-06-04","breastFeedingCount":2,"totalBreastDuration":20}],"sleepCycleTrend":[{"date":"2026-06-04","nightDate":"2026-06-03","daytimeMinutes":80,"daytimeCount":1,"nightMinutes":580,"nightSegmentCount":1,"totalMinutes":660,"sleepCount":2,"nightBedtime":"2026-06-03T13:10:00Z","nightWakeTime":"2026-06-03T22:50:00Z","nightCrossesMidnight":true,"isNightOngoing":false,"isIncomplete":false}]}'
    fi
    ;;
  "/api/feeding?"*)
    printf '%s\n' '[{"id":"f1","babyId":"baby-1","type":"SOLID_FOOD","startTime":"2026-06-04T01:10:00Z","solidFoodName":"鸡蛋","solidFoodAmount":"半个","formulaAmount":null,"baby":{"id":"baby-1","name":"烁烁"}}]'
    ;;
  "/api/health?babyId=baby-1&type=DIAPER&date="*)
    printf '%s\n' '[{"id":"h1","babyId":"baby-1","type":"DIAPER","diaperType":"PEE","diaperStatus":null,"recordedAt":"2026-06-04T05:18:00Z","baby":{"id":"baby-1"}}]'
    ;;
  "/api/health?babyId=baby-1&date="*)
    printf '%s\n' '[{"id":"h1","babyId":"baby-1","type":"DIAPER","diaperType":"PEE","diaperStatus":null,"recordedAt":"2026-06-04T05:18:00Z","toothEruptions":[],"baby":{"id":"baby-1"}},{"id":"h-ghost","babyId":"baby-1","type":"SLEEP","sleepStartTime":"2026-06-04T01:00:00Z","sleepEndTime":null,"recordedAt":"2026-06-04T01:00:00Z","toothEruptions":[],"baby":{"id":"baby-1"}},{"id":"h-done","babyId":"baby-1","type":"SLEEP","sleepStartTime":"2026-06-04T02:45:00Z","sleepEndTime":"2026-06-04T04:05:00Z","recordedAt":"2026-06-04T04:05:00Z","toothEruptions":[],"baby":{"id":"baby-1"}}]'
    ;;
  "/api/sleep-summary?"*)
    printf '%s\n' '{"date":"2026-06-04","totalMinutes":490,"count":2,"segments":[{"id":"s-night","sleepStart":"2026-06-03T13:10:00Z","sleepEnd":"2026-06-03T22:50:00Z","segmentStart":"2026-06-03T16:00:00Z","segmentEnd":"2026-06-03T22:50:00Z","segmentMinutes":410,"quality":null,"note":null,"isFullRecord":false},{"id":"s1","sleepStart":"2026-06-04T02:45:00Z","sleepEnd":"2026-06-04T04:05:00Z","segmentStart":"2026-06-04T02:45:00Z","segmentEnd":"2026-06-04T04:05:00Z","segmentMinutes":80,"quality":null,"note":null,"isFullRecord":true}]}'
    ;;
  *)
    printf '[]\n'
    ;;
esac
''',
            encoding="utf-8",
        )
        env = {
            "BABY_FEED_QUERY_SCRIPT": str(mock_query),
            "MOCK_CALL_LOG": str(call_log),
        }

        # Fast-path on updated backend: uses /api/stats/day?include=... and /api/stats?includeHistory=false
        res = run("bash", str(SCRIPTS / "day-snapshot.sh"), "--date", "2026-06-04", env=env)
        snap = json.loads(res.stdout)
        assert snap["status"] == "ok"
        assert snap["baby"]["name"] == "烁烁"
        assert snap["baby"]["age"] == "5个月3天"
        assert snap["feeding"][0]["timeBeijing"] == "09:10"
        assert "baby" not in snap["feeding"][0]
        assert "formulaAmount" not in snap["feeding"][0]
        assert snap["hasTemperatureOnDate"] is False
        assert snap["growth"]["latestWeight"]["weight"] == 9.1
        # UI-aligned wake-up-day sleep cycle + full bedtime night + explicitly labeled naturalDay
        assert snap["sleep"]["cycle"]["totalMinutes"] == 660
        assert snap["sleep"]["cycle"]["nightMinutes"] == 580
        assert snap["sleep"]["night"]["bedtimeBeijing"] == "2026-06-03 21:10"
        assert snap["sleep"]["night"]["beforeMidnightMinutes"] == 170
        assert snap["sleep"]["naturalDay"]["totalMinutes"] == 490
        assert snap["sleep"]["naturalDay"]["segments"][1]["segmentStartBeijing"] == "10:45"
        # Ghost ongoing sleep superseded by later completed sleep must not appear
        assert "activeOngoingSleep" not in snap["sleep"]
        fast_calls = call_log.read_text(encoding="utf-8").splitlines()
        assert any("/api/stats/day?" in ep and "include=feeding,health,sleepSegments,sleepCycle,growth" in ep for ep in fast_calls)
        assert any("/api/stats?" in ep and "includeHistory=false" in ep for ep in fast_calls)
        assert not any(ep.startswith("/api/feeding?") or ep.startswith("/api/health?") or ep.startswith("/api/sleep-summary?") for ep in fast_calls)

        # Single-request composable snapshot (summary + feeding + diaper) hits only /api/babies + /api/stats/day
        call_log.unlink()
        combo_res = run(
            "bash",
            str(SCRIPTS / "day-snapshot.sh"),
            "--date",
            "2026-06-04",
            "--include",
            "summary,feeding,diaper",
            env=env,
        )
        combo = json.loads(combo_res.stdout)
        assert set(combo.keys()) == {"status", "date", "isToday", "baby", "summary", "feeding", "diaper"}
        assert "feeding" not in combo["summary"]
        assert combo["summary"]["vitaminDGiven"] is True
        combo_calls = call_log.read_text(encoding="utf-8").splitlines()
        assert len(combo_calls) == 2  # /api/babies + /api/stats/day?include=feeding,health

        # Legacy backend fallback: seamlessly fetches missing atomic endpoints when stats/day lacks included keys
        call_log.unlink()
        legacy_res = run(
            "bash",
            str(SCRIPTS / "day-snapshot.sh"),
            "--date",
            "2026-06-04",
            env={**env, "MOCK_LEGACY_SERVER": "true"},
        )
        legacy = json.loads(legacy_res.stdout)
        assert legacy["status"] == "ok"
        assert legacy["feeding"][0]["timeBeijing"] == "09:10"
        assert legacy["growth"]["latestWeight"]["weight"] == 9.1
        assert legacy["sleep"]["cycle"]["totalMinutes"] == 660
        assert legacy["sleep"]["night"]["totalMinutes"] == 580
        assert legacy["sleep"]["naturalDay"]["segments"][1]["segmentStartBeijing"] == "10:45"
        assert "activeOngoingSleep" not in legacy["sleep"]
        legacy_calls = call_log.read_text(encoding="utf-8").splitlines()
        assert any(ep.startswith("/api/feeding?") for ep in legacy_calls)
        assert any(ep.startswith("/api/sleep-summary?") for ep in legacy_calls)

        # Single atomic section (--include diaper) calls only /api/babies + /api/health?type=DIAPER
        call_log.unlink()
        diaper_only = run(
            "bash",
            str(SCRIPTS / "day-snapshot.sh"),
            "--date",
            "2026-06-04",
            "--include",
            "diaper",
            env=env,
        )
        diaper_data = json.loads(diaper_only.stdout)
        assert set(diaper_data.keys()) == {"status", "date", "isToday", "baby", "diaper"}
        diaper_calls = call_log.read_text(encoding="utf-8").splitlines()
        assert not any("/api/stats" in ep for ep in diaper_calls)
        assert any("type=DIAPER" in ep for ep in diaper_calls)

        # Multi-baby safety: never silently pick the first baby
        multi_res = run(
            "bash",
            str(SCRIPTS / "day-snapshot.sh"),
            "--date",
            "2026-06-04",
            env={**env, "MOCK_MULTI_BABY": "true"},
        )
        multi = json.loads(multi_res.stdout)
        assert multi["status"] == "multiple_babies"
        assert len(multi["babies"]) == 2

        # Name-based resolution avoids manual CUID transcription
        named_res = run(
            "bash",
            str(SCRIPTS / "day-snapshot.sh"),
            "--baby",
            "烁烁",
            "--date",
            "2026-06-04",
            "--include",
            "feeding",
            env={**env, "MOCK_MULTI_BABY": "true"},
        )
        named = json.loads(named_res.stdout)
        assert named["status"] == "ok"
        assert named["baby"]["id"] == "baby-1"


def test_static_contracts() -> None:
    skill = (SKILL_DIR / "SKILL.md").read_text(encoding="utf-8")
    frontmatter = skill.split("---", 2)[1]
    assert "\nversion:" not in frontmatter
    assert '  version: "2.14.0"' in frontmatter
    assert "raw.githubusercontent.com" not in skill
    assert "/api/stats?babyId=ID&days=1" in skill
    assert "/api/stats?babyId=ID&startDate=DATE&endDate=DATE" in skill
    assert "/api/user/quick-records" in skill
    assert "`CUSTOM` 自定义健康记录" in skill
    assert "`TOOTH_ERUPTION` 长牙" in skill
    assert "toothEruptionRecords" in skill
    assert "not `vitaminDGiven`" in skill
    assert "signature-verified webhook" in skill
    assert "Missing-config fail-fast rule" in skill
    assert "scripts/day-snapshot.sh" in skill
    assert "BABY_FEED_CONFIG_PATH" in skill

    api_reference = (SKILL_DIR / "references" / "api.md").read_text(encoding="utf-8")
    assert "no more than one day in the future" in api_reference
    assert "up to five years in the future" in api_reference
    assert 'activeSchedule` is an object shaped as `{ "windows"' in api_reference
    assert "`vitaminDGiven`" in api_reference
    assert "`customName`" in api_reference
    assert "no `customValue` or `customUnit` field" in api_reference
    assert "custom dates take precedence" in api_reference
    assert "`babyGender`" in api_reference
    assert "`GROUP_FEEDING`, `GROUP_HEALTH`, `GROUP_MEMO`" in api_reference
    assert "filter by Beijing date for a vitamin D range" in api_reference
    assert "`TOOTH_ERUPTION` | `toothCodes`" in api_reference
    assert "health-record responses use `toothEruptions:" in api_reference
    assert "`第 N-M 颗（同时）`" in api_reference
    assert "`TOOTH_ERUPTION`, `CUSTOM`" in api_reference
    assert "`toothEruptionRecords`" in api_reference
    assert "include=feeding,health,sleepSegments,sleepCycle,growth,memo" in api_reference
    assert "includeHistory=false" in api_reference
    assert "`nightSleepTrend`" in api_reference
    assert "`sleepCycleTrend`" in api_reference

    query = (SCRIPTS / "query-api.sh").read_text(encoding="utf-8")
    assert "result = $FILTER" not in query
    updater = (SCRIPTS / "check-update.sh").read_text(encoding="utf-8")
    assert "raw.githubusercontent.com" not in updater
    assert "fast-forward" not in updater
    analyzer = (SCRIPTS / "analyze-event.sh").read_text(encoding="utf-8")
    assert '"data.recordId"' in analyzer
    assert 'call_time date-of "$startTime"' in analyzer
    assert 'temp_status = "发烧"' not in analyzer
    assert 'temp_status = "低烧"' not in analyzer
    assert 'recorded_at >= anchor_time' in analyzer

    playbook = (SKILL_DIR / "resources" / "webhook-analysis.md").read_text(encoding="utf-8")
    assert "data.changes" in playbook
    assert "changes.completed.new" in playbook
    assert "none_in_window" in playbook
    assert "`vitaminDGiven`" in playbook
    assert "`customName`" in playbook
    assert "`toothCodes` to `萌出牙齿`" in playbook
    assert "one simultaneous batch" in playbook


def main() -> None:
    tests = [
        test_time_helper,
        test_decode_json,
        test_query_api,
        test_check_update,
        test_analyze_event,
        test_day_snapshot,
        test_static_contracts,
    ]
    for test in tests:
        test()
        print(f"ok - {test.__name__}")
    print(f"{len(tests)} test groups passed")


if __name__ == "__main__":
    main()
