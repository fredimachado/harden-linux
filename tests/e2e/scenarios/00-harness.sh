#!/usr/bin/env bash
# Proves the harness can host everything the product will later do:
# real systemd, a tailnet, tailnet SSH, a ufw lockdown and a systemd-timer rollback.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

# 1. fresh server on a fresh stack
e2e_up
e2e_reset_target

# 2. the provider-style public door works
assert_public_ssh_password_works
pass "public ssh with root password works on a fresh server"

# 3. systemd is PID 1
[ "$(e2e_target cat /proc/1/comm)" = systemd ] || fail "PID 1 in target is not systemd"
state=""
for _ in $(seq 1 60); do
  state="$(e2e_target systemctl is-system-running 2>/dev/null || true)"
  case "$state" in running | degraded) break ;; esac
  sleep 1
done
case "$state" in running | degraded) pass "systemd is PID 1 and is-system-running=$state" ;; *) fail "systemctl is-system-running reports '$state'" ;; esac

# 4. the runner image is usable from "your machine"
e2e_client ansible --version >/dev/null || fail "ansible --version failed in runner"
collections="$(e2e_client ansible-galaxy collection list)"
grep -q 'ansible\.posix' <<<"$collections" || fail "ansible.posix missing from runner image"
grep -q 'community\.general' <<<"$collections" || fail "community.general missing from runner image"
pass "runner image has ansible and both pinned collections"

# 5. tailnet path, by hand (the roles automate this later)
e2e_target sh -ec '
  install -d -m 0755 /usr/share/keyrings
  curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.noarmor.gpg -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.tailscale-keyring.list -o /etc/apt/sources.list.d/tailscale.list
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tailscale >/dev/null
'
e2e_target tailscale up --login-server http://172.31.250.2:8080 --auth-key "$(e2e_authkey)" --hostname target
ts_ip="$(e2e_target_tailnet_ip)"
case "$ts_ip" in 100.*) pass "target joined the tailnet as $ts_ip" ;; *) fail "unexpected tailnet ip '$ts_ip'" ;; esac
e2e_client_can_connect "$ts_ip" 22 30 || fail "client cannot open tcp/22 on $ts_ip"
pass "client reaches tcp/22 over the tailnet"
key="$(e2e_keypair root-key)"
e2e_install_bootstrap_key root "$key.pub"
assert_tailnet_ssh_works root "$key"
pass "ssh over the tailnet works with a key"

# 6. what does headscale put in KeyExpiry?
expiry="$(e2e_target tailscale status --json | e2e_target python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"].get("KeyExpiry", "<absent>"))')"
echo "KeyExpiry for the joined node: $expiry"

# 7. firewall viability
e2e_target sh -ec '
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ufw >/dev/null
  ufw allow in on tailscale0
  ufw default deny incoming
  ufw --force enable
'
assert_public_ssh_closed
pass "public ssh is closed after ufw lockdown"
assert_tailnet_ssh_works root "$key"
pass "tailnet ssh still works after ufw lockdown"

# 8. timer viability: a transient systemd timer undoes the lockdown
# AccuracySec=1s: systemd's default accuracy is 1min, which let a 20s timer fire at ~40s here.
e2e_target systemd-run --on-active=20s --timer-property=AccuracySec=1s --unit=e2e-probe /bin/sh -c 'ufw --force disable'
sleep 30
assert_public_ssh_password_works
pass "timer fired and reopened public ssh"

# 9. throwing the server away leaves nothing behind
e2e_reset_target
if e2e_target sh -c 'command -v tailscale' >/dev/null 2>&1; then fail "tailscale survived the reset"; fi
assert_public_ssh_password_works
if e2e_target_tailnet_ip >/dev/null 2>&1; then fail "old node still registered in headscale after reset"; fi
pass "reset gives a pristine server and removes the node from headscale"
