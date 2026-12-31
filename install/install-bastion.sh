#!/bin/bash
# install-bastion.sh — idempotent installer for muse-bridge + reverse-tunnel
# endpoint on the bastion host (Rocky 9 tested).
# Run as root on the bastion with payload dir as $1 containing:
#   bridge.py muse-bridge.service muse-queue-shell
#   id_muse_bridge.pub id_reverse_tunnel.pub
# Never prints the bridge token. Safe to re-run.
set -euo pipefail
PAYLOAD="${1:?payload dir required}"
[ "$(id -u)" = 0 ] || { echo "must run as root" >&2; exit 1; }

# --- users/groups -----------------------------------------------------------
getent group musebridge >/dev/null || groupadd --system musebridge
getent group musequeue  >/dev/null || groupadd --system musequeue
id musebridge >/dev/null 2>&1 || useradd --system --gid musebridge \
  --home-dir /opt/muse-bridge --shell /sbin/nologin musebridge
id musequeue >/dev/null 2>&1 || useradd --system --gid musequeue \
  --groups musebridge --home-dir /home/musequeue --create-home \
  --shell /bin/bash musequeue
usermod -a -G musebridge musequeue

# --- bridge files + queue ---------------------------------------------------
install -d -o root -g root -m 755 /opt/muse-bridge
install -d -o musebridge -g musebridge -m 2770 \
  /opt/muse-bridge/queue /opt/muse-bridge/queue/pending /opt/muse-bridge/queue/done
install -o root -g root -m 644 "$PAYLOAD/bridge.py" /opt/muse-bridge/bridge.py
install -o root -g root -m 755 "$PAYLOAD/muse-queue-shell" /usr/local/bin/muse-queue-shell
install -o root -g root -m 644 "$PAYLOAD/muse-bridge.service" /etc/systemd/system/muse-bridge.service

# --- token (generate once, never print) -------------------------------------
install -d -o root -g musebridge -m 750 /etc/muse-bridge
if [ ! -s /etc/muse-bridge/token ]; then
  umask 027
  openssl rand -hex 32 > /etc/muse-bridge/token
fi
chown root:musebridge /etc/muse-bridge/token
chmod 640 /etc/muse-bridge/token

# --- courier authorized_keys (forced command only) --------------------------
install -d -o musequeue -g musequeue -m 700 /home/musequeue/.ssh
COURIER_KEY="$(cat "$PAYLOAD/id_muse_bridge.pub")"
printf 'command="/usr/local/bin/muse-queue-shell",restrict %s\n' "$COURIER_KEY" \
  > /home/musequeue/.ssh/authorized_keys
chown musequeue:musequeue /home/musequeue/.ssh/authorized_keys
chmod 600 /home/musequeue/.ssh/authorized_keys

# --- reverse-tunnel endpoint: autossh key into root -------------------------
install -d -o root -g root -m 700 /root/.ssh
touch /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys
RT_KEY="$(cat "$PAYLOAD/id_reverse_tunnel.pub")"
grep -qsF "$RT_KEY" /root/.ssh/authorized_keys || echo "$RT_KEY" >> /root/.ssh/authorized_keys

# --- operator alias muse-vm-tailscale (bastion root -> Muse via -R 2222) ---
if [ ! -f /root/.ssh/id_muse_vm_tailscale ]; then
  ssh-keygen -t ed25519 -N '' -C 'root@bastion' \
    -f /root/.ssh/id_muse_vm_tailscale >/dev/null
fi
touch /root/.ssh/config; chmod 600 /root/.ssh/config
if ! grep -qs '^Host muse-vm-tailscale' /root/.ssh/config; then
  cat >> /root/.ssh/config <<'EOF'

Host muse-vm-tailscale
    HostName 127.0.0.1
    Port 2222
    User root
    IdentityFile /root/.ssh/id_muse_vm_tailscale
    IdentitiesOnly yes
    BatchMode yes
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    ConnectTimeout 20
EOF
fi

# --- Hermes: token into .env (value never printed) + custom provider --------
HERMES_ENV=/root/.hermes/.env
HERMES_CFG=/root/.hermes/config.yaml
if [ -f "$HERMES_ENV" ]; then
  TOKEN_VAL="$(cat /etc/muse-bridge/token)"
  if grep -qs '^HERMES_CUSTOM_MUSE_BRIDGE_API_KEY=' "$HERMES_ENV"; then
    sed -i "s|^HERMES_CUSTOM_MUSE_BRIDGE_API_KEY=.*|HERMES_CUSTOM_MUSE_BRIDGE_API_KEY=$TOKEN_VAL|" "$HERMES_ENV"
  else
    printf '\nHERMES_CUSTOM_MUSE_BRIDGE_API_KEY=%s\n' "$TOKEN_VAL" >> "$HERMES_ENV"
  fi
  unset TOKEN_VAL
  chmod 600 "$HERMES_ENV"
fi
if [ -f "$HERMES_CFG" ] && ! grep -qs 'name: muse-bridge' "$HERMES_CFG"; then
  cp -a "$HERMES_CFG" "$HERMES_CFG.bak-muse-bridge-$(date +%Y%m%d%H%M%S)"
  python3 - "$HERMES_CFG" <<'PYEOF'
import sys
path = sys.argv[1]
lines = open(path).read().splitlines(keepends=True)
block = (
    "  - name: muse-bridge\n"
    "    base_url: http://127.0.0.1:8765/v1\n"
    "    key_env: HERMES_CUSTOM_MUSE_BRIDGE_API_KEY\n"
    "    model: muse\n"
    "    api_mode: chat_completions\n"
    "    models:\n"
    "      muse: {}\n"
    "    models_discovered: false\n"
)
for i, line in enumerate(lines):
    if line.rstrip() == "custom_providers:":
        lines[i+1:i+1] = [block]
        break
else:
    lines.append("\ncustom_providers:\n" + block)
open(path, "w").writelines(lines)
PYEOF
  python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1])); print('hermes config yaml OK')" "$HERMES_CFG"
fi

# --- service ----------------------------------------------------------------
systemctl daemon-reload
systemctl enable muse-bridge >/dev/null
systemctl restart muse-bridge
sleep 2
echo "muse-bridge: $(systemctl is-active muse-bridge)"
ss -tln | grep ':8765 ' || { echo "ERROR: nothing listening on 8765" >&2; exit 1; }
echo "OPERATOR_PUBKEY=$(cat /root/.ssh/id_muse_vm_tailscale.pub)"
echo "INSTALL_OK"
