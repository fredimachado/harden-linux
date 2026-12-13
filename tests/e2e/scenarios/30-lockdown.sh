#!/usr/bin/env bash
# Stages 2 and 3, through the real launcher: the lockdown (rollback timer, ssh hardening, ufw), its
# verification and confirmation, and everything that must keep a failed or interrupted run from
# locking anyone out. Complete runs here, unlike 10 and 20, are not told to stop after stage 1.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

ADMIN_PASSWORD="admin-console-pw-$$"
UNIT=harden-linux-rollback
STATE=/var/lib/harden-linux
DROPIN=/etc/ssh/sshd_config.d/00-harden-linux-hardening.conf
CLOUD_INIT=/etc/ssh/sshd_config.d/50-cloud-init.conf
SNAP=$STATE/rollback-snapshot
BG_NAME=harden-e2e-bg
# The Swarm peer of the confirmed lockdown that the rollback cases of 3c and 3d go back to. No server
# has either address: these cases look at the rules and at the list of them, not at traffic.
SWARM_CONFIRMED=(swarm_interface=eth0 'swarm_peers=["172.31.250.98"]')

# Secrets of a first run come from the environment, as for a user.
export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD

timer_state() { e2e_target systemctl is-active "$UNIT.timer" 2>/dev/null || true; }
on_target() { e2e_target test "$@"; } # on_target -e FILE, on_target ! -e FILE
ufw_state() { e2e_target sh -c 'ufw status 2>/dev/null | head -1' || true; }
# Wait (at most $1 seconds) for the rollback to have run to its end.
wait_for_rollback() {
  local i
  for i in $(seq 1 "$1"); do
    ! on_target -e "$STATE/rolled-back" || return 0
    sleep 1
  done
  fail "the rollback did not run within $1 seconds"
}
# What Tailscale keeps in the kernel's firewall when it is left at its default: its chains and the jumps
# into them. Empty when ufw is the only firewall.
tailscale_rules() { e2e_target sh -c "{ iptables -S; ip6tables -S; } | grep -E -- '(^-N|-j) ts-' || true"; }
# The ufw rules as the user sees them, and the files they live in: what a rollback must give back.
ufw_rules() { e2e_target sh -c 'ufw status 2>/dev/null' || true; }
ufw_files() { e2e_target sh -c 'cd / && sha256sum etc/ufw/user.rules etc/ufw/user6.rules etc/ufw/after.rules etc/default/ufw'; }
assert_not_rolled_back() { # $1: what the caller was about to look at
  on_target ! -e "$STATE/rolled-back" || fail "the rollback fired before $1 (delay too short for this host?)"
}
# Run the launcher in the background, cut the control machine off from the tailnet as soon as the
# rollback timer is armed, and wait for the run to end. Secrets come from the caller's environment.
run_cut_after_arming() { # launcher arguments
  local bg_log="$E2E_WORK/bg.log" bg_rc="$E2E_WORK/bg.rc" bg_pid
  rm -f "$bg_log" "$bg_rc"
  (
    rc=0
    out="$(E2E_HARDEN_DOCKER_ARGS="--name $BG_NAME" e2e_harden "$@" 2>&1)" || rc=$?
    printf '%s\n' "$out" >"$bg_log"
    echo "$rc" >"$bg_rc"
  ) &
  bg_pid=$!
  for _ in $(seq 1 600); do
    [ "$(timer_state)" = active ] && break
    [ ! -e "$bg_rc" ] || { cat "$bg_log"; fail "the run ended before it armed the rollback timer"; }
    sleep 0.5
  done
  [ "$(timer_state)" = active ] || fail "the rollback timer was never armed"
  e2e_block_control_machine
  # A run cut off from its server must not hang (ansible.cfg's ServerAlive options): it ends well
  # before the timer has to be waited for twice. If it does hang, stop it so the scenario can report it.
  for _ in $(seq 1 120); do
    [ -e "$bg_rc" ] && break
    sleep 1
  done
  if [ ! -e "$bg_rc" ]; then
    docker rm -f "$BG_NAME" >/dev/null 2>&1 || true
    wait "$bg_pid" || true
    fail "the run did not end within 120 s of the tailnet being cut"
  fi
  wait "$bg_pid" || true
  [ "$(cat "$bg_rc")" -ne 0 ] || { cat "$bg_log"; fail "a run cut off from the server exited 0"; }
}
first_run() { # first run with everything a first run needs; extra args go to the launcher
  TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden target --password "$@"
}
assert_locked() {
  assert_public_ssh_closed
  assert_tailnet_ssh_works deploy "$admin_key"
  on_target -e "$DROPIN" || fail "the ssh hardening drop-in is missing"
  [ "$(ufw_state)" = "Status: active" ] || fail "ufw is not active: $(ufw_state)"
}
assert_stage1_state() { # nothing locked: the public door is as the provider left it
  assert_public_ssh_password_works
  on_target ! -e "$DROPIN" || fail "the ssh hardening drop-in exists"
  [ "$(ufw_state)" != "Status: active" ] || fail "ufw is active"
}

e2e_up
admin_key="$(e2e_keypair admin)"

# 1. fresh server, the main path: locked, confirmed, nothing else reachable than declared
e2e_write_inventory 'public_ports=["443/tcp"]'
e2e_reset_target
cloud_init_before="$(e2e_target sha256sum "$CLOUD_INIT")"
e2e_target_listen 443
e2e_target_listen 8080
e2e_target_listen 9100
first_run
succeeded "main path"
grep -qF 'FAIL' <<<"$out" && { echo "$out"; fail "a verify check failed"; }
assert_public_ssh_closed
assert_tailnet_ssh_works deploy "$admin_key"
e2e_tailnet_ssh deploy "$admin_key" sudo -n true || fail "deploy lost sudo"
pw_out="$(e2e_tailnet_ssh_password deploy "$ADMIN_PASSWORD" true 2>&1)" && fail "password login as deploy over the tailnet works"
grep -qF 'Permission denied' <<<"$pw_out" || fail "password login as deploy was not refused: $pw_out"
pw_out="$(e2e_tailnet_ssh_password root "$E2E_ROOT_PASSWORD" true 2>&1)" && fail "root login over the tailnet works"
grep -qF 'Permission denied' <<<"$pw_out" || fail "root login was not refused: $pw_out"
on_target -e "$STATE/lockdown-confirmed" || fail "no lockdown-confirmed marker"
[ "$(timer_state)" != active ] || fail "the rollback timer is still active"
assert_public_port_open 443
assert_public_port_closed 8080
assert_tailnet_port_closed 9100
[ "$(e2e_target sha256sum "$CLOUD_INIT")" = "$cloud_init_before" ] || fail "cloud-init's sshd drop-in was modified"
grep -qF 'OK    the ports allowed on tailscale0 are exactly [22/tcp]' <<<"$out" || { echo "$out"; fail "verify did not check the ports allowed on tailscale0"; }
grep -qF 'OK    Tailscale leaves the firewall to ufw' <<<"$out" || { echo "$out"; fail "verify did not look for Tailscale's own firewall rules"; }
[ -z "$(tailscale_rules)" ] || fail "Tailscale's own rules are in the firewall: $(tailscale_rules)"
pass "fresh server: public 22 closed, tailnet ssh as deploy only, 443 open and 8080 not, tailnet 9100 closed, ufw the only firewall, confirmed, timer gone"

# 2. a second run changes nothing
harden target
succeeded "second run"
grep -qF 'later run' <<<"$out" || { echo "$out"; fail "later run not announced"; }
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "second run changed something"; }
# every run arms the timer; on a confirmed server it is armed and cancelled within the same run
[ "$(timer_state)" != active ] || fail "the timer of a later run was not cancelled"
on_target ! -e "$SNAP" || fail "a rollback snapshot is left behind after a confirmed run"
on_target ! -e "$STATE/rolled-back" || fail "a rolled-back marker appeared"
assert_locked
pass "second run: later run, changed=0, timer cancelled, no snapshot left behind"

# 2b. a server hardened before the playbook switched Tailscale's own firewall rules off. They are
# Tailscale's default: a chain ahead of ufw's that accepts the tailnet interface and 41641/udp from any
# address. verify reads the kernel and fails, and the next run removes them.
e2e_target tailscale set --netfilter-mode=on
for _ in $(seq 1 20); do
  [ -z "$(tailscale_rules)" ] || break
  sleep 0.5
done
kernel="$(e2e_target iptables -S)"
[ "$(grep -m1 '^-A INPUT' <<<"$kernel")" = "-A INPUT -j ts-input" ] ||
  { echo "$kernel"; fail "the simulated state is not real: Tailscale's chain is not the first rule of INPUT"; }
grep -qx -- '-A ts-input -p udp -m udp --dport 41641 -j ACCEPT' <<<"$kernel" ||
  { echo "$kernel"; fail "the simulated state is not real: ts-input does not accept 41641/udp from any address"; }
! grep -qF 41641 <<<"$(ufw_rules)" || fail "ufw itself allows 41641: the test would prove nothing"
verify_out="$(e2e_target /usr/local/sbin/harden-linux-verify 2>&1)" && fail "verify passes with Tailscale's own rules ahead of ufw's"
grep -qx 'FAIL  Tailscale leaves the firewall to ufw' <<<"$verify_out" || fail "verify does not name Tailscale's rules: $verify_out"
[ "$(grep -c '^FAIL' <<<"$verify_out")" = 1 ] || fail "verify fails more than the one check: $verify_out"
harden target
succeeded "run on a server with Tailscale's own firewall rules"
grep -qF 'changed=1' <<<"$out" || { echo "$out"; fail "expected exactly one change (switching Tailscale's rules off)"; }
grep -qF 'OK    Tailscale leaves the firewall to ufw' <<<"$out" || { echo "$out"; fail "verify does not pass the check after the run"; }
[ -z "$(tailscale_rules)" ] || fail "Tailscale's own rules are still in the firewall: $(tailscale_rules)"
assert_locked
pass "Tailscale's own firewall rules (first in INPUT, 41641/udp open to all): verify fails on them, one run removes them, tailnet ssh works"

# 2c. a server hardened before tailnet_ports existed: ufw has only the old "Anywhere on tailscale0"
# rule, no per-port rules on tailscale0, and no tailnet-ports state file. verify fails on the old
# rule, an unconfirmed migration rolls back cleanly (and drops the new state file), and a confirmed
# migration removes the old rule without ever leaving tailscale0 without 22/tcp.
e2e_target ufw allow in on tailscale0 comment harden-linux-tailnet >/dev/null
# Both 22/tcp and Anywhere on tailscale0 are present: verify must fail and report both, so a
# verify that silently ignores Anywhere cannot pass on a server that holds both rules.
verify_both="$(e2e_target /usr/local/sbin/harden-linux-verify 2>&1)" && fail "verify passes with both 22/tcp and Anywhere on tailscale0"
grep -qxF 'INFO  ports allowed on tailscale0: [22/tcp Anywhere]' <<<"$verify_both" ||
  fail "verify INFO line does not show both 22/tcp and Anywhere on tailscale0: $verify_both"
grep -qxF 'FAIL  the ports allowed on tailscale0 are exactly [22/tcp]' <<<"$verify_both" ||
  fail "verify does not name the tailscale0 ports check when both rules are present: $verify_both"
[ "$(grep -c '^FAIL' <<<"$verify_both")" = 1 ] || fail "verify fails more than the one check when both rules are present: $verify_both"
e2e_target ufw delete allow in on tailscale0 to any port 22 proto tcp >/dev/null
e2e_target rm -f "$STATE/tailnet-ports"
ufw_fixture="$(ufw_rules)"
tailnet_to="$(sed -e 's/ (v6)//g' <<<"$ufw_fixture" | awk '/on tailscale0 +ALLOW/ { sub(/ +ALLOW.*/, ""); gsub(/ +/, " "); print }' | sort -u)"
[ "$tailnet_to" = "Anywhere on tailscale0" ] ||
  { echo "$ufw_fixture"; fail "the simulated state is not real: tailscale0 ALLOW rules are '$tailnet_to'"; }
on_target ! -e "$STATE/tailnet-ports" || fail "the simulated state is not real: tailnet-ports still exists"
assert_tailnet_ssh_works deploy "$admin_key"
assert_tailnet_port_open 9100
verify_out="$(e2e_target /usr/local/sbin/harden-linux-verify 2>&1)" && fail "verify passes with the old Anywhere on tailscale0 rule"
grep -qxF 'FAIL  the ports allowed on tailscale0 are exactly [22/tcp]' <<<"$verify_out" ||
  fail "verify does not name the tailscale0 ports check: $verify_out"
[ "$(grep -c '^FAIL' <<<"$verify_out")" = 1 ] || fail "verify fails more than the one check: $verify_out"
e2e_write_inventory 'public_ports=["443/tcp"]' rollback_timer_delay=120s
harden target -- --skip-tags stage3
succeeded "unconfirmed tailnet_ports migration"
assert_not_rolled_back "checking the migrated state"
[ "$(timer_state)" = active ] || fail "no rollback timer is armed during unconfirmed migration"
migrated_ufw="$(ufw_rules)"
grep -Eq '^22/tcp on tailscale0 +ALLOW' <<<"$migrated_ufw" || { echo "$migrated_ufw"; fail "22/tcp on tailscale0 is missing during migration"; }
! grep -qF 'Anywhere on tailscale0' <<<"$migrated_ufw" || { echo "$migrated_ufw"; fail "Anywhere on tailscale0 is still present during migration"; }
assert_not_rolled_back "the checks of the migrated state finished"
wait_for_rollback 200
[ "$(ufw_rules)" = "$ufw_fixture" ] || fail "ufw status after migration rollback is not the fixture's"
on_target ! -e "$STATE/tailnet-ports" || fail "tailnet-ports survived rollback when the snapshot had none"
assert_tailnet_ssh_works deploy "$admin_key"
assert_public_ssh_closed
e2e_write_inventory 'public_ports=["443/tcp"]'
harden target
succeeded "confirmed tailnet_ports migration"
grep -Eq 'changed=4 ' <<<"$out" || { echo "$out"; fail "expected exact change count on migration"; }
migrated_ufw="$(ufw_rules)"
! grep -qF 'Anywhere on tailscale0' <<<"$migrated_ufw" || { echo "$migrated_ufw"; fail "Anywhere on tailscale0 is still present after migration"; }
[ "$(e2e_target cat "$STATE/tailnet-ports")" = "22/tcp" ] || fail "tailnet-ports is not '22/tcp': $(e2e_target cat "$STATE/tailnet-ports")"
assert_tailnet_port_closed 9100
assert_locked
harden target
succeeded "rerun after tailnet_ports migration"
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "rerun after migration changed something"; }
pass "upgrade from Anywhere on tailscale0: verify fails, unconfirmed migration rolls back cleanly (no stale state file), confirmed migration closes 9100 and keeps tailnet ssh, rerun changed=0"

# 3. dropping a public port closes it
e2e_write_inventory 'public_ports=[]'
harden target
succeeded "no public ports"
assert_public_port_closed 443
assert_locked
pass "public_ports=[]: 443 is closed again"

# 3b. a run cut between "drop-in written" and "sshd restarted": the files say hardened, the daemon
# does not. Simulated on the confirmed server by restarting sshd (through the role's own restart
# script) without the drop-in, then putting the identical drop-in back WITHOUT a restart.
RESTART=/usr/local/sbin/harden-linux-restart-sshd
e2e_target sh -ec "cp $DROPIN /root/dropin.aside && rm $DROPIN && $RESTART >/dev/null && cp /root/dropin.aside $DROPIN"
pw_out="$(e2e_tailnet_ssh_password root "$E2E_ROOT_PASSWORD" true 2>&1)" ||
  fail "the simulated state is not real: root/password over the tailnet does not work: $pw_out"
harden target
succeeded "run with the daemon behind the files"
pw_out="$(e2e_tailnet_ssh_password root "$E2E_ROOT_PASSWORD" true 2>&1)" && fail "root/password over the tailnet still works after the run"
grep -qF 'Permission denied' <<<"$pw_out" || fail "root login was not refused: $pw_out"
pw_out="$(e2e_tailnet_ssh_password deploy "$ADMIN_PASSWORD" true 2>&1)" && fail "password login as deploy works after the run"
assert_locked
pass "sshd running behind its files: the run restarts it, root/password refused again"

# 3c. a later run that is not confirmed is rolled back to the CONFIRMED lockdown, not opened to the
# stage 1 state. The snapshot the run took when it armed the timer is what comes back.
e2e_write_inventory 'public_ports=["443/tcp"]' "${SWARM_CONFIRMED[@]}"
harden target
succeeded "confirmed server, 443 only"
assert_public_port_open 443
assert_public_port_closed 8080
assert_tailnet_port_closed 9100
ufw_before="$(ufw_rules)"
files_before="$(ufw_files)"
dropin_before="$(e2e_target sha256sum "$DROPIN")"
swarm_before="$(e2e_target cat "$STATE/swarm-ports")"
grep -qxF 'esp from 172.31.250.98 on eth0' <<<"$swarm_before" || fail "swarm-ports does not list the confirmed peer: $swarm_before"
e2e_write_inventory 'public_ports=["443/tcp","8080/tcp"]' 'tailnet_ports=["9100/tcp"]' swarm_interface=eth0 'swarm_peers=["172.31.250.99"]' \
  ssh_allow_tcp_forwarding=true rollback_timer_delay=120s
harden target -- --skip-tags stage3
succeeded "later run, not confirmed"
assert_not_rolled_back "looking at the changed state"
[ "$(timer_state)" = active ] || fail "no rollback timer is armed after a later run on a confirmed server"
on_target -e "$SNAP/complete" || fail "no complete rollback snapshot while the timer is armed"
assert_public_port_open 8080
assert_public_port_open 443
assert_tailnet_port_open 9100
assert_public_ssh_closed
sshd_conf="$(e2e_target sshd -T)" # captured first, see the note at e2e_target in lib.sh
grep -qx 'allowtcpforwarding yes' <<<"$sshd_conf" || fail "the changed drop-in is not in force"
assert_not_rolled_back "the checks of the changed state finished"
echo "  --- ufw before the run:"
sed 's/^/      /' <<<"$ufw_before"
echo "  --- ufw during the unconfirmed run:"
ufw_rules | sed 's/^/      /'
wait_for_rollback 200
echo "  --- ufw after the rollback:"
ufw_rules | sed 's/^/      /'
echo "  --- state dir after the rollback: $(e2e_target ls "$STATE" | tr '\n' ' ')"
assert_public_port_closed 8080
assert_public_port_open 443
assert_tailnet_port_closed 9100
assert_public_ssh_closed
pw_out="$(e2e_tailnet_ssh_password root "$E2E_ROOT_PASSWORD" true 2>&1)" && fail "root/password over the tailnet works after the rollback"
grep -qF 'Permission denied' <<<"$pw_out" || fail "root login was not refused: $pw_out"
sshd_conf="$(e2e_target sshd -T)"
grep -qx 'allowtcpforwarding no' <<<"$sshd_conf" || fail "sshd does not run the confirmed drop-in after the rollback"
assert_locked
on_target -e "$STATE/lockdown-confirmed" || fail "the rollback of a confirmed server removed lockdown-confirmed"
on_target ! -e "$SNAP" || fail "the snapshot is still there after the rollback"
[ "$(timer_state)" != active ] || fail "the timer is still active after it fired"
[ "$(ufw_rules)" = "$ufw_before" ] || fail "the ufw rules are not the confirmed ones"
[ "$(ufw_files)" = "$files_before" ] || fail "/etc/ufw is not the confirmed one"
[ "$(e2e_target sha256sum "$DROPIN")" = "$dropin_before" ] || fail "the sshd drop-in is not the confirmed one"
[ "$(e2e_target cat "$STATE/public-ports")" = "443/tcp" ] || fail "public-ports is not the confirmed one"
[ "$(e2e_target cat "$STATE/tailnet-ports")" = "22/tcp" ] || fail "tailnet-ports is not the confirmed one"
[ "$(e2e_target cat "$STATE/swarm-ports")" = "$swarm_before" ] || fail "swarm-ports is not the confirmed one"
pass "later run not confirmed: rolled back to the confirmed lockdown (8080 closed, 443 open, tailnet 9100 closed, 22 closed, forwarding off, the confirmed Swarm peer, still confirmed)"

# 3d. the run after that rollback
e2e_write_inventory 'public_ports=["443/tcp"]' "${SWARM_CONFIRMED[@]}"
harden target
succeeded "run after the rollback of a confirmed server"
on_target ! -e "$STATE/rolled-back" || fail "stale rolled-back marker"
[ "$(timer_state)" != active ] || fail "timer active after the run"
on_target ! -e "$SNAP" || fail "snapshot left behind"
grep -qF 'changed=1' <<<"$out" || { echo "$out"; fail "expected exactly one change (removing the rolled-back marker)"; }
assert_locked
assert_public_port_open 443
pass "run after the rollback: changed=1 (the marker), timer and snapshot gone"

# 3e. the tailnet is cut during a later run on a confirmed server: the last confirmed state comes back
# and the public door stays closed.
e2e_write_inventory 'public_ports=["443/tcp","8080/tcp"]' rollback_timer_delay=60s
ufw_before="$(ufw_rules)"
run_cut_after_arming target
wait_for_rollback 90
assert_public_ssh_closed
assert_public_port_closed 8080
assert_public_port_open 443
on_target -e "$STATE/lockdown-confirmed" || fail "the rollback removed lockdown-confirmed"
on_target ! -e "$SNAP" || fail "the snapshot is still there after the rollback"
[ "$(ufw_rules)" = "$ufw_before" ] || fail "the ufw rules are not the confirmed ones"
e2e_unblock_control_machine
assert_locked
pass "tailnet cut during a later run: rolled back to the confirmed lockdown, public 22 still closed, tailnet ssh works"
e2e_write_inventory 'public_ports=["443/tcp"]'
harden target
succeeded "rerun after the cut later run"
on_target ! -e "$STATE/rolled-back" || fail "stale rolled-back marker"

# 3f. a run cut before it confirmed, then another run before the timer fires: the snapshot stays the
# last confirmed state, not the half-changed state the first run left. Nothing to race: both runs end
# well inside the delay, and the check reads a file.
e2e_write_inventory 'public_ports=["443/tcp","8080/tcp"]' rollback_timer_delay=150s
ufw_before="$(ufw_rules)"
harden target -- --skip-tags stage3
succeeded "first unconfirmed run"
e2e_write_inventory 'public_ports=["443/tcp","8080/tcp","9090/tcp"]' rollback_timer_delay=150s
harden target -- --skip-tags stage3
succeeded "second unconfirmed run"
assert_not_rolled_back "looking at the snapshot"
[ "$(timer_state)" = active ] || fail "no timer after the second unconfirmed run"
snap_ports="$(e2e_target cat "$SNAP/public-ports" | tr '\n' ' ')"
[ "$snap_ports" = "443/tcp " ] || fail "the snapshot was replaced by a half-changed state: $snap_ports"
assert_not_rolled_back "the snapshot check finished"
wait_for_rollback 220
assert_public_port_closed 8080
assert_public_port_open 443
[ "$(ufw_rules)" = "$ufw_before" ] || fail "the ufw rules are not the confirmed ones"
assert_locked
pass "two unconfirmed runs in a row: the rollback goes back to the originally confirmed state"
e2e_write_inventory 'public_ports=[]'
harden target
succeeded "run after the double rollback"

# 3g. the rollback cannot unpack the saved /etc/ufw (the snapshot's ufw.tar is no archive any more), so
# the rules of the unconfirmed run stay in force. The lists must then stay as that run wrote them:
# they tell the next run which rules to remove. Put back from the snapshot, they would no longer name
# the ports that are still open, and nothing would close them.
e2e_write_inventory 'public_ports=["8080/tcp"]' 'tailnet_ports=["9100/tcp"]' swarm_interface=eth0 'swarm_peers=["172.31.250.99"]' rollback_timer_delay=120s
harden target -- --skip-tags stage3
succeeded "unconfirmed run whose snapshot is then broken"
assert_not_rolled_back "breaking the snapshot"
on_target -e "$SNAP/complete" || fail "no complete rollback snapshot while the timer is armed"
e2e_target sh -c "echo 'not a tar archive' >$SNAP/ufw.tar"
ufw_unconfirmed="$(ufw_rules)"
assert_public_port_open 8080
assert_tailnet_port_open 9100
assert_not_rolled_back "the snapshot was broken"
wait_for_rollback 200
[ "$(ufw_rules)" = "$ufw_unconfirmed" ] || fail "the simulated failure is not real: the rollback changed the ufw rules"
listed="$(e2e_target cat "$STATE/public-ports" | tr '\n' ' ')"
[ "$listed" = "8080/tcp " ] || fail "public-ports does not list the port the rules still open: '$listed'"
listed="$(e2e_target cat "$STATE/tailnet-ports" | tr '\n' ' ')"
[ "$listed" = "22/tcp 9100/tcp " ] || fail "tailnet-ports does not list the port the rules still open: '$listed'"
listed="$(e2e_target cat "$STATE/swarm-ports")"
grep -qxF 'esp from 172.31.250.99 on eth0' <<<"$listed" || fail "swarm-ports does not list the peer the rules still admit: '$listed'"
on_target ! -e "$SNAP" || fail "the snapshot is still there after the rollback"
e2e_write_inventory 'public_ports=[]'
harden target
succeeded "run after a rollback that could not restore /etc/ufw"
assert_public_port_closed 8080
assert_tailnet_port_closed 9100
! grep -qF '172.31.250.99' <<<"$(ufw_rules)" || { ufw_rules; fail "the rules of the Swarm peer are still there"; }
on_target ! -e "$STATE/rolled-back" || fail "stale rolled-back marker"
assert_locked
pass "rollback that cannot unpack the saved /etc/ufw: public-ports, tailnet-ports and swarm-ports still list what the rules open, and the next run closes 8080 and tailnet 9100 and removes the Swarm peer's rules"

# 4. never confirmed: the timer puts the stage 1 state back, and a later run locks again
e2e_write_inventory rollback_timer_delay=60s # stage 2 itself takes ~25 s after arming; the checks below need the rest
e2e_reset_target
first_run -- --skip-tags stage3
succeeded "lockdown without confirmation"
[ "$(timer_state)" = active ] || fail "the rollback timer is not armed after stage 2"
assert_locked
on_target ! -e "$STATE/lockdown-confirmed" || fail "lockdown-confirmed exists before stage 3"
wait_for_rollback 120
assert_stage1_state
[ "$(timer_state)" != active ] || fail "the timer is still active after it fired"
on_target ! -e "$STATE/lockdown-confirmed" || fail "lockdown-confirmed exists after a rollback"
pass "unconfirmed lockdown: rolled back after the delay, stage 1 state restored"

# 4b. a list of the ports allowed on the last run is there and cannot be read (a directory in its
# place): the run stops at the read of that list and reconciles nothing on that list's side. Taken for
# "no list", it would keep the rule of every entry that was removed since. The list here is
# tailnet-ports, which the role reads first, before either side has changed anything, so the firewall's
# files must be as they were. With public-ports the run would stop after the tailnet side was
# reconciled. The rollback above left the lists of the unconfirmed run.
e2e_target sh -ec "mv $STATE/tailnet-ports /root/tailnet-ports.aside && mkdir $STATE/tailnet-ports"
files_before="$(ufw_files)"
e2e_write_inventory 'tailnet_ports=["9100/tcp"]'
harden target
refused "a list of allowed ports that cannot be read" "$STATE/tailnet-ports"
stopped_at="$(awk '/^TASK \[/ { task = $0 } /^fatal: / { print task; exit }' <<<"$out")"
grep -qF 'Read the tailnet ports allowed on the last run' <<<"$stopped_at" ||
  { echo "$out"; fail "the run did not stop at the read of the list, but at: $stopped_at"; }
[ "$(ufw_files)" = "$files_before" ] || fail "the run changed the firewall's files although it could not read the list"
e2e_target sh -ec "rmdir $STATE/tailnet-ports && mv /root/tailnet-ports.aside $STATE/tailnet-ports"
pass "tailnet-ports cannot be read: the run stops at the read of that list and names the file; it is the first list read, so no rule changed"

e2e_write_inventory
harden target
succeeded "run after a rollback"
assert_locked
assert_public_ssh_closed
on_target -e "$STATE/lockdown-confirmed" || fail "not confirmed after the rerun"
on_target ! -e "$STATE/rolled-back" || fail "stale rolled-back marker"
[ "$(timer_state)" != active ] || fail "timer active after confirmation"
pass "run after a rollback: re-armed, locked, confirmed, rolled-back marker gone"

# 5. the tailnet is cut during stage 2: the run fails, the timer fires, the server is reachable again
e2e_write_inventory rollback_timer_delay=45s
e2e_reset_target
TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" run_cut_after_arming target --password
wait_for_rollback 90
assert_public_ssh_password_works
on_target ! -e "$STATE/lockdown-confirmed" || fail "a cut run was confirmed"
pass "tailnet cut during stage 2: the run failed and the timer restored public ssh"
e2e_unblock_control_machine
e2e_write_inventory
harden target
succeeded "rerun after the cut"
assert_locked
on_target -e "$STATE/lockdown-confirmed" || fail "not confirmed after the rerun"
pass "rerun after the cut: locked and confirmed"

# 6. a node key that expires cannot be locked in behind
e2e_node_expiry 180d
e2e_reset_target
first_run
refused "expiring key, stage 1" "tailscale_allow_key_expiry"
assert_stage1_state
# stage 1 stopped before the gate, so the tailnet path has not been used yet: give it a moment, as a user would
e2e_client_can_connect "$(e2e_target_tailnet_ip)" 22 30 || fail "the control machine cannot reach the target over the tailnet"
harden target
refused "expiring key, plain rerun" "expire"
grep -qF 'later run' <<<"$out" || { echo "$out"; fail "the rerun did not take the later-run path"; }
grep -qF 'tailscale_allow_key_expiry' <<<"$out" || { echo "$out"; fail "the rerun does not name the way out"; }
assert_stage1_state
e2e_node_expiry 0
pass "expiring key: refused again on the later-run path, nothing locked"

# 7. no break-glass: refused before anything is locked; root's console login can stand in for it
e2e_reset_target
TS_AUTHKEY="$(e2e_authkey)" harden target --password
refused "no break-glass" "HARDEN_ADMIN_PASSWORD"
assert_stage1_state
e2e_write_inventory break_glass_user=root
harden target
succeeded "break_glass_user=root"
assert_locked
pass "no console password: refused before the lockdown; break_glass_user=root accepts root's"
e2e_write_inventory

# 8. key mode as a non-root bootstrap user, full run
e2e_reset_target
bkey="$(e2e_keypair bootstrap)"
e2e_install_bootstrap_key ubuntu "$bkey.pub"
e2e_write_inventory bootstrap_user=ubuntu
TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden target --key "$bkey"
succeeded "key mode as ubuntu"
assert_locked
pass "--key as a non-root user: locked, tailnet ssh works"

# 9. a declared 22/tcp stays open, but root and passwords are refused on it; removing it again
# leaves 22/tcp on tailscale0 intact
e2e_write_inventory bootstrap_user=ubuntu 'public_ports=["22/tcp"]'
harden target
succeeded "public 22 declared"
assert_public_port_open 22
assert_public_ssh_password_refused
assert_tailnet_ssh_works deploy "$admin_key"
pass "22/tcp declared public: the port answers, root/password is refused"
e2e_write_inventory bootstrap_user=ubuntu 'public_ports=[]'
harden target
succeeded "public 22 removed again"
rules_after="$(ufw_rules)"
grep -Eq '^22/tcp on tailscale0 +ALLOW' <<<"$rules_after" || { echo "$rules_after"; fail "removing public 22/tcp removed 22/tcp on tailscale0"; }
! grep -Eq '^22/tcp +ALLOW' <<<"$rules_after" || { echo "$rules_after"; fail "public 22/tcp rule was not removed"; }
assert_public_ssh_closed
assert_tailnet_ssh_works deploy "$admin_key"
pass "22/tcp removed from public_ports: public 22 closed, 22/tcp on tailscale0 intact, tailnet ssh works"

# leave a default server behind
e2e_write_inventory
e2e_reset_target
