#!/usr/bin/env bash
# The first experience: no host argument, no inventory file, questions instead of refusals.
#  - through the real launcher (harden.sh, or harden.ps1 with E2E_LAUNCHER=ps1): the host is optional
#    (the only host of the inventory is used, several are refused and listed, none and no terminal is
#    refused with a pointer to the guided setup), and --first-run forces stage 1 on a server that is
#    already on the tailnet;
#  - on a pseudo-terminal INSIDE the runner container (e2e_harden_pty, which bypasses the wrapper
#    script): the guided setup (answers validated and asked again, a summary that can be declined,
#    the inventory it writes, the run it goes on into) and the questions of a first run.
# Every complete run here is stage 1 + gate only (--skip-tags stage2,stage3).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

inventory_file="$E2E_WORK/inventory/hosts.yml"
stage1_only=(-- --skip-tags stage2,stage3)
# What the guided setup's inventory cannot say (it has no such questions): the harness's tailnet
# control server and the optional hardening switched off, as e2e_write_inventory does.
harness_vars='{"tailscale_login_server":"http://172.31.250.2:8080","os_baseline_upgrade_packages":false,"os_baseline_require_apparmor":false,"os_baseline_require_time_sync":false,"disable_ipv6_enabled":false,"fail2ban_enabled":false,"crowdsec_enabled":false,"auditd_enabled":false,"docker_lockdown_enabled":false}'

no_secret() { # <what> <file-or-"out"> <secret>...: the secret appears nowhere
  local what="$1" where="$2" secret
  shift 2
  for secret in "$@"; do
    if [ "$where" = out ]; then
      ! grep -qF -- "$secret" <<<"$out" || { echo "$out"; fail "$what: the output contains a secret"; }
    else
      ! grep -qF -- "$secret" "$where" || fail "$what: $where contains a secret"
    fi
  done
}
output_has() { # <what> <text>
  grep -qF -- "$2" <<<"$out" || { echo "$out"; fail "$1: the output lacks '$2'"; }
}
show() { [ -z "${E2E_SHOW:-}" ] || echo "$out"; } # E2E_SHOW=1: print every transcript
output_lacks() { # <what> <text>
  ! grep -qF -- "$2" <<<"$out" || { echo "$out"; fail "$1: the output has '$2'"; }
}

e2e_up
admin_key="$(e2e_keypair admin)"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD HARDEN_SSH_PASSWORD
e2e_reset_target
e2e_client sh -c 'rm -rf /e2e/inventory'

# 1. no host, no inventory, no terminal: refused, and told where the questions are
harden_stage1
refused "no host and no inventory" "guided setup"
[ ! -e "$inventory_file" ] || fail "an inventory was written without a terminal"
pass "no host, no inventory, no terminal: refused with a pointer to the guided setup"

# 1b. a host but no inventory: today's refusal, plus the pointer
harden_stage1 target --password
refused "host without inventory" "not found"
output_has "host without inventory" "guided setup"
pass "a host without an inventory is refused, with the pointer"

# 2. several hosts and no host argument: refused, every name listed
e2e_write_inventory
{
  cat "$inventory_file"
  sed -n '/^    target:/,$p' "$inventory_file" | sed 's/^    target:/    other:/'
} >"$inventory_file.two" && mv "$inventory_file.two" "$inventory_file"
harden_stage1
refused "two hosts" "target"
output_has "two hosts" "other"
pass "two hosts and no host argument: refused, both names listed"

# 2b. no hosts at all
printf 'all:\n  hosts: {}\n' >"$inventory_file"
harden_stage1
refused "no hosts" "no hosts"
pass "an inventory without hosts is refused"

# 3. exactly one host: it is used, and it is said so
e2e_write_inventory
HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD" TS_AUTHKEY="$(e2e_authkey)" harden_stage1 --password
succeeded "run without a host"
output_has "run without a host" "using target, the only host in"
assert_tailnet_ssh_works deploy "$admin_key"
pass "no host argument: the only host of the inventory is used (stage 1 and the gate)"

# 4. --first-run: the server answers on the tailnet, a plain call is a later run, --first-run is not
harden_stage1
succeeded "later run"
output_has "later run" "skipping stage 1"
harden_stage1 --first-run
refused "forced first run without a way in" "first run needs --password or --key"
HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD" harden_stage1 --first-run --password
succeeded "forced first run"
output_lacks "forced first run" "skipping stage 1"
output_has "forced first run" "forced"
output_has "forced first run" "over its public address"
pass "--first-run runs stage 1 again although the tailnet address answers; without it the same call is a later run"

# 5. the guided setup, start to finish
e2e_reset_target
rm -f "$inventory_file"
authkey="$(e2e_authkey)"
TS_AUTHKEY="$authkey" harden_pty \
  "Server address" "$E2E_PUBLIC_IP" \
  "Name for this server" "" \
  "User to log in as now" "root" \
  "Log in with" "1" \
  "Admin account to create" "deploy" \
  "Ports to keep open" "80, 443/tcp" \
  "Save and start?" "y" \
  "SSH password for the bootstrap user" "$E2E_ROOT_PASSWORD" \
  "Console password for the admin account" "" \
  -- "${stage1_only[@]}" -e "$harness_vars"
show
succeeded "guided setup"
[ -f "$inventory_file" ] || fail "the guided setup wrote no inventory"
_e2e_py '
import sys, yaml
want = {"all": {"hosts": {"server1": {
    "public_address": sys.argv[1], "bootstrap_user": "root", "admin_username": "deploy",
    "admin_ssh_public_key": sys.argv[2], "public_ports": ["80/tcp", "443/tcp"]}}}}
got = yaml.safe_load(sys.stdin)
assert got == want, "inventory is %r, wanted %r" % (got, want)
' "$E2E_PUBLIC_IP" "$(cat "$admin_key.pub")" <"$inventory_file" || fail "the inventory does not hold exactly the answers"
no_secret "guided setup" out "$authkey" "$E2E_ROOT_PASSWORD"
no_secret "guided setup" "$inventory_file" "$authkey" "$E2E_ROOT_PASSWORD" "PRIVATE KEY"
output_lacks "guided setup, auth key from the environment" "login.tailscale.com"
output_has "guided setup" "public SSH is closed"
E2E_NODE_NAME=server1 assert_tailnet_ssh_works deploy "$admin_key"
pass "guided setup: inventory written with the answers and the admin key, first run completed, admin login over the tailnet works, no secret anywhere"
_e2e_delete_target_nodes server1

# 6. bad answers are asked again; declining at the summary writes nothing
rm -f "$inventory_file"
harden_pty \
  "Server address" "" \
  "Server address" "$E2E_PUBLIC_IP" \
  "Name for this server" "-bad name" \
  "Name for this server" "" \
  "User to log in as now" "" \
  "Log in with" "3" \
  "Log in with" "1" \
  "Admin account to create" "root" \
  "Admin account to create" "Deploy" \
  "Admin account to create" "" \
  "Ports to keep open" "abc" \
  "Ports to keep open" "70000" \
  "Ports to keep open" "53/udp 8080" \
  "Save and start?" "maybe" \
  "Save and start?" "n" \
  --
show
refused "declined at the summary" "nothing was written"
[ "$rc" -eq 64 ] || fail "declining exited $rc, not 64"
output_has "empty address" "an address is required"
output_has "bad name" "letters, digits"
output_has "log in with 3" "please answer 1 or 2"
output_has "admin root" "must not be root"
output_has "admin Deploy" "lowercase letters"
output_has "port abc" "'abc' is not a port"
output_has "port 70000" "'70000' is not a port"
output_has "summary" "53/udp, 8080/tcp"
output_has "summary default name" "called server1"
output_has "summary default admin" "admin         deploy"
[ ! -e "$inventory_file" ] || fail "declining still wrote an inventory"
pass "invalid answers are asked again, defaults apply, 'n' at the summary exits 64 and writes nothing"

# 7. an address that does not answer on 22: told so; n goes back to the address, y goes on
harden_pty \
  "Server address" "172.31.250.77" \
  "Use it anyway?" "n" \
  "Server address" "172.31.250.77" \
  "Use it anyway?" "y" \
  "Name for this server" "" \
  "User to log in as now" "" \
  "Log in with" "1" \
  "Admin account to create" "" \
  "Ports to keep open" "" \
  "Save and start?" "n" \
  --
show
refused "silent address" "does not answer on port 22"
output_has "silent address, summary" "172.31.250.77 (called server1)"
output_has "silent address, no ports" "public ports  none"
[ ! -e "$inventory_file" ] || fail "an inventory was written"
pass "a silent address is reported; 'n' asks for the address again, 'y' goes on"

# 7b. the wrapper's offer to create an SSH key: harden.sh itself, on a pty inside the runner image, with
# a throwaway HOME and a docker stub that only prints the arguments of `docker run`. (The real ~/.ssh
# is never touched; harden.ps1's offer cannot be driven here: there is no pwsh in the image.)
docker_stub='#!/bin/sh
[ "$1" != run ] || echo "STUB docker $*"
exit 0'
wrapper_script='mkdir -p /tmp/stub /tmp/home
printf "%s\n" "$DOCKER_STUB" >/tmp/stub/docker && chmod +x /tmp/stub/docker
export HOME=/tmp/home PATH=/tmp/stub:$PATH
eval "$1"
bash /work/harden.sh --password
echo "wrapper exit $?"
ls /tmp/home/.ssh 2>&1
cat /tmp/home/.ssh/id_ed25519.pub 2>&1 | head -c 4'
wrapper_offer() { # <inventory, relative to the repo> <shell setup for HOME> [<prompt> <answer>]...
  local inv="$1" setup="$2"
  shift 2
  rc=0
  out="$(_e2e_pty -v "$(_e2e_native "$E2E_REPO"):/work:ro" -e "HARDEN_INVENTORY=$inv" -e "DOCKER_STUB=$docker_stub" \
    -- "$@" -- bash -c "$wrapper_script" _ "$setup" 2>&1)" || rc=$?
  show
}
offer_text="No SSH key found in ~/.ssh. Create one now (ssh-keygen, ed25519)? [Y/n]"
no_inventory=tests/e2e/.work/no-such-inventory.yml

wrapper_offer "$no_inventory" : "$offer_text" y "Enter passphrase" "" "Enter same passphrase again" ""
output_has "key offer, yes" "$offer_text"
output_has "key offer, yes" "/tmp/home/.ssh/id_ed25519:/keys/admin:ro"
output_has "key offer, yes" "id_ed25519.pub"
wrapper_offer "$no_inventory" : "$offer_text" n
output_has "key offer, no" "wrapper exit 0"
output_lacks "key offer, no" "/keys/admin"
output_lacks "key offer, no" "Your public key has been saved"
wrapper_offer "$no_inventory" 'mkdir -p ~/.ssh && ssh-keygen -q -N "" -t rsa -f ~/.ssh/id_rsa'
output_lacks "existing rsa key" "No SSH key found"
output_has "existing rsa key" "/tmp/home/.ssh/id_rsa:/keys/admin:ro"
e2e_write_inventory
wrapper_offer "tests/e2e/.work/inventory/hosts.yml" :
output_lacks "existing inventory" "No SSH key found"
output_lacks "existing inventory" "/keys/admin"
wrapper_offer "$no_inventory" 'mkdir -p ~/.ssh && echo keep >~/.ssh/id_ed25519.pub'
output_lacks "a public key without its private half" "No SSH key found"
output_has "a public key without its private half" "keep"
pass "the wrapper offers a key only with no key, no inventory and a terminal; yes creates it and mounts it, no goes on without, nothing existing is overwritten"

# 8. a first run with a host and no --password/--key asks how to log in; 1 = password
e2e_write_inventory
e2e_reset_target
authkey="$(e2e_authkey)"
harden_pty \
  "How do you log in to the server today?" "1" \
  "SSH password for the bootstrap user" "$E2E_ROOT_PASSWORD" \
  "Tailscale auth key" "$authkey" \
  "Console password for the admin account" "" \
  -- target "${stage1_only[@]}"
show
succeeded "first run with the login question, password"
output_has "auth key prompt" "login.tailscale.com/admin/settings/keys"
output_has "console password prompt" "web console"
no_secret "login question" out "$authkey" "$E2E_ROOT_PASSWORD"
assert_tailnet_ssh_works deploy "$admin_key"
pass "first run on a terminal: asks how to log in, 1 leads to the password prompt; the auth key prompt says where to get one"

# 8b. 2 = the SSH key the ssh-agent holds (here the admin key, installed on root like a provider would)
e2e_reset_target
e2e_install_bootstrap_key root "$admin_key.pub"
authkey="$(e2e_authkey)"
harden_pty \
  "How do you log in to the server today?" "2" \
  "Tailscale auth key" "$authkey" \
  "Console password for the admin account" "" \
  -- target "${stage1_only[@]}"
show
succeeded "first run with the login question, key"
output_lacks "key login" "SSH password for the bootstrap user"
assert_tailnet_ssh_works deploy "$admin_key"
pass "answer 2 logs in with the key the ssh-agent holds"

# leave a default server behind
e2e_reset_target
