#!/usr/bin/env bash
# Drives the real launcher (harden.sh, or harden.ps1 with E2E_LAUNCHER=ps1) against the harness.
# Launcher behaviour: argument and inventory refusals, password and key first contact, a missing
# Python, an unsupported distribution, a silent tailnet address. A successful run is a complete
# stage 1 + gate run, so the first one carries an auth key. The launcher sends a server that has
# state on file to the later-run path, so state is forgotten wherever a case needs the first run.
# Stage 1 and the gate themselves are 20-stage1.sh.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

forget_state() { e2e_client rm -rf /e2e/state; }

e2e_up
e2e_reset_target
export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"

# 1. a host that is not in the inventory
e2e_write_inventory
harden_stage1 nosuchhost --password
refused "unknown host" "nosuchhost"
pass "host not in the inventory is refused and named"

# 2. first run without any way in
harden_stage1 target
refused "no credentials" "first run needs --password or --key"
pass "first run without --password/--key is refused"

# 3. inventory validation: nothing may reach the server
e2e_write_inventory 'admin_ssh_public_key=ssh-ed25519 AAAA... you@laptop'
harden_stage1 target --password
refused "placeholder admin key" "admin_ssh_public_key"
e2e_write_inventory admin_username=root
harden_stage1 target --password
refused "admin root" "admin_username"
e2e_write_inventory 'public_ports=["80"]'
harden_stage1 target --password
refused "bad port" "public_ports"
pass "invalid inventory values are refused by name"
e2e_write_inventory

# 4. password mode
TS_AUTHKEY="$(e2e_authkey)" harden_stage1 target --password
succeeded "password run"
assert_public_ssh_password_works
pass "--password run succeeds and locks nothing"

# 5. wrong password
forget_state
HARDEN_SSH_PASSWORD=not-the-password harden_stage1 target --password
[ "$rc" -ne 0 ] || fail "wrong password: exit 0"
assert_public_ssh_password_works
pass "wrong password fails and public ssh still works"

# 6. key mode as a non-root bootstrap user (world-readable key file, become needed)
bkey="$(e2e_keypair bootstrap)"
e2e_install_bootstrap_key ubuntu "$bkey.pub"
e2e_write_inventory bootstrap_user=ubuntu
forget_state
harden_stage1 target --key "$bkey"
succeeded "key run as ubuntu"
pass "--key run as a non-root sudo user succeeds"
e2e_write_inventory

# 7. both ways in at once
harden_stage1 target --password --key "$bkey"
refused "password and key" "--password"
grep -qF -- "--key" <<<"$out" || fail "password+key message does not mention --key"
pass "--password together with --key is refused"

# 8. python missing on the server
e2e_reset_target
e2e_target sh -ec 'DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq "python3*" "libpython3*" >/dev/null 2>&1; ! command -v python3'
TS_AUTHKEY="$(e2e_authkey)" harden_stage1 target --password
succeeded "run without python"
e2e_target sh -c 'command -v python3' >/dev/null || fail "python3 still missing on the server"
pass "python3 is installed when the server lacks it"
# a silent --tailnet-address forces the first-run path although the state file is there
harden_stage1 target --password --tailnet-address 100.64.0.99
succeeded "second run"
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second run changed something"; }
pass "second run changes nothing"

# 9. a tailnet address that is silent
forget_state
harden_stage1 target --tailnet-address 100.64.0.99
refused "silent tailnet address" "100.64.0.99"
grep -qF -- "--password" <<<"$out" || fail "silent address message does not mention --password"
pass "a silent tailnet address is explained, not guessed around"

# 10. refusals that would otherwise be prompts (there is no terminal here)
forget_state
HARDEN_SSH_PASSWORD= harden_stage1 target --password
refused "no password and no terminal" "HARDEN_SSH_PASSWORD"
e2e_client sh -c 'rm -f /e2e/keys/locked /e2e/keys/locked.pub && ssh-keygen -q -t ed25519 -N secretpass -f /e2e/keys/locked'
harden_stage1 target --key "$E2E_WORK/keys/locked"
refused "passphrase key and no terminal" "passphrase"
pass "a missing password or a passphrase-protected key is refused when there is no terminal to ask on"

# 11. an unsupported distribution
e2e_reset_target ubuntu:20.04
harden_stage1 target --password
refused "unsupported distribution" "20.04"
grep -qF '22.04' <<<"$out" && grep -qF '24.04' <<<"$out" || { echo "$out"; fail "supported versions not listed"; }
pass "Ubuntu 20.04 is refused with the supported versions listed"

# leave a default server behind
e2e_reset_target
