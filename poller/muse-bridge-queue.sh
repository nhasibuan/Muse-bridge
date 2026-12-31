#!/usr/bin/env bash
set -uo pipefail
# shellcheck disable=SC1090 # runtime path is provided by the hook system
source "$HATCH_HOOK_RUNTIME"

state_file="$HATCH_HOOK_STATE_DIR/poll-failures"
failures=0
[ -f "$state_file" ] && failures=$(cat "$state_file" 2>/dev/null || echo 0)
case "$failures" in (*[!0-9]*|'') failures=0;; esac

out=$("${QSH:-$HOME/muse-bridge/qsh.sh}" "poll" 2>&1)
rc=$?

if [ $rc -ne 0 ]; then
  failures=$((failures+1))
  if [ "${HATCH_HOOK_DRY_RUN:-0}" != "1" ]; then
    mkdir -p "$HATCH_HOOK_STATE_DIR"
    printf '%s' "$failures" > "$state_file"
  fi
  log "poll_failed" "{\"rc\":$rc,\"consecutive\":$failures}"
  if [ "$failures" -ge 3 ]; then
    if [ "${HATCH_HOOK_DRY_RUN:-0}" != "1" ]; then printf '0' > "$state_file"; fi
    wake "muse-bridge queue poll failed $failures times consecutively (last rc=$rc)" "{\"rc\":$rc,\"consecutive\":$failures}"
  else
    silent "muse-bridge poll failed (rc=$rc, consecutive=$failures); waiting for 3 consecutive before waking" "{\"rc\":$rc,\"consecutive\":$failures}"
  fi
  exit 0
fi

if [ "${HATCH_HOOK_DRY_RUN:-0}" != "1" ]; then
  mkdir -p "$HATCH_HOOK_STATE_DIR"
  printf '0' > "$state_file"
fi

ids=$(printf '%s\n' "$out" | tail -n +2 | grep -E '^[0-9a-f]{32}$' || true)
if [ -n "$ids" ]; then
  count=$(printf '%s\n' "$ids" | wc -l | tr -d ' ')
  id_json=$(printf '%s\n' "$ids" | jq -R . | jq -s -c .)
  log "pending_orders" "{\"count\":$count}"
  wake "muse-bridge queue has $count pending order(s)" "{\"pending_ids\":$id_json}"
else
  silent "muse-bridge queue empty" '{}'
fi
