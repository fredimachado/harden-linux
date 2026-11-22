#!/usr/bin/env bash
# The settings that do nothing unless they are set in the inventory. Complete runs through the real
# launcher, with the optional hardening roles off (see e2e_write_inventory).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

ADMIN_PASSWORD="admin-console-pw-$$"

export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD

first_run() { # first run with everything a first run needs; extra args go to the launcher
  TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden target --password "$@"
}
has_ok() { # <description>: verify printed an OK line with this description, in the last run
  grep -qF "OK    $1" <<<"$out" || { echo "$out"; fail "verify has no OK line: $1"; }
}
no_fail() { ! grep -qE '(^|[^A-Za-z])FAIL( |$)' <<<"$out" || { echo "$out"; fail "a verify check failed"; }; }

e2e_up
admin_key="$(e2e_keypair admin)"
e2e_reset_target

# 1. values that cannot be right are refused on the control machine, before the server is contacted
e2e_write_inventory "os_baseline_timezone=Lisbon time"
first_run
refused "a timezone that is not a name" "os_baseline_timezone"
assert_public_ssh_password_works
e2e_target getent passwd deploy >/dev/null && fail "the admin user exists: the server was touched"
pass "refused before the server is contacted: a timezone that is not a name"

# 2. everything set
SET=(os_baseline_timezone=Europe/Lisbon)
e2e_write_inventory "${SET[@]}"
first_run
succeeded "settings set"
no_fail
has_ok "the timezone is Europe/Lisbon"
[ "$(e2e_target readlink /etc/localtime)" = /usr/share/zoneinfo/Europe/Lisbon ] ||
  fail "/etc/localtime is $(e2e_target readlink /etc/localtime)"
assert_public_ssh_closed
assert_tailnet_ssh_works deploy "$admin_key"
pass "settings set: the timezone is Europe/Lisbon"

# 3. a second run changes nothing
harden target
succeeded "second run"
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second run changed something"; }
pass "second run: changed=0"

# leave a default server behind
e2e_write_inventory
e2e_reset_target
