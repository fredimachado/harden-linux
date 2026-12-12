#!/usr/bin/env bash
# docker_lockdown against a real Docker daemon, real published containers, a second network
# interface, container egress (default bridge, user-defined br-<id> bridge, and Swarm routing mesh),
# later runs, Docker restarts, and upgrading from the old interface-scoped block.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

ADMIN_PASSWORD="admin-console-pw-$$"
SIDE_NET=harden-e2e-side
SIDE_SUBNET=172.31.251.0/24
SIDE_IP=172.31.251.10
EGRESS_HOST=172.31.250.2
EGRESS_PORT=8080

export HARDEN_SSH_PASSWORD="$E2E_ROOT_PASSWORD"
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD HARDEN_VAULT_PASSWORD

cleanup() {
  docker network disconnect -f "$SIDE_NET" "$_E2E_TARGET" >/dev/null 2>&1 || true
  docker network rm "$SIDE_NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

first_run() {
  TS_AUTHKEY="$(e2e_authkey)" HARDEN_ADMIN_PASSWORD="$ADMIN_PASSWORD" harden target --password "$@"
}

# Succeeds once host:port accepts a TCP connection from a throwaway runner on the second network.
# Exit 3 means "never connected"; any other non-zero exit is a harness problem.
side_can_connect() {
  local host="$1" port="$2" timeout="${3:-5}"
  docker run --rm --network "$SIDE_NET" "$E2E_RUNNER_IMAGE" python3 -I -c '
import socket, sys, time
host, port, timeout = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
deadline = time.time() + timeout
while True:
    s = socket.socket()
    s.settimeout(min(3, max(0.5, deadline - time.time())))
    try:
        s.connect((host, port))
        sys.exit(0)
    except OSError:
        pass
    finally:
        s.close()
    if time.time() >= deadline:
        sys.exit(3)
    time.sleep(0.5)
' "$host" "$port" "$timeout"
}

assert_side_port_closed() {
  local rc=0
  side_can_connect "$SIDE_IP" "$1" 5 || rc=$?
  case "$rc" in
    3) return 0 ;;
    0) fail "second-interface port $1 ($SIDE_IP:$1) accepts connections" ;;
    *) fail "second-interface closed-port probe itself failed (exit $rc)" ;;
  esac
}

assert_published_port_locked() {
  local label="$1" port="$2"
  assert_public_port_closed "$port"
  pass "$label: port $port closed on public address ($E2E_PUBLIC_IP)"
  assert_side_port_closed "$port"
  pass "$label: port $port closed on second interface ($SIDE_IP)"
  assert_tailnet_port_open "$port"
  pass "$label: port $port open on tailnet address ($(e2e_target_tailnet_ip))"
}

assert_container_egress() {
  local name="$1"
  e2e_target docker exec "$name" sh -c "nc -w 4 $EGRESS_HOST $EGRESS_PORT </dev/null >/dev/null 2>&1" ||
    fail "container $name cannot reach $EGRESS_HOST:$EGRESS_PORT"
}

# Each of the six managed rules appears once in DOCKER-USER and none of the old block's rules remain.
# Does not assert total count: older Docker versions may append their own -j RETURN rule.
assert_docker_user_rules() {
  local rules rule
  rules="$(e2e_target iptables -S DOCKER-USER)"
  for rule in \
    '-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT' \
    '-A DOCKER-USER -i tailscale0 -j ACCEPT' \
    '-A DOCKER-USER -i lo -j ACCEPT' \
    '-A DOCKER-USER -i docker+ -j RETURN' \
    '-A DOCKER-USER -i br-+ -j RETURN' \
    '-A DOCKER-USER -m conntrack --ctstate NEW -j DROP'; do
    [ "$(grep -cxF -- "$rule" <<<"$rules")" = 1 ] || { echo "$rules"; fail "DOCKER-USER lacks '$rule' or has it more than once"; }
  done
  ! grep -qxF -- '-A DOCKER-USER -i docker0 -j RETURN' <<<"$rules" || { echo "$rules"; fail "DOCKER-USER still holds old docker0 rule"; }
  ! grep -qxF -- '-A DOCKER-USER -i br+ -j RETURN' <<<"$rules" || { echo "$rules"; fail "DOCKER-USER still holds old br+ rule"; }
  ! grep -qE -- '^-A DOCKER-USER -i [^[:space:]]+ -m conntrack --ctstate NEW -j DROP$' <<<"$rules" ||
    { echo "$rules"; fail "DOCKER-USER still holds an interface-scoped DROP rule"; }
}

assert_case1_probes() {
  local label="$1"
  assert_published_port_locked "$label" 8080
  assert_container_egress web
  pass "$label: container web (docker0) reaches $EGRESS_HOST:$EGRESS_PORT"
  assert_container_egress app
  pass "$label: container app (appnet, $app_bridge) reaches $EGRESS_HOST:$EGRESS_PORT"
}

e2e_up
rm -f "$E2E_WORK/secrets.yml"

# 1. fresh server with a second interface attached before the first run, docker_lockdown_enabled=true,
# then real Docker and containers on docker0 (publishing 8080) and on a user-defined br-<id> bridge.
e2e_write_inventory docker_lockdown_enabled=true
e2e_reset_target
# dockerd's overlay2 fails on the container's own overlayfs root; tmpfs gives it a writable store.
e2e_target sh -ec '
  mkdir -p /var/lib/docker /var/lib/containerd
  mount -t tmpfs tmpfs /var/lib/docker
  mount -t tmpfs tmpfs /var/lib/containerd
'
docker network inspect "$SIDE_NET" >/dev/null 2>&1 ||
  docker network create --subnet "$SIDE_SUBNET" "$SIDE_NET" >/dev/null
docker network connect --ip "$SIDE_IP" "$SIDE_NET" "$_E2E_TARGET"

first_run
succeeded "first run with docker_lockdown_enabled=true"
grep -qE '(^|[^A-Za-z])FAIL( |$)' <<<"$out" && { echo "$out"; fail "a verify check failed"; }
grep -qF 'OK    DOCKER-USER accepts the tailnet interface' <<<"$out" || { echo "$out"; fail "verify has no OK line for tailnet DOCKER-USER rule"; }
grep -qF 'OK    DOCKER-USER drops new connections from everywhere else' <<<"$out" || { echo "$out"; fail "verify has no OK line for catch-all DOCKER-USER rule"; }
echo "  --- interfaces and default route:"
e2e_target sh -c "ip -o -4 addr show | awk '{print \$2, \$4}'; ip -o -4 route show to default" | sed 's/^/      /'
echo "  --- iptables -S DOCKER-USER after first run:"
e2e_target iptables -S DOCKER-USER | sed 's/^/      /'

# Install Docker inside the hardened target and start the two containers.
e2e_target sh -ec '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq docker.io
' >/dev/null
wait_on_target 60 "docker info" || fail "dockerd did not become ready in the target"

e2e_target docker run -d --name web --restart unless-stopped -p 8080:80 nginx:alpine >/dev/null
wait_on_target 30 "curl -fsS --max-time 2 http://127.0.0.1:8080" || fail "container web did not answer on 127.0.0.1:8080"

e2e_target docker network create appnet >/dev/null
app_net_id="$(e2e_target docker network inspect -f '{{.Id}}' appnet)"
app_bridge="br-${app_net_id:0:12}"
e2e_target ip link show "$app_bridge" >/dev/null || fail "expected user-defined Docker bridge $app_bridge"
e2e_target docker run -d --name app --restart unless-stopped --network appnet nginx:alpine >/dev/null
wait_on_target 30 '[ "$(docker inspect -f "{{.State.Running}}" app)" = true ]' || fail "container app did not start"

assert_case1_probes "case 1"
pass "case 1: published 8080 closed on both interfaces and open on tailnet; egress works from docker0 and $app_bridge"

# 2. later run with Docker running: changed=0, chain holds the six rules once, probes hold;
# and again after systemctl restart docker.
harden target
succeeded "case 2 later run"
grep -qF 'later run' <<<"$out" || { echo "$out"; fail "later run not announced"; }
grep -qF 'changed=0' <<<"$out" || { echo "$out"; fail "later run with Docker running changed something"; }
echo "  --- iptables -S DOCKER-USER after later run:"
e2e_target iptables -S DOCKER-USER | sed 's/^/      /'
assert_docker_user_rules
assert_case1_probes "case 2 (later run)"

e2e_target systemctl restart docker
wait_on_target 60 "docker info" || fail "dockerd did not come back after restart"
wait_on_target 30 "curl -fsS --max-time 2 http://127.0.0.1:8080" || fail "container web did not answer after docker restart"
wait_on_target 30 '[ "$(docker inspect -f "{{.State.Running}}" app)" = true ]' || fail "container app did not start after docker restart"
echo "  --- iptables -S DOCKER-USER after docker restart:"
e2e_target iptables -S DOCKER-USER | sed 's/^/      /'
assert_docker_user_rules
assert_case1_probes "case 2 (after docker restart)"
pass "case 2: later run changed=0, chain intact, probes hold before and after docker restart"

# 3. upgrade from the old interface-scoped block in /etc/ufw/after.rules.
default_route="$(e2e_target ip -o -4 route show to default)"
default_if="$(awk '{print $5; exit}' <<<"$default_route")"
[ -n "$default_if" ] || fail "case 3: could not determine default-route interface"
e2e_target python3 -c '
import sys
nic = sys.argv[1]
path = "/etc/ufw/after.rules"
with open(path, "r") as f:
    text = f.read()
begin = "# BEGIN harden-linux DOCKER-USER\n"
end = "# END harden-linux DOCKER-USER"
i = text.index(begin)
j = text.index(end, i)
old_block = (
    "*filter\n"
    ":DOCKER-USER - [0:0]\n"
    "-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT\n"
    "-A DOCKER-USER -i tailscale0 -j ACCEPT\n"
    "-A DOCKER-USER -i lo -j ACCEPT\n"
    "-A DOCKER-USER -i docker0 -j RETURN\n"
    "-A DOCKER-USER -i br+ -j RETURN\n"
    f"-A DOCKER-USER -i {nic} -m conntrack --ctstate NEW -j DROP\n"
    "COMMIT\n"
)
with open(path, "w") as f:
    f.write(text[: i + len(begin)] + old_block + text[j:])
' "$default_if"
e2e_target ufw reload >/dev/null
old_rules="$(e2e_target iptables -S DOCKER-USER)"
echo "  --- iptables -S DOCKER-USER with simulated old block (default_if=$default_if):"
sed 's/^/      /' <<<"$old_rules"
grep -qxF -- "-A DOCKER-USER -i $default_if -m conntrack --ctstate NEW -j DROP" <<<"$old_rules" ||
  fail "case 3: simulated old DROP rule is not in DOCKER-USER"
! grep -qxF -- '-A DOCKER-USER -m conntrack --ctstate NEW -j DROP' <<<"$old_rules" ||
  fail "case 3: catch-all DROP rule is still in DOCKER-USER after writing old block"

pub_open=0
side_open=0
e2e_client_can_connect "$E2E_PUBLIC_IP" 8080 5 && pub_open=1 || true
side_can_connect "$SIDE_IP" 8080 5 && side_open=1 || true
echo "  --- case 3 old-block probes: $E2E_PUBLIC_IP:8080 open=$pub_open, $SIDE_IP:8080 open=$side_open"
[ "$pub_open" -eq 1 ] || [ "$side_open" -eq 1 ] ||
  fail "case 3: neither $E2E_PUBLIC_IP nor $SIDE_IP answered on 8080 with the old block"

harden target
succeeded "case 3 upgrade run"
awk '
  /TASK \[.*Manage the DOCKER-USER block in after\.rules\]/ { want=1; next }
  want && /^changed: \[target\]/ { found=1; exit }
  want && /^(TASK|PLAY)/ { exit }
  END { exit !found }
' <<<"$out" || { echo "$out"; fail "case 3: upgrade run did not report a change in Manage the DOCKER-USER block in after.rules"; }
echo "  --- iptables -S DOCKER-USER after upgrade:"
e2e_target iptables -S DOCKER-USER | sed 's/^/      /'
assert_docker_user_rules
assert_case1_probes "case 3 (after upgrade)"
pass "case 3: upgrade from old block changed after.rules, replaced chain, and closed the gap"

# 4. Docker Swarm routing mesh: published port 8083 and egress through docker_gwbridge.
e2e_target docker swarm init --advertise-addr "$E2E_PUBLIC_IP" >/dev/null
e2e_target docker service create --detach --name mesh --publish 8083:80 --replicas 1 nginx:alpine >/dev/null
wait_on_target 60 "docker service ps --filter desired-state=running --format '{{.CurrentState}}' mesh | grep -q '^Running '" ||
  fail "case 4: Swarm service mesh task did not reach Running"
wait_on_target 30 "curl -fsS --max-time 2 http://127.0.0.1:8083" ||
  fail "case 4: Swarm service mesh did not answer on 127.0.0.1:8083"
echo "  --- iptables -S DOCKER-USER with Swarm service running:"
e2e_target iptables -S DOCKER-USER | sed 's/^/      /'
assert_docker_user_rules
assert_published_port_locked "case 4" 8083
mesh_cids="$(e2e_target docker ps --filter name=mesh -q)"
mesh_cid="$(head -n 1 <<<"$mesh_cids")"
[ -n "$mesh_cid" ] || fail "case 4: no running container found for service mesh"
assert_container_egress "$mesh_cid"
pass "case 4: Swarm service container ($mesh_cid, docker_gwbridge) reaches $EGRESS_HOST:$EGRESS_PORT"
e2e_target docker service rm mesh >/dev/null
e2e_target docker swarm leave --force >/dev/null
pass "case 4: Swarm service port 8083 locked on both interfaces and open on tailnet; egress works"

# leave a default server behind (cleanup trap disconnects and removes the second network)
e2e_write_inventory
e2e_reset_target
