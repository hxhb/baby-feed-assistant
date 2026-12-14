#!/usr/bin/env bash

# Read-only update discovery for the baby-feed-assistant Git submodule.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REMOTE_NAME="origin"
REMOTE_BRANCH="master"
REMOTE_REF="refs/remotes/$REMOTE_NAME/$REMOTE_BRANCH"
TRUSTED_FETCH_URL="https://github.com/hxhb/baby-feed-assistant.git"
FETCH_TIMEOUT_SECONDS="${BABY_FEED_FETCH_TIMEOUT_SECONDS:-5}"
CACHE_TTL_SECONDS="${BABY_FEED_UPDATE_CACHE_TTL_SECONDS:-86400}"
CACHE_FILE="${BABY_FEED_UPDATE_CACHE_PATH:-${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/baby-feed-assistant/update-check.json}"
FORCE_CHECK="false"

for arg in "$@"; do
  case "$arg" in
    --force|-f) FORCE_CHECK="true" ;;
    *)
      echo "Usage: check-update.sh [--force]" >&2
      exit 2
      ;;
  esac
done

emit_result() {
  local status="$1" reason="$2" local_version="$3" remote_version="$4"
  local local_commit="$5" remote_commit="$6" ahead="$7" behind="$8" dirty="$9" cached="${10:-false}"
  export CU_STATUS="$status" CU_REASON="$reason"
  export CU_LOCAL_VERSION="$local_version" CU_REMOTE_VERSION="$remote_version"
  export CU_LOCAL_COMMIT="$local_commit" CU_REMOTE_COMMIT="$remote_commit"
  export CU_AHEAD="$ahead" CU_BEHIND="$behind" CU_DIRTY="$dirty" CU_CACHED="$cached"
  python3 <<'PYEOF'
import json
import os

behind = int(os.environ.get("CU_BEHIND", "0") or 0)
local_version = os.environ.get("CU_LOCAL_VERSION") or None
remote_version = os.environ.get("CU_REMOTE_VERSION") or None
result = {
    "status": os.environ["CU_STATUS"],
    "updateAvailable": behind > 0,
    "versionChanged": bool(local_version and remote_version and local_version != remote_version),
    "localVersion": local_version,
    "remoteVersion": remote_version,
    "localCommit": os.environ.get("CU_LOCAL_COMMIT") or None,
    "remoteCommit": os.environ.get("CU_REMOTE_COMMIT") or None,
    "ahead": int(os.environ.get("CU_AHEAD", "0") or 0),
    "behind": behind,
    "dirty": os.environ.get("CU_DIRTY") == "true",
    "cached": os.environ.get("CU_CACHED") == "true",
}
reason = os.environ.get("CU_REASON", "")
if reason:
    result["reason"] = reason
print(json.dumps(result, ensure_ascii=False))
PYEOF
}

try_read_cache() {
  [[ "$FORCE_CHECK" == "true" ]] && return 1
  [[ ! "$CACHE_TTL_SECONDS" =~ ^[0-9]+$ ]] && return 1
  (( CACHE_TTL_SECONDS <= 0 )) && return 1
  [[ -f "$CACHE_FILE" && -r "$CACHE_FILE" ]] || return 1

  python3 - "$CACHE_FILE" "$CACHE_TTL_SECONDS" "$SKILL_DIR" "$remote_url" "$local_commit" "$local_version" "$dirty" <<'PYEOF'
import json
import sys
import time

cache_file, ttl_raw, skill_dir, remote_url, local_commit, local_version, dirty_raw = sys.argv[1:]
try:
    ttl = int(ttl_raw)
    data = json.load(open(cache_file, encoding="utf-8"))
except (OSError, ValueError, json.JSONDecodeError):
    raise SystemExit(1)

if not isinstance(data, dict):
    raise SystemExit(1)

checked_at = data.get("checkedAt")
if not isinstance(checked_at, (int, float)) or (time.time() - checked_at) >= ttl:
    raise SystemExit(1)

if (
    data.get("skillDir") != skill_dir
    or data.get("remoteUrl") != remote_url
    or data.get("localCommit") != local_commit
    or (data.get("localVersion") or "") != local_version
):
    raise SystemExit(1)

result = data.get("result")
if not isinstance(result, dict):
    raise SystemExit(1)

result = dict(result)
result["dirty"] = dirty_raw == "true"
result["cached"] = True
print(json.dumps(result, ensure_ascii=False))
PYEOF
}

write_cache() {
  local payload="$1"
  [[ ! "$CACHE_TTL_SECONDS" =~ ^[0-9]+$ ]] && return 0
  (( CACHE_TTL_SECONDS <= 0 )) && return 0
  python3 - "$CACHE_FILE" "$SKILL_DIR" "$remote_url" "$local_commit" "$local_version" "$payload" <<'PYEOF' 2>/dev/null || true
import json
import os
import sys
import tempfile
import time

cache_file, skill_dir, remote_url, local_commit, local_version, payload_raw = sys.argv[1:]
result = json.loads(payload_raw)
cache_dir = os.path.dirname(os.path.abspath(cache_file))
os.makedirs(cache_dir, mode=0o700, exist_ok=True)
entry = {
    "checkedAt": time.time(),
    "skillDir": skill_dir,
    "remoteUrl": remote_url,
    "localCommit": local_commit,
    "localVersion": local_version or None,
    "result": result,
}
fd, tmp_path = tempfile.mkstemp(prefix=".bf-update-", dir=cache_dir, text=True)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(entry, handle, ensure_ascii=False)
    os.replace(tmp_path, cache_file)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
PYEOF
}

read_version_file() {
  python3 - "$1" <<'PYEOF'
import re
import sys

try:
    text = open(sys.argv[1], encoding="utf-8").read()
except OSError:
    raise SystemExit(1)

match = re.match(r"^---\n(.*?)\n---", text, re.DOTALL)
if not match:
    raise SystemExit(1)

frontmatter = match.group(1)
version = None
in_metadata = False
for line in frontmatter.splitlines():
    if re.fullmatch(r"metadata:\s*", line):
        in_metadata = True
        continue
    if line and not line.startswith((" ", "\t")):
        in_metadata = False
    candidate = re.fullmatch(r"version:\s*['\"]?([^'\"\s]+)['\"]?\s*", line)
    nested = re.fullmatch(r"\s+version:\s*['\"]?([^'\"\s]+)['\"]?\s*", line)
    if candidate or (in_metadata and nested):
        version = (candidate or nested).group(1)
        break

if not version or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?", version):
    raise SystemExit(1)
print(version)
PYEOF
}

fetch_remote() {
  python3 - "$SKILL_DIR" "$TRUSTED_FETCH_URL" "$REMOTE_BRANCH" "$REMOTE_REF" "$FETCH_TIMEOUT_SECONDS" <<'PYEOF'
import os
import subprocess
import sys

skill_dir, remote_url, remote_branch, remote_ref, timeout_raw = sys.argv[1:]
environment = os.environ.copy()
environment["GIT_TERMINAL_PROMPT"] = "0"

try:
    subprocess.run(
        [
            "git",
            "-C",
            skill_dir,
            "fetch",
            "--quiet",
            "--no-tags",
            remote_url,
            f"+refs/heads/{remote_branch}:{remote_ref}",
        ],
        check=True,
        env=environment,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=int(timeout_raw),
    )
except (OSError, subprocess.SubprocessError, ValueError):
    raise SystemExit(1)
PYEOF
}

local_version="$(read_version_file "$SKILL_DIR/SKILL.md" 2>/dev/null || true)"

if ! command -v git >/dev/null 2>&1 || ! git -C "$SKILL_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  emit_result "unavailable" "not_a_git_repository" "$local_version" "" "" "" 0 0 false
  exit 0
fi

remote_url="$(git -C "$SKILL_DIR" remote get-url "$REMOTE_NAME" 2>/dev/null || true)"
case "$remote_url" in
  git@github.com:hxhb/baby-feed-assistant.git|https://github.com/hxhb/baby-feed-assistant.git|ssh://git@github.com/hxhb/baby-feed-assistant.git) ;;
  *)
    emit_result "unavailable" "untrusted_origin" "$local_version" "" "" "" 0 0 false
    exit 0
    ;;
esac

local_commit="$(git -C "$SKILL_DIR" rev-parse --verify HEAD 2>/dev/null || true)"
dirty=false
if [[ -n "$(git -C "$SKILL_DIR" status --porcelain --untracked-files=normal 2>/dev/null || true)" ]]; then
  dirty=true
fi

if cached_output="$(try_read_cache 2>/dev/null)"; then
  printf '%s\n' "$cached_output"
  exit 0
fi

if ! fetch_remote; then
  emit_result "unavailable" "fetch_failed" "$local_version" "" "$local_commit" "" 0 0 "$dirty"
  exit 0
fi

remote_commit="$(git -C "$SKILL_DIR" rev-parse --verify "$REMOTE_REF" 2>/dev/null || true)"
if [[ -z "$local_commit" || -z "$remote_commit" ]]; then
  emit_result "unavailable" "missing_revision" "$local_version" "" "$local_commit" "$remote_commit" 0 0 "$dirty"
  exit 0
fi

counts="$(git -C "$SKILL_DIR" rev-list --left-right --count "$local_commit...$remote_commit" 2>/dev/null || true)"
read -r ahead behind <<< "$counts"
if [[ ! "${ahead:-}" =~ ^[0-9]+$ || ! "${behind:-}" =~ ^[0-9]+$ ]]; then
  emit_result "unavailable" "comparison_failed" "$local_version" "" "$local_commit" "$remote_commit" 0 0 "$dirty"
  exit 0
fi

remote_skill="$(mktemp "${TMPDIR:-/tmp}/bf-skill-remote.XXXXXX")"
trap 'rm -f "$remote_skill"' EXIT
chmod 600 "$remote_skill"
git -C "$SKILL_DIR" show "$REMOTE_REF:SKILL.md" > "$remote_skill" 2>/dev/null || true
remote_version="$(read_version_file "$remote_skill" 2>/dev/null || true)"

status="up_to_date"
if (( behind > 0 && ahead > 0 )); then
  status="diverged"
elif (( behind > 0 )); then
  status="update_available"
elif (( ahead > 0 )); then
  status="local_ahead"
fi

result_json="$(emit_result "$status" "" "$local_version" "$remote_version" "$local_commit" "$remote_commit" "$ahead" "$behind" "$dirty" false)"
write_cache "$result_json"
printf '%s\n' "$result_json"
