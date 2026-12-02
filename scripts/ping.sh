#!/usr/bin/env bash
# Sends one tiny message to Gemini via Antigravity CLI (agy) and saves the next
# 5-hour reset time reported by `agy -p /usage` to state/.
set -euo pipefail

say() { echo "$1"; echo "$1" >> "$GITHUB_STEP_SUMMARY"; }

if [ -z "${AGY_OAUTH_TOKEN:-}" ]; then
  echo "::error::Secret AGY_OAUTH_TOKEN is not set. Run 'agy' on Linux to sign in with Google, then add ~/.gemini/antigravity-cli/antigravity-oauth-token as the AGY_OAUTH_TOKEN repository secret."
  exit 1
fi

if ! jq -e . >/dev/null 2>&1 <<<"$AGY_OAUTH_TOKEN"; then
  echo "::error::Secret AGY_OAUTH_TOKEN is not valid JSON. Copy the full contents of ~/.gemini/antigravity-cli/antigravity-oauth-token."
  exit 1
fi

mkdir -p "$HOME/.gemini/antigravity-cli" state
umask 077
printf '%s\n' "$AGY_OAUTH_TOKEN" > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
umask 022

MODEL="${AGY_MODEL:-gemini-4-hydrogen-low}"
QUOTA_GROUP="${AGY_QUOTA_GROUP:-Gemini Models}"

read_reset_from_usage() {
  local usage_out line ts epoch
  usage_out=$(agy -p /usage 2>/dev/null || true)
  [ -n "$usage_out" ] && echo "$usage_out" >&2
  # Non-TTY output (tab-separated ISO-8601):
  # Gemini Models	Five Hour Limit Remaining	74%	2026-12-02T10:24:34Z
  # TTY output:
  # Gemini Models          Five Hour Limit Remaining  79%   2026-12-02 10:24 UTC
  line=$(grep -F "$QUOTA_GROUP" <<<"$usage_out" | grep -F "Five Hour Limit Remaining" | head -n 1 || true)
  if [[ "$line" =~ ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) ]]; then
    ts="${BASH_REMATCH[1]}"
  elif [[ "$line" =~ ([0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[0-9]{2}:[0-9]{2}[[:space:]]+UTC) ]]; then
    ts="${BASH_REMATCH[1]}"
  else
    return 1
  fi
  epoch=$(date -u -d "$ts" +%s 2>/dev/null || echo 0)
  if [ "$epoch" -gt 0 ]; then
    echo "$epoch"
    return 0
  fi
  return 1
}

reset=""
for attempt in 1 2 3; do
  set +e
  out=$(agy \
    -p "Reply with the single word: ok" \
    --model "$MODEL" \
    --output-format json \
    --disable-slash-commands \
    --print-timeout 2m)
  rc=$?
  set -e

  now=$(date +%s)
  status=$(jq -r '.status // empty' <<<"$out" 2>/dev/null || true)
  reply=$(jq -r '.response // empty' <<<"$out" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')
  err_msg=$(jq -r '.error // empty' <<<"$out" 2>/dev/null || true)

  echo "Antigravity ($MODEL) status=${status:-exit_$rc} reply=${reply:-<nothing>}"
  [ -n "$err_msg" ] && echo "Error: $err_msg"

  reset=$(read_reset_from_usage || true)

  if [ -z "$reset" ]; then
    if [ "$rc" -ne 0 ] || [ "$status" != "SUCCESS" ]; then
      if [ "$attempt" -lt 3 ]; then
        sleep 10
        continue
      fi
      echo "::error::Ping failed and /usage returned no reset time. AGY_OAUTH_TOKEN may be expired or invalid."
      exit 1
    fi
    echo "::warning::Antigravity replied but /usage returned no active 5-hour reset time. Checking again in 30 minutes."
    reset=$((now + 1800))
  elif [ $((reset - now)) -lt 300 ] && [ "$attempt" -lt 3 ]; then
    # Landed just before the old window ended: wait for the reset and ping again.
    wait_s=$(( reset - now + MARGIN_SECONDS ))
    [ "$wait_s" -lt 0 ] && wait_s=0
    sleep "$wait_s"
    continue
  fi
  break
done

echo "$reset" > state/next-reset
if [ -n "${CONSUME:-}" ]; then
  echo "$CONSUME" > state/consumed-plan
  say "Plan done, back to auto."
fi
say "### Next reset: $(TZ=$TIMEZONE date -d "@$reset" '+%a %-I:%M %p %Z')"
