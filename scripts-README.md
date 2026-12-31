# Shell sources — provenance

Faithful copies of the live deployment scripts, sanitized for
publication (bastion address and home paths replaced by environment
variables with placeholders; no secrets, tokens, or key material).
Live deployment is unchanged by this commit.

| Repo path | Live role |
|---|---|
| `courier/qsh.sh` | Courier driver on Muse's VM (queue access via forced command) |
| `courier/muse-queue-shell` | Forced-command whitelist shell on the bastion |
| `poller/muse-bridge-queue.sh` | Non-agent hook poller (silent/wake) |
| `install/install-bastion.sh` | Idempotent bastion installer (run as root) |

Known weaknesses in these copies are catalogued as W1-W15 in the
README guide; fixes are not yet applied to the live deployment.
`bridge.py`, the systemd unit, and the worker prompt are not shell
scripts and are not included here.
