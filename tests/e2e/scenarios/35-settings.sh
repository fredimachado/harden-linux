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
for bad in "os_baseline_timezone=Lisbon time" "os_baseline_auto_reboot_time=25:00"; do
  e2e_write_inventory "$bad"
  first_run
  refused "$bad" "${bad%%=*}"
  assert_public_ssh_password_works
  e2e_target getent passwd deploy >/dev/null && fail "$bad: the admin user exists, the server was touched"
done
pass "refused before the server is contacted: a timezone that is not a name, a reboot time that is not a time"

# 2. everything set
SET=(os_baseline_timezone=Europe/Lisbon os_baseline_auto_reboot_time=04:30)
e2e_write_inventory "${SET[@]}"
first_run
succeeded "settings set"
no_fail
has_ok "the timezone is Europe/Lisbon"
[ "$(e2e_target readlink /etc/localtime)" = /usr/share/zoneinfo/Europe/Lisbon ] ||
  fail "/etc/localtime is $(e2e_target readlink /etc/localtime)"
has_ok "unattended-upgrades reboots at 04:30 when an update needs it"
! grep -qF 'WARN' <<<"$out" || { echo "$out"; fail "a warning on a server with no reboot pending"; }
assert_public_ssh_closed
assert_tailnet_ssh_works deploy "$admin_key"
pass "settings set: the timezone is Europe/Lisbon, unattended-upgrades reboots at 04:30, no warning"

# 3. a second run changes nothing; a pending reboot is reported and fails nothing
e2e_target sh -c 'touch /var/run/reboot-required && printf "linux-image-e2e
linux-image-e2e
libc6
" >/var/run/reboot-required.pkgs'
harden target
succeeded "second run"
no_fail
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second run changed something"; }
grep -qF 'WARN  a reboot is pending (libc6 linux-image-e2e); unattended-upgrades reboots at 04:30' <<<"$out" ||
  { echo "$out"; fail "the pending reboot is not reported"; }
e2e_target rm -f /var/run/reboot-required /var/run/reboot-required.pkgs
pass "second run: changed=0, the pending reboot is reported as a warning"

# leave a default server behind
e2e_write_inventory
e2e_reset_target
