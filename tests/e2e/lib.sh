# shellcheck shell=bash
# Harness functions for the e2e scenarios. Source this file; do not execute it.
#
# Works from Git Bash on Windows and from Linux bash. MSYS path conversion is switched off for
# every docker call, so any host path handed to docker must be a native one (see _e2e_native).

export MSYS_NO_PATHCONV=1

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E2E_REPO="$(cd "$E2E_DIR/../.." && pwd)"
E2E_WORK="$E2E_DIR/.work"
E2E_PUBLIC_IP=172.31.250.10
E2E_ROOT_PASSWORD=harness-root-pw
E2E_RUNNER_IMAGE=harden-linux-runner
E2E_HEADSCALE_URL=http://172.31.250.2:8080
E2E_HEADSCALE_USER=e2e

_E2E_HEADSCALE=harden-e2e-headscale
_E2E_TSCLIENT=harden-e2e-tsclient
_E2E_TARGET=harden-e2e-target

# Native (docker-friendly) form of an existing directory: C:/... under Git Bash, unchanged on Linux.
_e2e_native() { (cd "$1" && { pwd -W 2>/dev/null || pwd; }); }

_e2e_log() { echo "e2e: $*" >&2; }

_e2e_dc() { (cd "$E2E_DIR" && docker compose "$@"); }

# docker compose, silent unless it fails.
_e2e_compose_quiet() {
  local out
  out="$(_e2e_dc "$@" 2>&1)" || {
    echo "$out" >&2
    return 1
  }
}

_e2e_hs() { docker exec "$_E2E_HEADSCALE" headscale "$@"; }

# Run python in the runner image, program in $1, stdin passed through.
_e2e_py() { docker run --rm -i "$E2E_RUNNER_IMAGE" python3 -I -c "$@"; }

_e2e_work_mount() {
  mkdir -p "$E2E_WORK"
  printf '%s:/e2e' "$(_e2e_native "$E2E_WORK")"
}

pass() { echo "  ok   $*"; }
fail() {
  echo "  FAIL $*" >&2
  exit 1
}

# Host path under $E2E_WORK -> path inside client containers.
_e2e_client_path() {
  case "$1" in
    "$E2E_WORK"/*) printf '/e2e/%s' "${1#"$E2E_WORK"/}" ;;
    *) fail "path is not under \$E2E_WORK: $1" ;;
  esac
}

# --- running things ----------------------------------------------------------------------------

# Run a command as root in the target. stdin is passed through.
e2e_target() { docker exec -i "$_E2E_TARGET" "$@"; }

# Run a command "from your machine": a throwaway runner container inside tsclient's netns.
# $E2E_WORK is mounted at /e2e. stdin is passed through.
e2e_client() {
  docker run --rm -i --network "container:$_E2E_TSCLIENT" -v "$(_e2e_work_mount)" \
    "$E2E_RUNNER_IMAGE" "$@"
}

# Succeeds once host:port accepts a TCP connection from the client, retrying for timeout seconds.
# Exit 3 means "never connected"; any other non-zero exit is a harness problem.
e2e_client_can_connect() {
  local host="$1" port="$2" timeout="${3:-5}"
  e2e_client python3 -I -c '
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

# --- stack lifecycle ---------------------------------------------------------------------------

_e2e_wait_headscale() {
  local i status
  for i in $(seq 1 60); do
    status="$(docker inspect -f '{{.State.Health.Status}}' "$_E2E_HEADSCALE" 2>/dev/null || true)"
    [ "$status" = healthy ] && return 0
    sleep 1
  done
  fail "headscale did not become healthy"
}

_e2e_headscale_user_id() {
  _e2e_hs users list -o json | _e2e_py '
import json, sys
users = json.load(sys.stdin) or []
print(next((u["id"] for u in users if u["name"] == sys.argv[1]), ""))
' "$E2E_HEADSCALE_USER"
}

_e2e_ensure_headscale_user() {
  [ -n "$(_e2e_headscale_user_id)" ] || _e2e_hs users create "$E2E_HEADSCALE_USER" >/dev/null
}

_e2e_tsclient_joined() {
  [ "$(docker exec "$_E2E_TSCLIENT" tailscale status --json 2>/dev/null | _e2e_py '
import json, sys
print(json.load(sys.stdin).get("BackendState", ""))
' 2>/dev/null)" = Running ]
}

_e2e_join_tsclient() {
  _e2e_tsclient_joined && return 0
  local i
  for i in $(seq 1 30); do
    docker exec "$_E2E_TSCLIENT" test -S /var/run/tailscale/tailscaled.sock 2>/dev/null && break
    sleep 1
  done
  docker exec "$_E2E_TSCLIENT" tailscale up --login-server "$E2E_HEADSCALE_URL" \
    --auth-key "$(e2e_authkey)" --hostname control --accept-dns=false >/dev/null
  _e2e_tsclient_joined || fail "tsclient did not join the tailnet"
}

# Build the runner image, bring the stack up, create the headscale user, join tsclient. Idempotent.
e2e_up() {
  _e2e_log "building runner image"
  (cd "$E2E_REPO" && docker build -q -f runner/Dockerfile -t "$E2E_RUNNER_IMAGE" .) >/dev/null ||
    fail "runner image build failed"
  mkdir -p "$E2E_WORK"
  _e2e_log "starting stack"
  _e2e_compose_quiet up -d --build || fail "docker compose up failed"
  _e2e_wait_headscale
  _e2e_ensure_headscale_user
  _e2e_join_tsclient
}

e2e_down() {
  _e2e_dc down -v --remove-orphans
  if [ -d "$E2E_WORK" ]; then
    rm -rf "$E2E_WORK" 2>/dev/null || true
    # files written by the root user of a container may not be removable from the host
    if [ -d "$E2E_WORK" ]; then
      docker run --rm -v "$(_e2e_work_mount)" "$E2E_RUNNER_IMAGE" sh -c 'rm -rf /e2e/* /e2e/.[!.]*'
      rm -rf "$E2E_WORK"
    fi
  fi
}

# Remove every headscale node that belongs to the target.
_e2e_delete_target_nodes() {
  local id
  for id in $(_e2e_hs nodes list -o json | _e2e_py '
import json, sys
for n in json.load(sys.stdin) or []:
    if n.get("name", "").split("-")[0] == "target" or n.get("given_name", "").split("-")[0] == "target":
        print(n["id"])
'); do
    _e2e_hs nodes delete --identifier "$id" --force >/dev/null
  done
}

_e2e_public_ssh_password() {
  e2e_client sshpass -p "$E2E_ROOT_PASSWORD" ssh -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o PubkeyAuthentication=no \
    -o PreferredAuthentications=password -o ConnectTimeout=5 "root@$E2E_PUBLIC_IP" "$@"
}

# Throw the server away and get a fresh one: new container (new host keys, pristine filesystem),
# node removed from headscale, sshd answering.
e2e_reset_target() {
  _e2e_log "resetting target"
  _e2e_delete_target_nodes
  _e2e_compose_quiet up -d --force-recreate --no-deps target || fail "could not recreate target"
  local i
  for i in $(seq 1 90); do
    _e2e_public_ssh_password true >/dev/null 2>&1 && return 0
    sleep 1
  done
  fail "target sshd did not answer after reset"
}

# --- tailnet -----------------------------------------------------------------------------------

# A fresh single-use pre-auth key for user e2e, on stdout and nothing else.
e2e_authkey() {
  local uid
  uid="$(_e2e_headscale_user_id)"
  [ -n "$uid" ] || fail "headscale user $E2E_HEADSCALE_USER does not exist (call e2e_up first)"
  _e2e_hs preauthkeys create --user "$uid" --expiration 1h -o json | _e2e_py '
import json, sys
print(json.load(sys.stdin)["key"])
'
}

# Tailnet IPv4 of the target as registered in headscale; non-zero exit if there is none.
e2e_target_tailnet_ip() {
  local ip
  ip="$(_e2e_hs nodes list -o json | _e2e_py '
import json, sys
for n in json.load(sys.stdin) or []:
    if n.get("given_name") == "target" or n.get("name") == "target":
        print(next((a for a in n.get("ip_addresses", []) if ":" not in a), ""))
        break
')" || return 1
  [ -n "$ip" ] || return 1
  printf '%s\n' "$ip"
}

# --- keys --------------------------------------------------------------------------------------

# Ensure an ed25519 key without passphrase exists; print the private key path (host path).
e2e_keypair() {
  local name="$1"
  mkdir -p "$E2E_WORK/keys"
  if [ ! -f "$E2E_WORK/keys/$name" ] || [ ! -f "$E2E_WORK/keys/$name.pub" ]; then
    e2e_client sh -c 'mkdir -p /e2e/keys && rm -f "/e2e/keys/$1" "/e2e/keys/$1.pub" && ssh-keygen -q -t ed25519 -N "" -C "$1" -f "/e2e/keys/$1" && chmod a+r "/e2e/keys/$1.pub"' _ "$name" ||
      fail "ssh-keygen failed for $name"
  fi
  printf '%s\n' "$E2E_WORK/keys/$name"
}

# Append a public key to a user's authorized_keys on the target (a provider-injected key).
e2e_install_bootstrap_key() {
  local user="$1" pubfile="$2"
  [ -f "$pubfile" ] || fail "no such public key file: $pubfile"
  e2e_target sh -ec '
    home="$(getent passwd "$1" | cut -d: -f6)"
    [ -n "$home" ] || { echo "no such user: $1" >&2; exit 1; }
    group="$(id -gn "$1")"
    install -d -m 0700 -o "$1" -g "$group" "$home/.ssh"
    cat >> "$home/.ssh/authorized_keys"
    chmod 0600 "$home/.ssh/authorized_keys"
    chown "$1:$group" "$home/.ssh/authorized_keys"
  ' _ "$user" <"$pubfile"
}

# --- assertions --------------------------------------------------------------------------------

assert_public_ssh_password_works() {
  local out
  out="$(_e2e_public_ssh_password true 2>&1)" ||
    fail "public ssh with root password failed: $out"
}

# Exit code 3 from the probe means "could not connect"; anything else is a harness problem.
assert_public_ssh_closed() {
  local rc=0
  e2e_client_can_connect "$E2E_PUBLIC_IP" 22 5 || rc=$?
  case "$rc" in
    3) return 0 ;;
    0) fail "public ssh ($E2E_PUBLIC_IP:22) still accepts connections" ;;
    *) fail "closed-port probe itself failed (exit $rc)" ;;
  esac
}

# Fresh connection over the tailnet, key only. key is the host path printed by e2e_keypair.
assert_tailnet_ssh_works() {
  local user="$1" key="$2" ip out
  ip="$(e2e_target_tailnet_ip)" || fail "target is not on the tailnet"
  out="$(e2e_client sh -c '
    install -m 0600 "$1" /tmp/id && exec ssh -i /tmp/id -o BatchMode=yes -o IdentitiesOnly=yes \
      -o PasswordAuthentication=no -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o ControlPath=none -o ConnectTimeout=10 "$2@$3" true
  ' _ "$(_e2e_client_path "$key")" "$user" "$ip" 2>&1)" ||
    fail "ssh over the tailnet as $user@$ip failed: $out"
}
