#!/usr/bin/env bash
# The optional hardening roles of stage 2 (os_baseline, disable_ipv6, fail2ban, crowdsec, auditd,
# docker_lockdown), their checks in verify, their toggles, their undoing by the rollback, and the
# vault file for the CrowdSec notification secrets. Complete runs through the real launcher.
#
# What the privileged container cannot host is switched off here, each with the error it gave when it
# was tried on the target (see tests/e2e/README.md, "What it cannot simulate"):
#   auditd                          auditd exits at start: "Error sending status request (Operation
#                                   not permitted)", "Unable to set initial audit startup state to
#                                   'enable', exiting". The kernel audit subsystem is not namespaced.
#   os_baseline_require_apparmor    /sys/module/apparmor/parameters/enabled is "N" (the Docker Desktop
#                                   kernel has no AppArmor), so there is no profile in enforce mode.
#   os_baseline_require_time_sync   systemd-timesyncd is skipped inside containers
#                                   (ConditionVirtualization=!container), so the clock is never
#                                   reported synchronized by it: "NTPSynchronized=no".
# e2e_write_inventory already writes those three as false; the rest is on below.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

ADMIN_PASSWORD="admin-console-pw-$$"
STATE=/var/lib/harden-linux
VAULT_PASSWORD="vault-pw-$$"
FAKE_TOKEN="123456789:fake-telegram-token-$$"
FAKE_CHAT_ID="-1001234567890"
# Stage 2 of the case without confirmation installs everything on a fresh server; the timer must
# outlast it (the rollback is meant to fire after a finished, unconfirmed run, not during one).
UNCONFIRMED_DELAY=420s
NOT_BANNED=172.31.250.99 # a source address that is not on the tailnet

# Everything the container can host, switched on.
ON=(disable_ipv6_enabled=true fail2ban_enabled=true crowdsec_enabled=true docker_lockdown_enabled=true)

export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD HARDEN_VAULT_PASSWORD

on_target() { e2e_target test "$@"; }
timer_state() { e2e_target systemctl is-active harden-linux-rollback.timer 2>/dev/null || true; }
first_run() { # first run with everything a first run needs; extra args go to the launcher
  TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden target --password "$@"
}
assert_locked() {
  assert_public_ssh_closed
  assert_tailnet_ssh_works deploy "$admin_key"
}
assert_untouched() { # nothing happened on the server: no admin, no Tailscale, public door as the provider left it
  assert_public_ssh_password_works
  e2e_target getent passwd deploy >/dev/null && fail "the admin user exists: the server was touched"
  on_target ! -e /usr/bin/tailscale || fail "Tailscale is installed: the server was touched"
  on_target ! -e "$STATE" || fail "$STATE exists: the server was touched"
}
has_ok() { # <description>: verify printed an OK line with this description, in the last run
  grep -qF "OK    $1" <<<"$out" || { echo "$out"; fail "verify has no OK line: $1"; }
}
no_ok() { # <description>: verify printed no line for this check
  ! grep -qF "OK    $1" <<<"$out" || { echo "$out"; fail "verify checked something that is switched off: $1"; }
}
# Run a shell command on the target until it succeeds, at most $1 seconds.
wait_on_target() {
  local seconds="$1" i
  shift
  for i in $(seq 1 "$seconds"); do
    e2e_target sh -c "$*" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
# The live DOCKER-USER chain holds each rule of the lockdown exactly once, and nothing else.
assert_docker_user_chain() {
  local rules public_if rule
  rules="$(e2e_target iptables -S DOCKER-USER)"
  public_if="$(e2e_target ip -o -4 route show to default)"
  public_if="$(awk '{print $5; exit}' <<<"$public_if")"
  for rule in \
    '-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT' \
    '-A DOCKER-USER -i tailscale0 -j ACCEPT' \
    '-A DOCKER-USER -i lo -j ACCEPT' \
    '-A DOCKER-USER -i docker0 -j RETURN' \
    '-A DOCKER-USER -i br+ -j RETURN' \
    "-A DOCKER-USER -i $public_if -m conntrack --ctstate NEW -j DROP"; do
    [ "$(grep -cxF -- "$rule" <<<"$rules")" = 1 ] || { echo "$rules"; fail "DOCKER-USER lacks '$rule' or has it more than once"; }
  done
  [ "$(grep -c '^-A DOCKER-USER' <<<"$rules")" = 6 ] || { echo "$rules"; fail "DOCKER-USER has other rules than the six of the lockdown"; }
}

e2e_up
admin_key="$(e2e_keypair admin)"
rm -f "$E2E_WORK/secrets.yml"

# 1. fresh server, everything the container can host on, packages upgraded
e2e_write_inventory "${ON[@]}" os_baseline_upgrade_packages=true
e2e_reset_target
started=$SECONDS
first_run
echo "e2e: the full first run took $((SECONDS - started)) s" >&2
succeeded "all roles on"
assert_locked
on_target -e "$STATE/lockdown-confirmed" || fail "no lockdown-confirmed marker"
grep -qE '(^|[^A-Za-z])FAIL( |$)' <<<"$out" && { echo "$out"; fail "a verify check failed"; }
has_ok "Tailscale leaves the firewall to ufw" # also with CrowdSec's rule and the DOCKER-USER chain in the kernel
has_ok "unattended-upgrades is enabled"
has_ok "unattended-upgrades reboots at 04:30 when an update needs it" # the default
has_ok "sysctl net.ipv4.tcp_syncookies is 1"
has_ok "journald limits are in place"
has_ok "IPv6 is disabled"
has_ok "fail2ban is active"
has_ok "fail2ban has the sshd jail"
has_ok "fail2ban never bans the tailnet"
has_ok "CrowdSec is active"
has_ok "the CrowdSec firewall bouncer is active"
has_ok "CrowdSec has the ssh-bf scenario"
has_ok "the firewall bouncer is registered with CrowdSec"
has_ok "the CrowdSec allowlist covers the tailnet"
has_ok "DOCKER-USER accepts the tailnet interface"
has_ok "DOCKER-USER drops new connections from the public interface"
pass "all roles on: run succeeded, locked, confirmed, every enabled role has its OK lines and none failed"

# 2. behaviour, not files
client_ip="$(e2e_client_tailnet_ip)"

# 2a. fail2ban: failed logins over the tailnet never ban the control machine; a ban from elsewhere reaches ufw
for i in 1 2 3 4 5 6 7 8; do
  e2e_tailnet_ssh_password root "wrong-$i" true >/dev/null 2>&1 || true
done
wait_on_target 30 "grep -q 'Ignore $client_ip by ip' /var/log/fail2ban.log" ||
  fail "fail2ban never saw the failed logins from $client_ip: the test would prove nothing"
assert_tailnet_ssh_works deploy "$admin_key"
jail_status="$(e2e_target fail2ban-client status sshd)" # captured first, see the note at e2e_target in lib.sh
grep -qE 'Currently banned:[[:space:]]+0$' <<<"$jail_status" ||
  fail "fail2ban has banned someone after failed logins over the tailnet: $jail_status"
e2e_target fail2ban-client set sshd banip "$NOT_BANNED" >/dev/null
wait_on_target 10 "ufw status | grep -q '$NOT_BANNED'" || fail "a fail2ban ban of $NOT_BANNED did not reach ufw: $(e2e_target ufw status)"
assert_tailnet_ssh_works deploy "$admin_key"
e2e_target fail2ban-client set sshd unbanip "$NOT_BANNED" >/dev/null
pass "fail2ban: failed tailnet logins seen and ignored, no ban; a ban from outside the tailnet lands in ufw"

# 2b. CrowdSec: a decision reaches the bouncer's set; the tailnet cannot be banned (the allowlist refuses it)
e2e_target cscli decisions add --ip "$NOT_BANNED" --duration 10m --reason e2e >/dev/null
wait_on_target 60 "ipset list | grep -q '$NOT_BANNED'" ||
  fail "the firewall bouncer never put $NOT_BANNED in its set: $(e2e_target ipset list)"
add_out="$(e2e_target cscli decisions add --ip "$client_ip" --duration 10m --reason e2e 2>&1)" &&
  fail "CrowdSec accepted a decision for the tailnet address $client_ip"
grep -qF 'allowlisted' <<<"$add_out" || fail "the decision for $client_ip was not refused by the allowlist: $add_out"
assert_tailnet_ssh_works deploy "$admin_key"
wait_on_target 30 "cscli metrics show acquisition | grep -q journalctl" ||
  fail "CrowdSec read nothing from the journal: $(e2e_target cscli metrics show acquisition)"
e2e_target cscli decisions delete --ip "$NOT_BANNED" >/dev/null
pass "crowdsec: a decision lands in the bouncer's set, the tailnet is allowlisted (decision refused), sshd is read from the journal"

# 2c. docker_lockdown: each rule once, also after the firewall is reloaded again
assert_docker_user_chain
e2e_target ufw reload >/dev/null
e2e_target ufw reload >/dev/null
assert_docker_user_chain
pass "docker_lockdown: DOCKER-USER holds the six rules exactly once, also after two more ufw reloads"

# 2d. disable_ipv6
[ "$(e2e_target sysctl -n net.ipv6.conf.all.disable_ipv6)" = 1 ] || fail "IPv6 is not disabled"
[ -z "$(e2e_target ip -6 addr show scope global)" ] || fail "a global IPv6 address exists: $(e2e_target ip -6 addr show scope global)"
[ -z "$(e2e_target ip -6 route show default)" ] || fail "an IPv6 default route exists"
e2e_target grep -qx 'IPV6=no' /etc/default/ufw || fail "ufw still handles IPv6"
assert_tailnet_ssh_works deploy "$admin_key"
pass "disable_ipv6: no global IPv6 address or route, ufw told, tailnet ssh works"

# 3. a second run with the same inventory changes nothing
harden target
succeeded "second run"
grep -qF 'later run' <<<"$out" || { echo "$out"; fail "later run not announced"; }
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second run changed something"; }
assert_docker_user_chain
assert_locked
pass "second run: changed=0, DOCKER-USER unchanged"

# 3b. a reboot, as far as a container can have one: it is restarted, so systemd starts every unit again
# and /run is empty. The tailnet, the firewall and the hardening services must come back by themselves.
# Nothing is open for Tailscale (verify checks the ports and the chains below), so the client's first
# packets reach the server through the relay. This is how a real server is reached after a reboot.
docker restart "$_E2E_TARGET" >/dev/null
e2e_client_can_connect "$(e2e_target_tailnet_ip)" 22 180 || fail "the tailnet path did not come back after the restart"
assert_locked
# The services need a moment after the boot; every check must pass once they are up.
wait_on_target 120 /usr/local/sbin/harden-linux-verify ||
  fail "the checks do not pass after the restart: $(e2e_target /usr/local/sbin/harden-linux-verify 2>&1 || true)"
assert_docker_user_chain
pass "restart: tailnet ssh works, public ssh closed, every check passes, DOCKER-USER rebuilt"

# 4. toggles off again: the roles are skipped and verify says nothing about them; nothing is uninstalled
e2e_write_inventory
harden target
succeeded "toggles off"
grep -qE '(^|[^A-Za-z])FAIL( |$)' <<<"$out" && { echo "$out"; fail "a verify check failed"; }
has_ok "unattended-upgrades is enabled" # os_baseline is always checked
no_ok "IPv6 is disabled"
no_ok "fail2ban is active"
no_ok "CrowdSec is active"
no_ok "the CrowdSec firewall bouncer is active"
no_ok "DOCKER-USER accepts the tailnet interface"
on_target -e /usr/bin/fail2ban-client || fail "switching fail2ban off uninstalled it (it should only be skipped)"
assert_locked
pass "toggles off: run succeeds, verify has no lines for the disabled roles, installed software is left alone"

# 5. never confirmed, everything on: the rollback also lifts what the new roles hold against the admin
e2e_write_inventory "${ON[@]}" "rollback_timer_delay=$UNCONFIRMED_DELAY"
e2e_reset_target
first_run -- --skip-tags stage3
succeeded "unconfirmed lockdown, all roles on"
[ "$(timer_state)" = active ] || fail "the rollback timer is not armed after stage 2"
assert_locked
# While locked, the public address of the control machine is banned by both tools.
public_client_ip=172.31.250.3
e2e_target cscli decisions add --ip "$public_client_ip" --duration 1h --reason e2e >/dev/null
e2e_target fail2ban-client set sshd banip "$public_client_ip" >/dev/null
wait_on_target 60 "ipset list | grep -q '$public_client_ip'" || fail "the bouncer never applied the ban of $public_client_ip"
# (no tailnet check here: the ban also drops the WireGuard packets from that address, so the tailnet
# falls back to the relay for a while)
for i in $(seq 1 "${UNCONFIRMED_DELAY%s}"); do
  ! on_target -e "$STATE/rolled-back" || break
  sleep 1
done
on_target -e "$STATE/rolled-back" || fail "the rollback did not run within $UNCONFIRMED_DELAY"
assert_public_ssh_password_works
pass "unconfirmed lockdown with all roles on: rolled back, root/password works on the public address although it was banned"

# 5b. a later run on a CONFIRMED server, all roles on, not confirmed: the rollback restores the confirmed
# lockdown, which holds the managed DOCKER-USER block (in /etc/ufw/after.rules, inside the restored tar,
# rebuilt by `ufw reload`), a fail2ban ban (in ufw's user.rules) and IPV6=no (/etc/default/ufw); the
# CrowdSec bouncer keeps its own kernel rules outside ufw and must keep running.
LATER_DELAY=150s
# 8081, not 8080: CrowdSec's local API listens on 127.0.0.1:8080 of the target, which would swallow a 0.0.0.0:8080 listener
e2e_write_inventory "${ON[@]}" 'public_ports=["443/tcp"]'
e2e_reset_target
first_run
succeeded "first run, all roles on"
assert_locked
on_target -e "$STATE/lockdown-confirmed" || fail "no lockdown-confirmed marker"
# A ban that exists when the snapshot is taken: it is part of the confirmed lockdown and must survive.
e2e_target fail2ban-client set sshd banip "$NOT_BANNED" >/dev/null
wait_on_target 10 "ufw status | grep -q '$NOT_BANNED'" || fail "a fail2ban ban of $NOT_BANNED did not reach ufw: $(e2e_target ufw status)"
confirmed_ufw="$(e2e_target ufw status)"
confirmed_after_rules="$(e2e_target sha256sum /etc/ufw/after.rules)"
confirmed_user_rules="$(e2e_target sha256sum /etc/ufw/user.rules)"
assert_docker_user_chain
e2e_write_inventory "${ON[@]}" 'public_ports=["443/tcp","8081/tcp"]' ssh_allow_tcp_forwarding=true "rollback_timer_delay=$LATER_DELAY"
e2e_target_listen 443
e2e_target_listen 8081
harden target -- --skip-tags stage3
succeeded "later run without confirmation, all roles on"
not_yet() { on_target ! -e "$STATE/rolled-back" || fail "the rollback fired before $1 (delay too short for this host?)"; }
not_yet "looking at the changed state"
[ "$(timer_state)" = active ] || fail "no rollback timer is armed after a later run on a confirmed server"
on_target -e "$STATE/rollback-snapshot/complete" || fail "no complete rollback snapshot while the timer is armed"
assert_public_port_open 8081
assert_docker_user_chain
# (output captured before grep: with `grep -q` at the end of a pipe, grep leaves at the first match and
# docker exec of the still-writing `sshd -T` then fails the pipeline under pipefail)
sshd_conf="$(e2e_target sshd -T)"
grep -qx 'allowtcpforwarding yes' <<<"$sshd_conf" || fail "the changed drop-in is not in force"
not_yet "the checks of the changed state finished"
echo "  --- ufw before the run (confirmed):"
sed 's/^/      /' <<<"$confirmed_ufw"
echo "  --- ufw during the unconfirmed run:"
e2e_target ufw status | sed 's/^/      /'
for i in $(seq 1 240); do
  ! on_target -e "$STATE/rolled-back" || break
  sleep 1
done
on_target -e "$STATE/rolled-back" || fail "the rollback did not run within 240 s"
echo "  --- ufw after the rollback:"
e2e_target ufw status | sed 's/^/      /'
echo "  --- iptables -S DOCKER-USER after the rollback:"
e2e_target iptables -S DOCKER-USER | sed 's/^/      /'
assert_docker_user_chain
[ "$(e2e_target grep -c '^# BEGIN .* DOCKER-USER$' /etc/ufw/after.rules)" = 1 ] || fail "the managed DOCKER-USER block is not in after.rules exactly once"
[ "$(e2e_target sha256sum /etc/ufw/after.rules)" = "$confirmed_after_rules" ] || fail "after.rules is not the confirmed one"
[ "$(e2e_target sha256sum /etc/ufw/user.rules)" = "$confirmed_user_rules" ] || fail "user.rules is not the confirmed one"
rolled_back_ufw="$(e2e_target ufw status)"
[ "$(head -1 <<<"$rolled_back_ufw")" = "Status: active" ] || fail "ufw is not active after the rollback"
[ "$rolled_back_ufw" = "$confirmed_ufw" ] || fail "ufw status is not the confirmed one: $rolled_back_ufw"
grep -qF "$NOT_BANNED" <<<"$rolled_back_ufw" || fail "the fail2ban ban of $NOT_BANNED did not survive the rollback"
assert_public_port_closed 8081
assert_public_port_open 443
assert_public_ssh_closed
pw_out="$(e2e_tailnet_ssh_password root "$E2E_ROOT_PASSWORD" true 2>&1)" && fail "root/password over the tailnet works after the rollback"
grep -qF 'Permission denied' <<<"$pw_out" || fail "root login was not refused: $pw_out"
sshd_conf="$(e2e_target sshd -T)"
grep -qx 'allowtcpforwarding no' <<<"$sshd_conf" || fail "sshd does not run the confirmed drop-in after the rollback"
e2e_target systemctl is-active --quiet crowdsec-firewall-bouncer || fail "the rollback stopped the CrowdSec firewall bouncer of a confirmed server"
e2e_target systemctl is-active --quiet fail2ban || fail "fail2ban is not active after the rollback"
e2e_target grep -qx 'IPV6=no' /etc/default/ufw || fail "IPV6=no is gone from /etc/default/ufw after the rollback"
[ -z "$(e2e_target ip -6 addr show scope global)" ] || fail "a global IPv6 address exists after the rollback"
on_target -e "$STATE/lockdown-confirmed" || fail "the rollback of a confirmed server removed lockdown-confirmed"
on_target ! -e "$STATE/rollback-snapshot" || fail "the snapshot is still there after the rollback"
[ "$(timer_state)" != active ] || fail "the timer is still active after it fired"
assert_locked
# the run after the rollback: the plain inventory again, a clean run, every role verified, DOCKER-USER once
e2e_write_inventory "${ON[@]}" 'public_ports=["443/tcp"]'
harden target
succeeded "run after the rollback, all roles on"
grep -qE '(^|[^A-Za-z])FAIL( |$)' <<<"$out" && { echo "$out"; fail "a verify check failed after the rollback"; }
has_ok "IPv6 is disabled"
has_ok "fail2ban is active"
has_ok "fail2ban has the sshd jail"
has_ok "CrowdSec is active"
has_ok "the CrowdSec firewall bouncer is active"
has_ok "DOCKER-USER accepts the tailnet interface"
has_ok "DOCKER-USER drops new connections from the public interface"
on_target ! -e "$STATE/rolled-back" || fail "stale rolled-back marker"
assert_docker_user_chain
assert_locked
pass "later run not confirmed, all roles on: rolled back to the confirmed lockdown (DOCKER-USER once, ban kept, bouncer running, 8081 closed)"

# 6. the vault file with the CrowdSec Telegram secrets
e2e_write_inventory "${ON[@]}" crowdsec_telegram_enabled=true
e2e_reset_target
rm -f "$E2E_WORK/secrets.yml"
# 6a. no secrets at all: refused before the server is touched, naming the variables
first_run
refused "telegram on, no secrets" "crowdsec_telegram_bot_token"
grep -qF 'crowdsec_telegram_chat_id' <<<"$out" || { echo "$out"; fail "the refusal does not name crowdsec_telegram_chat_id"; }
assert_untouched
# 6b. an encrypted file without its password: refused by the launcher (64), naming the variable
e2e_write_secrets_vault "$VAULT_PASSWORD" "crowdsec_telegram_bot_token=$FAKE_TOKEN" "crowdsec_telegram_chat_id=$FAKE_CHAT_ID"
first_run
refused "vault without password" "HARDEN_VAULT_PASSWORD"
[ "$rc" -eq 64 ] || fail "vault without password: expected exit 64, got $rc"
assert_untouched
# 6c. the wrong password: refused, nothing changed
HARDEN_VAULT_PASSWORD="not-$VAULT_PASSWORD" first_run
[ "$rc" -ne 0 ] || fail "a wrong vault password was accepted"
grep -qiF 'decrypt' <<<"$out" || { echo "$out"; fail "the wrong vault password was not reported as a decryption failure"; }
assert_untouched
# 6d. the right password: the run succeeds, Telegram is registered, the token stays out of the output
HARDEN_VAULT_PASSWORD="$VAULT_PASSWORD" first_run
succeeded "vault with password"
assert_locked
notifications="$(e2e_target cscli notifications list -o raw)"
grep -q '^telegram,' <<<"$notifications" || fail "the Telegram notification plugin is not registered: $notifications"
[ "$(e2e_target stat -c %a /etc/crowdsec/notifications/telegram.yaml)" = 600 ] || fail "telegram.yaml is not mode 0600"
grep -qF "$FAKE_TOKEN" <<<"$out" && { fail "the Telegram token appears in the launcher output"; }
grep -qF "$VAULT_PASSWORD" <<<"$out" && { fail "the vault password appears in the launcher output"; }
pass "vault: refused without or with a wrong password, accepted with the right one; Telegram registered, token never printed"

# 6e. the daily check, on the same server: a timer and a script. The script runs here with urllib's
# urlopen replaced, so nothing leaves the harness: "send" prints the request it was given, "refuse" fails
# the way a refused post does.
ALERT=/usr/local/sbin/harden-linux-verify-alert
run_alert() { # send|refuse
  e2e_target python3 -c '
import runpy, sys, urllib.request
class Sent:
    def close(self):
        pass
def urlopen(request, timeout=None):
    if sys.argv[2] == "refuse":
        raise OSError("refused by the stub")
    print(request.full_url, request.data.decode())
    return Sent()
urllib.request.urlopen = urlopen
runpy.run_path(sys.argv[1], run_name="__main__")' "$ALERT" "$1"
}
has_ok "the daily check is scheduled (telegram)"
e2e_target systemctl is-enabled --quiet harden-linux-verify-alert.timer || fail "the timer of the daily check is not enabled"
[ "$(e2e_target stat -c %a "$ALERT")" = 700 ] || fail "the alert script is not mode 0700"
sent="$(run_alert send 2>&1)" || fail "the alert script failed with nothing to report: $sent"
[ -z "$sent" ] || fail "the daily check posted although every check passes: $sent"
e2e_target touch /var/run/reboot-required
sent="$(run_alert send 2>&1)" || fail "the alert script failed: $sent"
grep -qF "https://api.telegram.org/bot$FAKE_TOKEN/sendMessage " <<<"$sent" || fail "the post does not go to Telegram's sendMessage: $sent"
grep -qF "\"chat_id\": \"$FAKE_CHAT_ID\"" <<<"$sent" || fail "the post lacks the chat id: $sent"
grep -qF 'target: harden-linux checks\nWARN  a reboot is pending' <<<"$sent" || fail "the post lacks the warning: $sent"
alert_rc=0
alert_out="$(run_alert refuse 2>&1)" || alert_rc=$?
[ "$alert_rc" = 1 ] || fail "a refused post: expected exit 1, got $alert_rc"
grep -qx 'telegram: refused by the stub' <<<"$alert_out" || fail "a refused post is not reported by its channel: $alert_out"
grep -qF "$FAKE_TOKEN" <<<"$alert_out" && fail "the Telegram token appears in the report of a refused post"
e2e_target rm -f /var/run/reboot-required
pass "daily check: scheduled, silent while every check passes, posts a pending reboot to Telegram, reports a refused post without the token"

# 6f. the channel off again: the daily check is removed
e2e_write_inventory "${ON[@]}"
HARDEN_VAULT_PASSWORD="$VAULT_PASSWORD" harden target
succeeded "channel off"
no_ok "the daily check is scheduled"
on_target ! -e "$ALERT" || fail "the alert script is still there with no channel on"
on_target ! -e /etc/systemd/system/harden-linux-verify-alert.timer || fail "the timer of the daily check is still there with no channel on"
[ "$(e2e_target systemctl is-active harden-linux-verify-alert.timer 2>/dev/null || true)" != active ] || fail "the timer of the daily check still runs"
pass "channel off: the daily check is removed"

# 7. the package upgrade can upgrade Tailscale itself: tailscaled restarts and the tailnet connection the
# upgrade runs on drops. The upgrade must survive that. Two parts: the real thing (an older tailscale is
# installed and the run upgrades it), and the cut made certain (the tailnet is cut for longer than the
# SSH keep-alive lets a connection live, while the upgrade runs).
rm -f "$E2E_WORK/secrets.yml" # case 6's vault file
e2e_write_inventory
e2e_reset_target
first_run
succeeded "first run before the downgrade"
newest="$(e2e_target apt-cache policy tailscale | awk '/Candidate:/ {print $2}')"
older="$(e2e_target apt-cache madison tailscale | awk -v newest="$newest" '$3 != newest && !seen {print $3; seen = 1}')"
[ -n "$older" ] || fail "apt knows no older tailscale than $newest to downgrade to"
e2e_target apt-get install -y -qq --allow-downgrades "tailscale=$older" >/dev/null
[ "$(e2e_target dpkg-query -W -f '${Version}' tailscale)" = "$older" ] || fail "the downgrade to tailscale $older did not happen"
e2e_client_can_connect "$(e2e_target_tailnet_ip)" 22 60 || fail "the tailnet path did not come back after the downgrade"
assert_tailnet_ssh_works deploy "$admin_key"
# Left alone, the server would do this upgrade by itself: Tailscale's repository is one of the origins
# unattended-upgrades installs from (os_baseline_auto_update_origins). A dry run: nothing is installed.
unattended="$(e2e_target unattended-upgrade --dry-run -d 2>&1 || true)"
grep -qE '^Packages that will be upgraded:.* tailscale( |$)' <<<"$unattended" ||
  fail "unattended-upgrades would not upgrade tailscale: $(grep -E 'Allowed origins are|Packages that will be upgraded|Checking: tailscale' <<<"$unattended" || true)"
[ "$(e2e_target dpkg-query -W -f '${Version}' tailscale)" = "$older" ] || fail "the dry run of unattended-upgrades changed tailscale"
pass "unattended-upgrades would upgrade tailscale $older by itself (dry run)"
e2e_write_inventory os_baseline_upgrade_packages=true
upgrade_log="$E2E_WORK/upgrade.log"
rm -f "$upgrade_log"
(
  rc=0
  e2e_harden target >"$upgrade_log" 2>&1 || rc=$?
  echo "RC=$rc" >>"$upgrade_log"
) &
bg_pid=$!
# Cut only once the package upgrade itself is running on the target (a task banner is printed before the
# task connects, so it proves nothing). `[d]ist-upgrade`: the pattern does not match its own command line.
upgrade_running() { e2e_target pgrep -f 'apt-get.*[d]ist-upgrade' >/dev/null 2>&1; }
upgrade_seen=0
for _ in $(seq 1 600); do
  if upgrade_running; then upgrade_seen=1; break; fi
  grep -q '^RC=' "$upgrade_log" 2>/dev/null && break
  sleep 0.5
done
if grep -q '^RC=' "$upgrade_log" 2>/dev/null; then
  cat "$upgrade_log"
  fail "the upgrade finished before the tailnet could be cut"
fi
[ "$upgrade_seen" = 1 ] || fail "the package upgrade never started on the target"
cut_started=$SECONDS
e2e_block_control_machine
# 60 s: longer than ServerAliveInterval x ServerAliveCountMax (45 s) of ansible.cfg. Note how long the
# upgrade keeps running inside the cut.
upgrade_ran_in_cut=0
while [ $((SECONDS - cut_started)) -lt 60 ]; do
  if upgrade_running; then upgrade_ran_in_cut=$((SECONDS - cut_started)); fi
  sleep 1
done
echo "e2e: the tailnet was cut for 60 s; the upgrade was still running $upgrade_ran_in_cut s into the cut" >&2
e2e_unblock_control_machine
wait "$bg_pid" || true
rc="$(sed -n 's/^RC=//p' "$upgrade_log")" out="$(cat "$upgrade_log")"
succeeded "upgrade with the tailnet cut"
[ "$(e2e_target dpkg-query -W -f '${Version}' tailscale)" = "$newest" ] || { echo "$out"; fail "tailscale is not at the newest version $newest after the run"; }
assert_locked
pass "upgrade of tailscale itself ($older -> $newest) with the tailnet cut for 60 s: the run finishes, upgraded and locked"

# leave a default server behind
rm -f "$E2E_WORK/secrets.yml"
e2e_write_inventory
e2e_reset_target
