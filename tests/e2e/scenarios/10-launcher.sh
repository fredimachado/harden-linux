#!/usr/bin/env bash
# Drives the real launcher (harden.sh, or harden.ps1 with E2E_LAUNCHER=ps1) against the harness.
# Stage 1 so far is only preflight: it must connect over the public address, validate, install
# Python if missing, check the distribution, and change nothing else.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

out="" rc=0
# harden <args...>: run the launcher, keep its output in $out and its exit status in $rc.
harden() {
  rc=0
  out="$(e2e_harden "$@" 2>&1)" || rc=$?
}
refused() { # <what> <expected text>: the last run failed and said <text>
  [ "$rc" -ne 0 ] || { echo "$out"; fail "$1: expected a non-zero exit, got 0"; }
  grep -qF -- "$2" <<<"$out" || { echo "$out"; fail "$1: output lacks '$2'"; }
}
succeeded() { # <what>: the last run exited 0 and Ansible reported no failures
  [ "$rc" -eq 0 ] || { echo "$out"; fail "$1: exit $rc"; }
  grep -qF 'unreachable=0' <<<"$out" && grep -qF 'failed=0' <<<"$out" || { echo "$out"; fail "$1: no clean recap"; }
}

e2e_up
e2e_reset_target
export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"

# 1. a host that is not in the inventory
e2e_write_inventory
harden nosuchhost --password
refused "unknown host" "nosuchhost"
pass "host not in the inventory is refused and named"

# 2. first run without any way in
harden target
refused "no credentials" "first run needs --password or --key"
pass "first run without --password/--key is refused"

# 3. inventory validation: nothing may reach the server
e2e_write_inventory 'admin_ssh_public_key=ssh-ed25519 AAAA... you@laptop'
harden target --password
refused "placeholder admin key" "admin_ssh_public_key"
e2e_write_inventory admin_username=root
harden target --password
refused "admin root" "admin_username"
e2e_write_inventory 'public_ports=["80"]'
harden target --password
refused "bad port" "public_ports"
pass "invalid inventory values are refused by name"
e2e_write_inventory

# 4. password mode
harden target --password
succeeded "password run"
assert_public_ssh_password_works
pass "--password run succeeds and locks nothing"

# 5. wrong password
HARDEN_SSH_PASSWORD=not-the-password harden target --password
[ "$rc" -ne 0 ] || fail "wrong password: exit 0"
assert_public_ssh_password_works
pass "wrong password fails and public ssh still works"

# 6. key mode as a non-root bootstrap user (world-readable key file, become needed)
bkey="$(e2e_keypair bootstrap)"
e2e_install_bootstrap_key ubuntu "$bkey.pub"
e2e_write_inventory bootstrap_user=ubuntu
harden target --key "$bkey"
succeeded "key run as ubuntu"
pass "--key run as a non-root sudo user succeeds"
e2e_write_inventory

# 7. both ways in at once
harden target --password --key "$bkey"
refused "password and key" "--password"
grep -qF -- "--key" <<<"$out" || fail "password+key message does not mention --key"
pass "--password together with --key is refused"

# 8. python missing on the server
e2e_reset_target
e2e_target sh -ec 'DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq "python3*" "libpython3*" >/dev/null 2>&1; ! command -v python3'
harden target --password
succeeded "run without python"
e2e_target sh -c 'command -v python3' >/dev/null || fail "python3 still missing on the server"
pass "python3 is installed when the server lacks it"
harden target --password
succeeded "second run"
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second run changed something"; }
pass "second run changes nothing"

# 9. later mode: an answering tailnet address skips stage 1 (the public address stands in for it)
harden target --tailnet-address "$E2E_PUBLIC_IP"
[ "$rc" -eq 0 ] || { echo "$out"; fail "later mode: exit $rc"; }
grep -qF 'later' <<<"$out" || { echo "$out"; fail "later mode not announced"; }
pass "an answering --tailnet-address selects the later-run path without credentials"

# 10. a tailnet address that is silent
harden target --tailnet-address 100.64.0.99
refused "silent tailnet address" "100.64.0.99"
grep -qF -- "--password" <<<"$out" || fail "silent address message does not mention --password"
pass "a silent tailnet address is explained, not guessed around"

# 11. the state file supplies the address
mkdir -p "$E2E_WORK/state"
printf '{"tailnet_ipv4": "%s"}\n' "$E2E_PUBLIC_IP" >"$E2E_WORK/state/target.json"
harden target
[ "$rc" -eq 0 ] || { echo "$out"; fail "state file: exit $rc"; }
grep -qF 'later' <<<"$out" || { echo "$out"; fail "state-file run not in later mode"; }
pass "the state file's tailnet address is used"
e2e_client rm -rf /e2e/state

# 12. refusals that would otherwise be prompts (there is no terminal here)
HARDEN_SSH_PASSWORD= harden target --password
refused "no password and no terminal" "HARDEN_SSH_PASSWORD"
e2e_client sh -c 'rm -f /e2e/keys/locked /e2e/keys/locked.pub && ssh-keygen -q -t ed25519 -N secretpass -f /e2e/keys/locked'
harden target --key "$E2E_WORK/keys/locked"
refused "passphrase key and no terminal" "passphrase"
pass "a missing password or a passphrase-protected key is refused when there is no terminal to ask on"

# 13. an unsupported distribution
e2e_reset_target ubuntu:20.04
harden target --password
refused "unsupported distribution" "20.04"
grep -qF '22.04' <<<"$out" && grep -qF '24.04' <<<"$out" || { echo "$out"; fail "supported versions not listed"; }
pass "Ubuntu 20.04 is refused with the supported versions listed"

# leave a default server behind
e2e_reset_target
