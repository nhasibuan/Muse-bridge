#!/bin/bash
# qsh: run a whitelisted queue-shell command on the bastion as the
# restricted courier user 'musequeue'. The courier key (id_muse_bridge) can
# ONLY run /usr/local/bin/muse-queue-shell (forced command, restrict).
#
# Usage:
#   qsh.sh "poll"              -> VPS epoch + pending ids (one per line)
#   qsh.sh "cat pending <id>"  -> order JSON
#   qsh.sh "cat done <id>"     -> answer JSON, or "No such file" (bridge ate it)
#   qsh.sh "rm pending <id>"   -> remove order (prints "removed")
#   qsh.sh put <id>            -> put /tmp/answer-<id>.json to done/<id>
#   qsh.sh "<other probe>"     -> date +%s | df -h | free -m | uptime | ss -tln
#                                | systemctl is-active muse-bridge | echo ok
#
# The "put" subcommand reads the answer file ITSELF and pipes it into ssh,
# so callers never need shell stdin redirect (unreliable in some agent exec
# environments — it silently produced empty puts before). The id is validated
# locally and the JSON is validated locally before anything is sent.
set -euo pipefail
KEY="${MUSE_BRIDGE_COURIER_KEY:-$HOME/.ssh/id_muse_bridge}"
KNOWN="${MUSE_BRIDGE_KNOWN_HOSTS:-$HOME/.ssh/known_hosts_musebridge}"
HOST="${MUSE_BRIDGE_HOST:?set MUSE_BRIDGE_HOST to the bastion tailnet address}"
USER=musequeue
ID_RE='^[0-9a-f]{32}$'
if [ -z "${TUNNEL_PROXY:-}" ]; then
  export TUNNEL_PROXY="${HTTPS_PROXY%:*}:3130"
fi

# Hardening (2026-10-08): a hung SSH used to stall the whole worker run until
# the cron 600s timeout killed it, freezing the queue ~10 min (seen 11:51 WIB).
# ConnectTimeout only covers TCP connect and ServerAlive only applies after
# auth, so a proxy that accepts CONNECT then goes silent mid-handshake hangs
# forever. Bound every call well below 600s so a stuck run fails fast and the
# next 2-minute worker run retries. Probes: 90s. Put (piped answer): 180s.
SSH_TIMEOUT="${SSH_TIMEOUT:-90}"

ssh_base() {
  # One in-helper retry on transport failure (exit 255: banner timeout /
  # proxy flap, seen repeatedly 2026-12-22) so a single flap does not turn
  # into a worker error report. Disabled for put (stdin already consumed).
  local attempt rc
  for attempt in 1 2 3; do
    rc=0
    timeout "$SSH_TIMEOUT" ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=25 \
      -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN" \
      -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
      -o ProxyCommand="${MUSE_BRIDGE_PROXY_COMMAND:-python3 $HOME/.ssh/ts-connect.py %h %p}" \
      "$USER@$HOST" "$@" || rc=$?
    [ "$rc" = 255 ] && [ "$attempt" -lt 3 ] && [ "${QSH_RETRY:-1}" = 1 ] || return "$rc"
    sleep 5
  done
}

if [ "${1:-}" = "put" ] && [ -n "${2:-}" ]; then
  id="$2"
  [[ "$id" =~ $ID_RE ]] || { echo "qsh: bad id" >&2; exit 2; }
  f="/tmp/answer-$id.json"
  [ -f "$f" ] || { echo "qsh: answer file missing: $f" >&2; exit 2; }
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert isinstance(d,dict) and (d.get("content") or d.get("tool_calls")), "empty answer"' "$f" \
    || { echo "qsh: answer file invalid or empty" >&2; exit 2; }
  QSH_RETRY=0 SSH_TIMEOUT=180 ssh_base "put done $id" < "$f"
  exit $?
fi

# Pass-through: single remote command string, e.g. qsh.sh "poll".
ssh_base "$*"
