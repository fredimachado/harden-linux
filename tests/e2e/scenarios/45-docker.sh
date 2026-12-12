#!/usr/bin/env bash
# docker_lockdown against a real Docker daemon, real published containers, a second network
# interface and container egress (default bridge and user-defined br-<id> bridge).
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

wait_on_target() {
  local seconds="$1" i
  shift
  for i in $(seq 1 "$seconds"); do
    e2e_target sh -c "$*" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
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

assert_container_egress() {
  local name="$1"
  e2e_target docker exec "$name" sh -c "nc -w 4 $EGRESS_HOST $EGRESS_PORT </dev/null >/dev/null 2>&1" ||
    fail "container $name cannot reach $EGRESS_HOST:$EGRESS_PORT"
}

assert_case1_probes() {
  local label="$1"
  assert_public_port_closed 8080
  pass "$label: port 8080 closed on public address ($E2E_PUBLIC_IP)"
  assert_side_port_closed 8080
  pass "$label: port 8080 closed on second interface ($SIDE_IP)"
  assert_tailnet_port_open 8080
  pass "$label: port 8080 open on tailnet address ($(e2e_target_tailnet_ip))"
  assert_container_egress web
  pass "$label: container web (docker0) reaches $EGRESS_HOST:$EGRESS_PORT"
  assert_container_egress app
  pass "$label: container app (appnet, $app_bridge) reaches $EGRESS_HOST:$EGRESS_PORT"
}

e2e_up
admin_key="$(e2e_keypair admin)"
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

# leave a default server behind (cleanup trap disconnects and removes the second network)
e2e_write_inventory
e2e_reset_target
