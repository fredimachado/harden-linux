#!/usr/bin/env bash
# The supported distributions, one base image each, through the real launcher. A distribution or
# version is in preflight_supported_distributions (roles/preflight/defaults/main.yml) if and only if
# its part of this scenario passes. Per base image:
#   1. a first run with every role the container can host switched on (what scenario 40's "all roles
#      on" case switches on; auditd stays off, see 40): exit 0, public 22 closed, the admin reachable
#      over the tailnet by key only, root and passwords refused, confirmed, one OK line per enabled
#      role in the verify output and no FAIL
#   2. a second run changes nothing
#   3. a lockdown that is never confirmed is rolled back: root with the password works on the public
#      address again (a plain inventory and a short delay, as in 30: the rollback itself does not
#      depend on what the optional roles installed)
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

# Add a base image here together with its version in roles/preflight/defaults/main.yml.
# E2E_BASES (space-separated) runs a subset, e.g. while one distribution is being fixed.
read -ra BASES <<<"${E2E_BASES:-ubuntu:22.04 ubuntu:24.04 ubuntu:26.04 debian:12 debian:13}"

ADMIN_PASSWORD="admin-console-pw-$$"
STATE=/var/lib/harden-linux
DROPIN=/etc/ssh/sshd_config.d/00-harden-linux-hardening.conf
ROLLBACK_DELAY=150s # stage 2 after arming takes 25 s idle, much longer on a loaded host; the checks need the rest

# Everything the container can host, switched on.
ON=(disable_ipv6_enabled=true fail2ban_enabled=true crowdsec_enabled=true docker_lockdown_enabled=true)

export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD HARDEN_VAULT_PASSWORD

on_target() { e2e_target test "$@"; }
timer_state() { e2e_target systemctl is-active harden-linux-rollback.timer 2>/dev/null || true; }
ufw_state() { e2e_target sh -c 'ufw status 2>/dev/null | head -1' || true; }
first_run() { # first run with everything a first run needs; extra args go to the launcher
  TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden target --password "$@"
}
assert_locked() {
  assert_public_ssh_closed
  assert_tailnet_ssh_works deploy "$admin_key"
  on_target -e "$DROPIN" || fail "the ssh hardening drop-in is missing"
  [ "$(ufw_state)" = "Status: active" ] || fail "ufw is not active: $(ufw_state)"
}
has_ok() { # <description>: verify printed an OK line with this description, in the last run
  grep -qF "OK    $1" <<<"$out" || { echo "$out"; fail "verify has no OK line: $1"; }
}
wait_for_rollback() { # <seconds>
  local i
  for i in $(seq 1 "$1"); do
    ! on_target -e "$STATE/rolled-back" || return 0
    sleep 1
  done
  fail "the rollback did not run within $1 seconds"
}

check_distribution() { # <base image>
  local base="$1" pw_out allowed

  # 1. first run, every role on
  e2e_write_inventory "${ON[@]}"
  e2e_reset_target "$base"
  first_run
  succeeded "$base: first run"
  grep -qE '(^|[^A-Za-z])FAIL( |$)' <<<"$out" && { echo "$out"; fail "$base: a verify check failed"; }
  assert_locked
  e2e_tailnet_ssh deploy "$admin_key" sudo -n true || fail "$base: deploy has no sudo"
  pw_out="$(e2e_tailnet_ssh_password root "$E2E_ROOT_PASSWORD" true 2>&1)" && fail "$base: root/password over the tailnet works"
  grep -qF 'Permission denied' <<<"$pw_out" || fail "$base: root login was not refused: $pw_out"
  pw_out="$(e2e_tailnet_ssh_password deploy "$ADMIN_PASSWORD" true 2>&1)" && fail "$base: password login as deploy works"
  grep -qF 'Permission denied' <<<"$pw_out" || fail "$base: password login as deploy was not refused: $pw_out"
  on_target -e "$STATE/lockdown-confirmed" || fail "$base: no lockdown-confirmed marker"
  [ "$(timer_state)" != active ] || fail "$base: the rollback timer is still active"
  has_ok "Tailscale leaves the firewall to ufw"
  has_ok "unattended-upgrades is enabled"
  has_ok "sysctl net.ipv4.tcp_syncookies is 1"
  has_ok "journald limits are in place"
  has_ok "IPv6 is disabled"
  has_ok "fail2ban is active"
  has_ok "fail2ban has the sshd jail"
  has_ok "fail2ban never bans the tailnet"
  has_ok "fail2ban bans through ufw"
  has_ok "CrowdSec is active"
  has_ok "the CrowdSec firewall bouncer is active"
  has_ok "CrowdSec has the ssh-bf scenario"
  has_ok "the firewall bouncer is registered with CrowdSec"
  has_ok "the CrowdSec allowlist covers the tailnet"
  has_ok "DOCKER-USER accepts the tailnet interface"
  has_ok "DOCKER-USER drops new connections from the public interface"
  # The policy is written per distribution: what unattended-upgrades reads from it must be the security
  # archive, whichever syntax the distribution wants, and the two vendor repositories of the default.
  allowed="$(e2e_target unattended-upgrade --dry-run -d 2>&1 | grep -F 'Allowed origins are' || true)"
  grep -qF -- '-security' <<<"$allowed" || fail "$base: unattended-upgrades does not allow the security archive: '$allowed'"
  grep -qF 'origin=Tailscale, origin=packagecloud.io/crowdsec/crowdsec' <<<"$allowed" ||
    fail "$base: unattended-upgrades does not allow Tailscale's and CrowdSec's repositories: '$allowed'"
  # Those two names are the origins apt reads from the repositories the playbook added on this distribution.
  sources="$(e2e_target apt-cache policy)"
  grep -qE 'release (.*,)?o=Tailscale,' <<<"$sources" &&
    grep -qE 'release (.*,)?o=packagecloud\.io/crowdsec/crowdsec,' <<<"$sources" ||
    fail "$base: apt does not call the two repositories what the default origins say: $(grep -F 'release ' <<<"$sources" | sort -u)"
  # And the kernel agrees with verify: no chain of Tailscale's, in either address family.
  ts_rules="$(e2e_target sh -c "{ iptables -S; ip6tables -S; } | grep -E -- '(^-N|-j) ts-' || true")"
  [ -z "$ts_rules" ] || fail "$base: Tailscale's own rules are in the firewall: $ts_rules"

  # 2. second run
  harden target
  succeeded "$base: second run"
  grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "$base: second run changed something"; }
  assert_locked

  # 3. never confirmed: rolled back
  e2e_write_inventory "rollback_timer_delay=$ROLLBACK_DELAY"
  e2e_reset_target "$base"
  first_run -- --skip-tags stage3
  succeeded "$base: lockdown without confirmation"
  # the rollback must not have fired yet, or the locked state below could no longer be checked
  if [ "$(timer_state)" != active ] || on_target -e "$STATE/rolled-back"; then
    fail "$base: the rollback fired before the locked state could be checked; stage 2 took longer than $ROLLBACK_DELAY"
  fi
  assert_locked
  wait_for_rollback 240
  assert_public_ssh_password_works
  [ "$(ufw_state)" != "Status: active" ] || fail "$base: ufw is still active after the rollback"
  pass "$base: first run (all roles on) locked and confirmed, second run changed=0, unconfirmed lockdown rolled back"
}

e2e_up
admin_key="$(e2e_keypair admin)"
rm -f "$E2E_WORK/secrets.yml"

for base in "${BASES[@]}"; do
  check_distribution "$base"
done

# leave a default server behind
e2e_write_inventory
e2e_reset_target
