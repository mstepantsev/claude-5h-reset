#!/usr/bin/env bash
# Sends one tiny message to Gemini CLI and saves the next reset time to state/.
set -euo pipefail

say() { echo "$1"; echo "$1" >> "$GITHUB_STEP_SUMMARY"; }

if [ -z "${GEMINI_OAUTH_CREDS:-}" ]; then
  echo "::error::Secret GEMINI_OAUTH_CREDS is not set. Run 'npx @google/gemini-cli' locally to sign in with Google, then add ~/.gemini/oauth_creds.json as the GEMINI_OAUTH_CREDS repository secret."
  exit 1
fi

if ! jq -e . >/dev/null 2>&1 <<<"$GEMINI_OAUTH_CREDS"; then
  echo "::error::Secret GEMINI_OAUTH_CREDS is not valid JSON. Copy the full contents of ~/.gemini/oauth_creds.json."
  exit 1
fi

mkdir -p "$HOME/.gemini" state
umask 077
printf '%s\n' "$GEMINI_OAUTH_CREDS" > "$HOME/.gemini/oauth_creds.json"
cat > "$HOME/.gemini/settings.json" <<'EOF'
{
  "security": {
    "auth": {
      "selectedType": "oauth-personal"
    }
  }
}
EOF
umask 022

# Prevent Gemini CLI from hanging on interactive browser auth in CI.
export CI=true
export NO_BROWSER=true

MODEL="${GEMINI_MODEL:-gemini-2.5-pro}"
WINDOW="${WINDOW_SECONDS:-18000}"

parse_reset_delay() {
  local text="$1"
  local h=0 m=0 s=0
  # Match durations like "2h15m30s", "4h59m", "45m10s", "30s" (avoiding "500ms" etc.)
  if [[ "$text" =~ (^|[^a-zA-Z0-9])([0-9]+)h([0-9]+)m([0-9]+)s([^a-zA-Z0-9]|$) ]]; then
    h=${BASH_REMATCH[2]}; m=${BASH_REMATCH[3]}; s=${BASH_REMATCH[4]}
  elif [[ "$text" =~ (^|[^a-zA-Z0-9])([0-9]+)h([0-9]+)m([^a-zA-Z0-9]|$) ]]; then
    h=${BASH_REMATCH[2]}; m=${BASH_REMATCH[3]}
  elif [[ "$text" =~ (^|[^a-zA-Z0-9])([0-9]+)m([0-9]+)s([^a-zA-Z0-9]|$) ]]; then
    m=${BASH_REMATCH[2]}; s=${BASH_REMATCH[3]}
  elif [[ "$text" =~ (^|[^a-zA-Z0-9])([0-9]+)h([^a-zA-Z0-9]|$) ]]; then
    h=${BASH_REMATCH[2]}
  elif [[ "$text" =~ (^|[^a-zA-Z0-9])([0-9]+)m([^a-zA-Z0-9]|$) ]]; then
    m=${BASH_REMATCH[2]}
  elif [[ "$text" =~ (^|[^a-zA-Z0-9.])([0-9]+)s([^a-zA-Z0-9]|$) ]]; then
    s=${BASH_REMATCH[2]}
  else
    return 1
  fi
  echo $(( 10#$h * 3600 + 10#$m * 60 + 10#$s ))
}

tmp_out=$(mktemp)
tmp_err=$(mktemp)
trap 'rm -f "$tmp_out" "$tmp_err"' EXIT

reset=""
for attempt in 1 2 3; do
  set +e
  gemini \
    --model "$MODEL" \
    --output-format json \
    -p "Reply with the single word: ok" \
    >"$tmp_out" 2>"$tmp_err"
  rc=$?
  set -e

  now=$(date +%s)
  out=$(cat "$tmp_out")
  err=$(cat "$tmp_err")

  # Gemini CLI --output-format json emits a pretty-printed JSON object.
  if jq -e . >/dev/null 2>&1 <<<"$out"; then
    json="$out"
  else
    # Fallback: strip any non-JSON preamble before the first '{'.
    json=$(awk 'found || /^[[:space:]]*\{/ { found=1; print }' <<<"$out")
    if ! jq -e . >/dev/null 2>&1 <<<"$json"; then
      json=""
    fi
  fi

  reply=""
  err_msg=""
  if [ -n "$json" ]; then
    reply=$(jq -r '.response // empty' <<<"$json" 2>/dev/null || true)
    err_msg=$(jq -r '.error.message // empty' <<<"$json" 2>/dev/null || true)
  fi
  combined_err="${err_msg}${err_msg:+$'\n'}${err}"

  if [ "$rc" -eq 0 ] && [ -n "$reply" ] && [ -z "$err_msg" ]; then
    echo "Gemini ($MODEL) replied: $reply"
    # Gemini CLI does not return a server reset timestamp on normal replies,
    # so we track the window as now + WINDOW_SECONDS (default 5 hours).
    reset=$((now + WINDOW))
    break
  fi

  echo "Attempt $attempt failed (exit $rc)."
  [ -n "$combined_err" ] && echo "$combined_err"

  # If we hit a quota/rate-limit error, try to read the reset time instead of failing.
  if grep -Eqi '429|RESOURCE_EXHAUSTED|quota|rate.?limit' <<<"$combined_err"; then
    if delay=$(parse_reset_delay "$combined_err"); then
      reset=$((now + delay))
      if [ "$delay" -lt 300 ] && [ "$attempt" -lt 3 ]; then
        sleep $(( delay + MARGIN_SECONDS ))
        continue
      fi
      echo "::warning::Quota currently exhausted. Parsed reset in ${delay}s."
      break
    fi
    echo "::warning::Quota/rate-limit hit without a parseable reset time. Checking again in 30 minutes."
    reset=$((now + 1800))
    break
  fi

  if [ "$attempt" -lt 3 ]; then
    sleep 10
    continue
  fi

  echo "::error::Ping failed. GEMINI_OAUTH_CREDS may be expired or invalid."
  exit 1
done

echo "$reset" > state/next-reset
if [ -n "${CONSUME:-}" ]; then
  echo "$CONSUME" > state/consumed-plan
  say "Plan done, back to auto."
fi
say "### Next reset: $(TZ=$TIMEZONE date -d "@$reset" '+%a %-I:%M %p %Z')"
