#!/usr/bin/env bash
# The settings of the inventory that scenario 30 leaves at their defaults. Complete runs through the
# real launcher, with the optional hardening roles off (see e2e_write_inventory).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

ADMIN_PASSWORD="admin-console-pw-$$"
CLIENT_PUBLIC_IP=172.31.250.3 # the control machine on the public network (tests/e2e/docker-compose.yml)
ELSEWHERE=172.31.250.99       # an address nothing has

export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD

first_run() { # first run with everything a first run needs; extra args go to the launcher
  TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden target --password "$@"
}
has_ok() { # <description>: verify printed an OK line with this description, in the last run
  grep -qF "OK    $1" <<<"$out" || { echo "$out"; fail "verify has no OK line: $1"; }
}
no_fail() { ! grep -qE '(^|[^A-Za-z])FAIL( |$)' <<<"$out" || { echo "$out"; fail "a verify check failed"; }; }
# <variable> <setting ...>: a first run with these settings is refused, the message names the variable,
# and the server was not contacted.
refused_untouched() {
  local variable="$1"
  shift
  e2e_write_inventory "$@"
  first_run
  refused "$*" "$variable"
  assert_public_ssh_password_works
  e2e_target getent passwd deploy >/dev/null && fail "$*: the admin user exists, the server was touched"
  return 0
}
# The five rules a Swarm peer gets, read from the kernel: <peer> <interface>.
assert_swarm_rules() {
  local kernel match
  kernel="$(e2e_target iptables -S ufw-user-input)"
  for match in '-p tcp -m tcp --dport 2377' '-p tcp -m tcp --dport 7946' '-p udp -m udp --dport 7946' '-p udp -m udp --dport 4789' '-p esp'; do
    grep -qxF -- "-A ufw-user-input -s $1/32 -i $2 $match -j ACCEPT" <<<"$kernel" ||
      { echo "$kernel"; fail "the kernel has no rule for '$match' from $1 on $2"; }
  done
}

e2e_up
admin_key="$(e2e_keypair admin)"
e2e_reset_target

# 1. values that cannot be right are refused on the control machine, before the server is contacted
rm -f "$E2E_WORK/secrets.yml"
for bad in "os_baseline_timezone=Lisbon time" "os_baseline_auto_reboot_time=25:00" 'os_baseline_auto_update_origins=["Tailscale"]' \
  'os_baseline_auto_update_origins=["origin=X\"; Evil \"1"]' crowdsec_telegram_enabled=true \
  'public_ports=["443/tcp from 10.0.0.5/24"]' 'public_ports=["443/tcp from 10.0.0.256"]' 'public_ports=["443/tcp from 2001:db8::/32"]' \
  'tailnet_ports=["9100"]' 'tailnet_ports=["9100/tcp from 10.0.0.5/24"]'; do
  refused_untouched "${bad%%=*}" "$bad"
done
# Swarm peers without their interface, on the tailnet's interface, on a name that is no interface name,
# and peers that are not a list of single IPv4 addresses.
refused_untouched swarm_interface "swarm_peers=[\"$ELSEWHERE\"]"
refused_untouched swarm_interface swarm_interface=tailscale0 "swarm_peers=[\"$ELSEWHERE\"]"
refused_untouched swarm_interface "swarm_interface=eth0 eth1" "swarm_peers=[\"$ELSEWHERE\"]"
for bad in "swarm_peers=$ELSEWHERE" 'swarm_peers=["172.31.250.0/24"]' 'swarm_peers=["172.31.250.256"]'; do
  refused_untouched swarm_peers swarm_interface=eth0 "$bad"
done
printf 'crowdsec_telegram_bot_token:\ncrowdsec_telegram_chat_id: "-1001234567890"\n' >"$E2E_WORK/secrets.yml"
e2e_write_inventory crowdsec_telegram_enabled=true
first_run
refused "a Telegram token left blank" "crowdsec_telegram_bot_token"
assert_public_ssh_password_works
e2e_target getent passwd deploy >/dev/null && fail "a Telegram token left blank: the admin user exists, the server was touched"
rm -f "$E2E_WORK/secrets.yml"
pass "refused before the server is contacted: a timezone that is not a name, a reboot time that is not a time, update origins that are not patterns, an alert channel without its secrets, a Telegram token left blank, sources and tailnet_ports entries that are not valid, Swarm peers without a usable interface, Swarm peers that are not single addresses"

# 2. everything set
# Three public ports (one to the control machine's public address, one to another address, one to
# everyone) and two tailnet ports (one to the whole tailnet, one to another tailnet address).
# 03:15 and the Docker origin are not the defaults (04:30; Tailscale and CrowdSec).
# The control machine is also the one Swarm peer, on eth0, the interface its packets arrive on.
SET=(os_baseline_timezone=Europe/Lisbon os_baseline_auto_reboot_time=03:15 'os_baseline_auto_update_origins=["origin=Tailscale", "origin=Docker"]')
e2e_write_inventory "${SET[@]}" "public_ports=[\"443/tcp from $CLIENT_PUBLIC_IP\", \"8081/tcp from $ELSEWHERE/32\", \"8082/tcp\"]" \
  'tailnet_ports=["9100/tcp", "9101/tcp from 100.64.0.99"]' swarm_interface=eth0 "swarm_peers=[\"$CLIENT_PUBLIC_IP\"]"
for port in 443 8081 8082 9100 9101 2377; do e2e_target_listen "$port"; done
first_run
succeeded "settings set"
no_fail
has_ok "the timezone is Europe/Lisbon"
[ "$(e2e_target readlink /etc/localtime)" = /usr/share/zoneinfo/Europe/Lisbon ] ||
  fail "/etc/localtime is $(e2e_target readlink /etc/localtime)"
has_ok "unattended-upgrades reboots at 03:15 when an update needs it"
# What unattended-upgrades itself reads from the policy: the security archive and the two origins set above.
allowed="$(e2e_target sh -c "unattended-upgrade --dry-run -d 2>&1 | grep -F 'Allowed origins are'" || true)"
grep -qF -- '-security' <<<"$allowed" && grep -qF 'origin=Tailscale, origin=Docker' <<<"$allowed" ||
  fail "unattended-upgrades does not read the security archive and the origins that were set: '$allowed'"
! grep -qF 'crowdsec' <<<"$allowed" || fail "unattended-upgrades reads an origin that was taken off the list: '$allowed'"
! grep -qF 'WARN' <<<"$out" || { echo "$out"; fail "a warning on a server with no reboot pending"; }
assert_public_ssh_closed
assert_tailnet_ssh_works deploy "$admin_key"
has_ok "the publicly allowed ports are exactly [443/tcp from $CLIENT_PUBLIC_IP 8081/tcp from $ELSEWHERE 8082/tcp]"
has_ok "the ports allowed on tailscale0 are exactly [22/tcp 9100/tcp 9101/tcp from 100.64.0.99]"
assert_public_port_open 443
assert_public_port_closed 8081
assert_public_port_open 8082
assert_tailnet_port_open 9100
assert_tailnet_port_closed 9101
assert_public_port_closed 9100
has_ok "the firewall admits Swarm traffic on eth0 from exactly [$CLIENT_PUBLIC_IP]"
assert_swarm_rules "$CLIENT_PUBLIC_IP" eth0
assert_public_port_open 2377
pass "settings set: the timezone is Europe/Lisbon, unattended-upgrades reboots at 03:15 and installs from the origins set, no warning; 443 open to its source, 8081 closed to another, 8082 open; tailnet 9100 open (public closed), 9101 closed to another address; the Swarm peer has its five rules on eth0 and reaches 2377"

# 3. a second run changes nothing; a pending reboot is reported and fails nothing
e2e_target sh -c 'touch /var/run/reboot-required && printf "linux-image-e2e
linux-image-e2e
libc6
" >/var/run/reboot-required.pkgs'
harden target
succeeded "second run"
no_fail
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second run changed something"; }
grep -qF 'WARN  a reboot is pending (libc6 linux-image-e2e); unattended-upgrades reboots at 03:15' <<<"$out" ||
  { echo "$out"; fail "the pending reboot is not reported"; }
pass "second run: changed=0, the pending reboot is reported as a warning"

# 4. the sources change: the rules of the old ones go. The same run switches the automatic reboot and
# the extra update origins off (empty values), with the reboot of case 3 still pending. The Swarm peer
# becomes another address.
e2e_write_inventory os_baseline_timezone=Europe/Lisbon os_baseline_auto_reboot_time= 'os_baseline_auto_update_origins=[]' "public_ports=[\"443/tcp from $ELSEWHERE\"]" \
  swarm_interface=eth0 "swarm_peers=[\"$ELSEWHERE\"]"
harden target
succeeded "sources changed"
no_fail
! grep -qF 'unattended-upgrades reboots at' <<<"$out" || { echo "$out"; fail "verify still checks a reboot time with none set"; }
grep -qF 'WARN  a reboot is pending (libc6 linux-image-e2e); nothing reboots the server by itself' <<<"$out" ||
  { echo "$out"; fail "the pending reboot is not reported as one nothing will do"; }
e2e_target rm -f /var/run/reboot-required /var/run/reboot-required.pkgs
uu_conf="$(e2e_target apt-config dump)"
grep -qx 'Unattended-Upgrade::Automatic-Reboot "false";' <<<"$uu_conf" || fail "the automatic reboot is not switched off"
! grep -q '^Unattended-Upgrade::Origins-Pattern:: ' <<<"$uu_conf" || fail "an update origin is left with an empty list: $(grep Origins-Pattern <<<"$uu_conf")"
rules="$(e2e_target ufw status)"
! grep -qF "$CLIENT_PUBLIC_IP" <<<"$rules" || { echo "$rules"; fail "the rule of the removed source is still there"; }
! grep -qE '808[12]' <<<"$rules" || { echo "$rules"; fail "the rule of a removed port is still there"; }
! grep -qE '910[01]' <<<"$rules" || { echo "$rules"; fail "the rule of a removed tailnet port is still there"; }
has_ok "the ports allowed on tailscale0 are exactly [22/tcp]"
assert_public_port_closed 443
assert_public_port_closed 8082
assert_tailnet_port_closed 9100
assert_tailnet_port_closed 9101
has_ok "the firewall admits Swarm traffic on eth0 from exactly [$ELSEWHERE]"
assert_swarm_rules "$ELSEWHERE" eth0
assert_public_port_closed 2377
assert_public_ssh_closed
assert_tailnet_ssh_works deploy "$admin_key"
pass "sources changed: 443 is closed to the old source, the removed public and tailnet ports are closed, 2377 is closed to the old Swarm peer and the new one has its rules; no automatic reboot and no extra update origin with empty values"

# 4a. an interface the server does not have: refused before the rollback timer is armed, the firewall as it was
rules_before="$(e2e_target ufw status)"
e2e_write_inventory os_baseline_timezone=Europe/Lisbon os_baseline_auto_reboot_time= 'os_baseline_auto_update_origins=[]' "public_ports=[\"443/tcp from $ELSEWHERE\"]" \
  swarm_interface=nosuch0 "swarm_peers=[\"$ELSEWHERE\"]"
harden target
refused "a Swarm interface the server does not have" "nosuch0 is not a network interface of this server"
[ "$(e2e_target systemctl is-active harden-linux-rollback.timer 2>/dev/null || true)" != active ] ||
  fail "a Swarm interface the server does not have armed the rollback timer"
[ "$(e2e_target ufw status)" = "$rules_before" ] || fail "the refused run changed the firewall"
pass "a Swarm interface the server does not have: refused before the rollback timer is armed, the firewall unchanged"

# 4b. the daily check without CrowdSec, on the confirmed server of cases 2 to 4
VAULT_PASSWORD="vault-pw-$$"
FAKE_TOKEN="123456789:fake-telegram-token-$$"
FAKE_CHAT_ID="-1001234567890"
e2e_write_secrets_vault "$VAULT_PASSWORD" "crowdsec_telegram_bot_token=$FAKE_TOKEN" "crowdsec_telegram_chat_id=$FAKE_CHAT_ID"
e2e_write_inventory os_baseline_timezone=Europe/Lisbon os_baseline_auto_reboot_time= 'os_baseline_auto_update_origins=[]' "public_ports=[\"443/tcp from $ELSEWHERE\"]" crowdsec_telegram_enabled=true
HARDEN_VAULT_PASSWORD="$VAULT_PASSWORD" harden target
succeeded "daily check without CrowdSec"
has_ok "the daily check is scheduled (telegram)"
# The Swarm settings are gone from the inventory, the interface with them: the rules go all the same.
rules="$(e2e_target ufw status)"
! grep -qF 'harden-linux-swarm' <<<"$rules" || { echo "$rules"; fail "a Swarm rule is left after swarm_peers was removed"; }
! grep -qF 'admits Swarm traffic' <<<"$out" || { echo "$out"; fail "verify still checks Swarm rules with no peer set"; }
e2e_target systemctl is-enabled --quiet harden-linux-verify-alert.timer || fail "the timer of the daily check is not enabled"
e2e_target test ! -e /etc/crowdsec || fail "CrowdSec is installed although crowdsec_enabled is false"
e2e_target touch /var/run/reboot-required
sent="$(e2e_run_alert send 2>&1)" || fail "the alert script failed: $sent"
grep -qF "https://api.telegram.org/bot$FAKE_TOKEN/sendMessage " <<<"$sent" || fail "the post does not go to Telegram's sendMessage: $sent"
grep -qF "\"chat_id\": \"$FAKE_CHAT_ID\"" <<<"$sent" || fail "the post lacks the chat id: $sent"
grep -qF 'target: harden-linux checks\nWARN  a reboot is pending' <<<"$sent" || fail "the post lacks the warning: $sent"
# Nothing names the packages here (no reboot-required.pkgs beside the marker): no empty brackets.
grep -qF 'WARN  a reboot is pending; nothing reboots the server by itself' <<<"$sent" || fail "the warning of a reboot no package asked for is not the plain one: $sent"
grep -qF "$FAKE_TOKEN" <<<"$out" && { fail "the Telegram token appears in the launcher output"; }
e2e_target rm -f /var/run/reboot-required
rm -f "$E2E_WORK/secrets.yml"
pass "daily check without CrowdSec: scheduled (telegram), CrowdSec absent, posts a pending reboot, token never printed; no Swarm rule is left once swarm_peers is removed"

# 5. admin_passwordless_sudo: false. sudo asks deploy for its password, the console password: a first
# run uses the one it was given, a later run needs HARDEN_SUDO_PASSWORD (no terminal here).
timer_state() { e2e_target systemctl is-active harden-linux-rollback.timer 2>/dev/null || true; }
e2e_write_inventory admin_passwordless_sudo=false
e2e_reset_target
first_run
succeeded "first run, sudo with a password"
no_fail
has_ok "sudo asks deploy for a password"
assert_public_ssh_closed
assert_tailnet_ssh_works deploy "$admin_key"
e2e_tailnet_ssh deploy "$admin_key" sudo -n true 2>/dev/null && fail "sudo -n works: sudo does not ask for a password"
harden target
refused "a later run without the sudo password" "HARDEN_SUDO_PASSWORD"
HARDEN_SUDO_PASSWORD="$ADMIN_PASSWORD" harden target
succeeded "later run with the sudo password"
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "the later run with the sudo password changed something"; }
HARDEN_SUDO_PASSWORD="wrong-$ADMIN_PASSWORD" harden target
[ "$rc" -ne 0 ] || { echo "$out"; fail "a wrong sudo password: expected a non-zero exit"; }
[ "$(timer_state)" != active ] || fail "a wrong sudo password armed the rollback timer"
pass "admin_passwordless_sudo false: the first run uses the console password for sudo, sudo -n is refused, a later run needs HARDEN_SUDO_PASSWORD (changed=0 with it), a wrong one stops before the timer is armed"

# 6. switching on a confirmed server: back to passwordless (the password is needed once more), then off again
e2e_write_inventory
HARDEN_SUDO_PASSWORD="$ADMIN_PASSWORD" harden target
succeeded "switch to passwordless sudo"
has_ok "sudo does not ask deploy for a password"
e2e_tailnet_ssh deploy "$admin_key" sudo -n true || fail "sudo -n does not work after the switch to passwordless"
harden target
succeeded "later run with passwordless sudo, no password given"
e2e_write_inventory admin_passwordless_sudo=false
HARDEN_SUDO_PASSWORD="$ADMIN_PASSWORD" harden target
succeeded "switch to sudo with a password"
has_ok "sudo asks deploy for a password"
e2e_tailnet_ssh deploy "$admin_key" sudo -n true 2>/dev/null && fail "sudo -n still works after the switch"
pass "admin_passwordless_sudo switched on a confirmed server: to passwordless and back, each run confirmed"

# leave a default server behind
e2e_write_inventory
e2e_reset_target
