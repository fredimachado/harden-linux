#!/usr/bin/env bash
# Stage 1 and the gate, through the real launcher: admin user, Tailscale, state file, expiry check,
# and the proof of a NEW key-only login over the tailnet. Nothing is locked: in every case the
# public door (root + password) must still be open afterwards.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

ADMIN_PASSWORD="admin-console-pw-$$"
admin_key=""

forget_state() { e2e_client rm -rf /e2e/state; }
state_ip() { e2e_client python3 -I -c 'import json; print(json.load(open("/e2e/state/target.json"))["tailnet_ipv4"])'; }
no_secret_in_output() { # <what> <secret>...
  local what="$1" secret
  shift
  for secret in "$@"; do
    ! grep -qF -- "$secret" <<<"$out" || { echo "$out"; fail "$what: the output contains a secret"; }
  done
}

e2e_up
admin_key="$(e2e_keypair admin)"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD
export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"
e2e_write_inventory

# 1. fresh server, password mode: the server ends on the tailnet, the public door still open
e2e_reset_target
authkey="$(e2e_authkey)"
TS_AUTHKEY="$authkey" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden_stage1 target --password
succeeded "fresh server"
grep -qF 'first run' <<<"$out" || { echo "$out"; fail "first run not announced"; }
assert_tailnet_ssh_works deploy "$admin_key"
e2e_tailnet_ssh deploy "$admin_key" sudo -n true || fail "deploy has no passwordless sudo"
tailnet_ip="$(e2e_target_tailnet_ip)"
[ "$(state_ip)" = "$tailnet_ip" ] || fail "state file says '$(state_ip)', the tailnet says '$tailnet_ip'"
[ "$(e2e_target cat /var/lib/harden-linux/tailnet-ipv4)" = "$tailnet_ip" ] || fail "no tailnet-ipv4 marker on the server"
assert_public_ssh_password_works
[ "$(e2e_target passwd -S deploy | cut -d' ' -f2)" = P ] || fail "deploy has no usable console password"
shadow_entry="$(e2e_target getent shadow deploy)" # captured first, see the note at e2e_target in lib.sh
grep -q '^deploy:\$6\$' <<<"$shadow_entry" || fail "deploy's password is not a SHA-512 hash"
[ "$(e2e_target ls /etc/ssh/sshd_config.d)" = 50-cloud-init.conf ] || fail "stage 1 touched /etc/ssh/sshd_config.d: $(e2e_target ls /etc/ssh/sshd_config.d)"
[ -z "$(e2e_target sh -c 'ls /run | grep -i authkey || true')" ] || fail "the staged auth key is still in /run"
# The node joins with Tailscale's own firewall rules off (--netfilter-mode=off): stage 2 has not run,
# so nothing else can have removed them.
ts_rules="$(e2e_target sh -c "iptables -S | grep -E -- '(^-N|-j) ts-' || true")"
[ -z "$ts_rules" ] || fail "the node joined with Tailscale's own firewall rules: $ts_rules"
no_secret_in_output "fresh server" "$authkey" "$ADMIN_PASSWORD" "$E2E_ROOT_PASSWORD" '$6$'
pass "fresh server: on the tailnet, admin ssh proven, public door open, no firewall rules of Tailscale's, no secret printed"

# 2. later run: nothing to give, stage 1 skipped, gate passes, nothing changes
harden_stage1 target
succeeded "later run"
grep -qF 'later run' <<<"$out" && grep -qF 'skipping stage 1' <<<"$out" || { echo "$out"; fail "later run not announced"; }
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "later run changed something"; }
pass "later run: announced, stage 1 skipped, gate passes, changed=0"

# 2b. the address can also come from --tailnet-address instead of the state file
forget_state
harden_stage1 target --tailnet-address "$tailnet_ip"
succeeded "later run by address"
grep -qF 'later run' <<<"$out" || { echo "$out"; fail "later run by address not announced"; }
[ ! -e "$E2E_WORK/state/target.json" ] || fail "a later run wrote a state file"
pass "--tailnet-address selects the later-run path and the gate runs over it"

# 3. stage 1 again, state gone, no auth key: already on the tailnet, nothing to join, state is back
harden_stage1 target --password
succeeded "stage 1 without state"
grep -qF 'first run' <<<"$out" || { echo "$out"; fail "first run not announced"; }
[ "$(state_ip)" = "$tailnet_ip" ] || fail "state file not rewritten with $tailnet_ip"
[ "$(e2e_target passwd -S deploy | cut -d' ' -f2)" = P ] || fail "an empty console password changed the account"
pass "stage 1 without state and without an auth key: exit 0, state file is back"

# 3b. stage 1 twice changes nothing (a silent --tailnet-address forces the first-run path)
harden_stage1 target --password --tailnet-address 100.64.0.99
succeeded "stage 1 twice"
grep -qF 'first run' <<<"$out" || { echo "$out"; fail "first run not announced"; }
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second stage 1 changed something"; }
pass "stage 1 is idempotent: second run changed=0"

# 4. fresh server and no auth key: refused, TS_AUTHKEY named, public door open
e2e_reset_target
harden_stage1 target --password
refused "no auth key" "TS_AUTHKEY"
assert_public_ssh_password_works
[ ! -e "$E2E_WORK/state/target.json" ] || fail "state file written although the server is not on the tailnet"
pass "no auth key: stops in stage 1, names TS_AUTHKEY, public ssh intact"

# 5. gate blocked by the tailnet's access rules
e2e_reset_target
e2e_write_inventory tailnet_gate_timeout=10
e2e_block_control_machine
TS_AUTHKEY="$(e2e_authkey)" harden_stage1 target --password
refused "blocked by access rules" "access rules"
assert_public_ssh_password_works
e2e_target_tailnet_ip >/dev/null || fail "stage 1 did not complete: target not on the tailnet"
[ -f "$E2E_WORK/state/target.json" ] || fail "no state file after a completed stage 1"
e2e_unblock_control_machine
harden_stage1 target
succeeded "rerun after unblocking"
pass "blocked control machine: stops at the gate, public ssh intact; works once unblocked"
e2e_write_inventory

# 6. wrong admin key: the stage-1 password must not be able to satisfy the gate
e2e_reset_target
wrong_key="$(e2e_keypair wrong-admin)"
# the admin console password equals the root password the run connects with: a gate that let the
# password through would succeed
TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$E2E_ROOT_PASSWORD" harden_stage1 target --password --admin-key "$wrong_key"
refused "wrong admin key" "--admin-key"
grep -qF 'NOT been touched' <<<"$out" || { echo "$out"; fail "gate message lacks 'NOT been touched'"; }
assert_public_ssh_password_works
pass "wrong admin key: the gate refuses even though a password would work"

# 7. a node key that expires
e2e_node_expiry 180d
e2e_reset_target
TS_AUTHKEY="$(e2e_authkey)" harden_stage1 target --password
refused "expiring key" "tailscale_allow_key_expiry"
grep -qF 'expire' <<<"$out" || { echo "$out"; fail "expiry message lacks 'expire'"; }
assert_public_ssh_password_works
[ -f "$E2E_WORK/state/target.json" ] || fail "state file must exist before the expiry check"
e2e_write_inventory tailscale_allow_key_expiry=true
forget_state
harden_stage1 target --password
succeeded "expiry accepted"
e2e_write_inventory
e2e_node_expiry 0
pass "expiring key: stops in stage 1; tailscale_allow_key_expiry lets it through"

# 8. key mode as a non-root bootstrap user, end to end
e2e_reset_target
bkey="$(e2e_keypair bootstrap)"
e2e_install_bootstrap_key ubuntu "$bkey.pub"
e2e_write_inventory bootstrap_user=ubuntu
TS_AUTHKEY="$(e2e_authkey)" harden_stage1 target --key "$bkey"
succeeded "key mode as ubuntu"
assert_tailnet_ssh_works deploy "$admin_key"
pass "--key as a non-root sudo user: on the tailnet, admin ssh over the tailnet works"
e2e_write_inventory

# leave a default server behind
e2e_reset_target
