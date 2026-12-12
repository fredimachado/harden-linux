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
# Never end a pipe with an early-exiting reader: `e2e_target cmd | grep -q x` (also head, awk '...exit')
# can fail under pipefail, because grep leaves at the first match while `docker exec` is still writing
# ("write /dev/stdout: The pipe is being closed"). Capture first, then test the copy:
#   conf="$(e2e_target sshd -T)"; grep -qx 'allowtcpforwarding no' <<<"$conf" || fail ...
# The same goes for e2e_client. (A pipe inside `e2e_target sh -c '...'` is the target shell's own: fine.)
e2e_target() { docker exec -i "$_E2E_TARGET" "$@"; }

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

# Run a command "from your machine": a throwaway runner container inside tsclient's netns.
# $E2E_WORK is mounted at /e2e. stdin is passed through.
e2e_client() {
  docker run --rm -i --network "container:$_E2E_TSCLIENT" -v "$(_e2e_work_mount)" \
    "$E2E_RUNNER_IMAGE" "$@"
}

# Python TCP connect probe used by e2e_client_can_connect and e2e_network_can_connect:
# retries host:port for timeout seconds; exit 0 connected, 3 never connected.
_E2E_TCP_PROBE='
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
'

# Succeeds once host:port accepts a TCP connection from the client, retrying for timeout seconds.
# Exit 3 means "never connected"; any other non-zero exit is a harness problem.
e2e_client_can_connect() {
  local host="$1" port="$2" timeout="${3:-5}"
  e2e_client python3 -I -c "$_E2E_TCP_PROBE" "$host" "$port" "$timeout"
}

# Succeeds once host:port accepts a TCP connection from a throwaway runner on a Docker network.
# Exit 3 means "never connected"; any other non-zero exit is a harness problem.
e2e_network_can_connect() {
  local network="$1" host="$2" port="$3" timeout="${4:-5}"
  docker run --rm --network "$network" "$E2E_RUNNER_IMAGE" \
    python3 -I -c "$_E2E_TCP_PROBE" "$host" "$port" "$timeout"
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

e2e_build_runner() {
  _e2e_log "building runner image"
  (cd "$E2E_REPO" && docker build -q -f runner/Dockerfile -t "$E2E_RUNNER_IMAGE" .) >/dev/null ||
    fail "runner image build failed"
}

# Build the runner image, bring the stack up, create the headscale user, join tsclient. Idempotent.
e2e_up() {
  e2e_build_runner
  mkdir -p "$E2E_WORK"
  _e2e_log "starting stack"
  # E2E_NODE_EXPIRY=0 pins the default: a headscale left at another expiry by an earlier scenario
  # is recreated with 0 (compose notices the changed environment).
  E2E_NODE_EXPIRY=0 _e2e_compose_quiet up -d --build || fail "docker compose up failed"
  _e2e_wait_headscale
  _e2e_ensure_headscale_user
  _e2e_join_tsclient
  _e2e_wait_control_online
  _e2e_set_policy allow-all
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

# Remove every headscale node that belongs to the target, or to the host name given as $1 (a scenario
# whose inventory calls the server something else).
_e2e_delete_target_nodes() {
  local id
  for id in $(_e2e_hs nodes list -o json | _e2e_py '
import json, sys
for n in json.load(sys.stdin) or []:
    if n.get("name", "").split("-")[0] in sys.argv[1:] or n.get("given_name", "").split("-")[0] in sys.argv[1:]:
        print(n["id"])
' target "$@"); do
    _e2e_hs nodes delete --identifier "$id" --force >/dev/null
  done
}

_e2e_public_ssh_password() {
  e2e_client sshpass -p "$E2E_ROOT_PASSWORD" ssh -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o PubkeyAuthentication=no \
    -o PreferredAuthentications=password -o ConnectTimeout=5 "root@$E2E_PUBLIC_IP" "$@"
}

# Throw the server away and get a fresh one: new container (new host keys, pristine filesystem),
# node removed from headscale, launcher state wiped, sshd answering.
# Optional $1 = base image (default ubuntu:24.04); each base gets its own image tag.
e2e_reset_target() {
  local base="${1:-ubuntu:24.04}" tag
  tag="$(printf '%s' "$base" | tr -c 'A-Za-z0-9_.' '-')"
  _e2e_log "resetting target ($base)"
  _e2e_delete_target_nodes
  e2e_client rm -rf /e2e/state
  E2E_TARGET_BASE_IMAGE="$base" E2E_TARGET_TAG="$tag" \
    _e2e_compose_quiet up -d --build --force-recreate --no-deps target || fail "could not recreate target"
  local i
  for i in $(seq 1 90); do
    _e2e_public_ssh_password true >/dev/null 2>&1 && return 0
    sleep 1
  done
  fail "target sshd did not answer after reset"
}

# --- tailnet -----------------------------------------------------------------------------------

# Wait until headscale sees the tsclient ("control") node connected, e.g. after a headscale restart.
_e2e_wait_control_online() {
  local i
  for i in $(seq 1 60); do
    [ "$(_e2e_hs nodes list -o json 2>/dev/null | _e2e_py '
import json, sys
print(next((n.get("online", False) for n in json.load(sys.stdin) or [] if n.get("given_name") == "control"), False))
' 2>/dev/null)" = True ] && return 0
    sleep 1
  done
  fail "tsclient (control) did not reconnect to headscale"
}

# Load tests/e2e/headscale/policies/<name>.json as the tailnet access policy (policy.mode: database).
_e2e_set_policy() {
  _e2e_hs policy set -f "/policies/$1.json" >/dev/null || fail "could not set the $1 tailnet policy"
}

# Tailnet access rules that stop every node, the control machine included, from reaching the target.
e2e_block_control_machine() { _e2e_set_policy block-all; }

# Back to allow-all. When the target is on the tailnet, waits until the control machine reaches it again.
e2e_unblock_control_machine() {
  local ip
  _e2e_set_policy allow-all
  if ip="$(e2e_target_tailnet_ip 2>/dev/null)"; then
    e2e_client_can_connect "$ip" 22 30 || fail "control machine cannot reach $ip:22 after unblocking"
  fi
}

# Nodes registered from now on get a key that expires after <duration> (e.g. 180d); 0 = never.
# headscale reads node.expiry at start only, so this recreates the headscale container (state
# volume kept). e2e_up always puts it back to 0.
e2e_node_expiry() {
  [ $# -eq 1 ] || fail "usage: e2e_node_expiry <duration|0>"
  E2E_NODE_EXPIRY="$1" _e2e_compose_quiet up -d --no-deps headscale || fail "could not recreate headscale"
  _e2e_wait_headscale
  _e2e_wait_control_online
}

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

# Tailnet IPv4 of the control machine (tsclient), the source address of every tailnet connection.
e2e_client_tailnet_ip() { docker exec "$_E2E_TSCLIENT" tailscale ip -4; }

# Tailnet IPv4 of the target as registered in headscale; non-zero exit if there is none. The node is
# called "target" (the inventory host of e2e_write_inventory) unless E2E_NODE_NAME says otherwise.
e2e_target_tailnet_ip() {
  local ip
  ip="$(_e2e_hs nodes list -o json | _e2e_py '
import json, sys
for n in json.load(sys.stdin) or []:
    if n.get("given_name") == sys.argv[1] or n.get("name") == sys.argv[1]:
        print(next((a for a in n.get("ip_addresses", []) if ":" not in a), ""))
        break
' "${E2E_NODE_NAME:-target}")" || return 1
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

# --- the launcher ------------------------------------------------------------------------------

# Write $E2E_WORK/inventory/hosts.yml with one host, "target". key=value arguments override or add
# keys; a value starting with "[" is written as raw YAML, anything else as a quoted string.
e2e_write_inventory() {
  local admin_pub
  admin_pub="$(cat "$(e2e_keypair admin).pub")"
  mkdir -p "$E2E_WORK/inventory"
  _e2e_py '
import json, sys
vars_ = {
    "public_address": "172.31.250.10",
    "bootstrap_user": "root",
    "admin_username": "deploy",
    "admin_ssh_public_key": sys.argv[1],
    "public_ports": "[]",
    "tailscale_login_server": "http://172.31.250.2:8080",
    # The optional hardening is off unless a scenario switches it on, so the scenarios of the lockdown
    # stay fast. The container has no AppArmor and no running systemd-timesyncd, so those two
    # requirements are off here (scenario 40 says what it saw).
    "os_baseline_upgrade_packages": "false",
    "os_baseline_require_apparmor": "false",
    "os_baseline_require_time_sync": "false",
    "disable_ipv6_enabled": "false",
    "fail2ban_enabled": "false",
    "crowdsec_enabled": "false",
    "auditd_enabled": "false",
    "docker_lockdown_enabled": "false",
}
for pair in sys.argv[2:]:
    key, _, value = pair.partition("=")
    vars_[key] = value
print("all:\n  hosts:\n    target:")
for key, value in vars_.items():
    print("      %s: %s" % (key, value if value.startswith("[") else json.dumps(value)))
' "$admin_pub" "$@" >"$E2E_WORK/inventory/hosts.yml"
}

# Write $E2E_WORK/secrets.yml (the file the launcher reads through HARDEN_SECRETS): the key=value
# arguments, encrypted with ansible-vault under <password>, inside the runner image.
# usage: e2e_write_secrets_vault <password> key=value ...
e2e_write_secrets_vault() {
  local password="$1"
  shift
  mkdir -p "$E2E_WORK"
  printf '%s\n' "$password" | e2e_client sh -ec '
    umask 077
    cat >/tmp/vault-password
    python3 -I -c "import json, sys; print(json.dumps(dict(a.split(\"=\", 1) for a in sys.argv[1:])))" "$@" >/tmp/plain.yml
    ansible-vault encrypt --vault-password-file /tmp/vault-password --output /e2e/secrets.yml /tmp/plain.yml >/dev/null
  ' _ "$@" || fail "could not create the vault file"
}

# Run the installed alert script on the target with urllib.request.urlopen replaced, so nothing
# leaves the harness. send prints the request; refuse fails the way a refused post does.
# usage: e2e_run_alert <send|refuse>
e2e_run_alert() {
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
runpy.run_path(sys.argv[1], run_name="__main__")' /usr/local/sbin/harden-linux-verify-alert "$1"
}

# Docker-friendly absolute path of an existing file.
_e2e_native_file() { printf '%s/%s' "$(_e2e_native "$(dirname "$1")")" "$(basename "$1")"; }

# The arguments as one string of shell-style words (what harden.ps1's -AnsibleArgs takes): a word
# with whitespace is put in single quotes.
_e2e_ps1_words() {
  local word words=()
  for word in "$@"; do
    case "$word" in
      *[[:space:]]*) word="'$word'" ;;
    esac
    words+=("$word")
  done
  printf '%s' "${words[*]}"
}

# Run the real launcher from the repo root against the harness. Arguments are harden.sh's
# ([host] --password, --key P, --admin-key P, --first-run, --tailnet-address IP, -- extra...). The host
# is optional: it is the first argument unless that starts with "-". With E2E_LAUNCHER=ps1 the
# arguments are translated for harden.ps1 and run under pwsh instead. Output and exit status are the
# launcher's. Secrets such as HARDEN_SSH_PASSWORD come from the caller's environment.
e2e_harden() {
  local -a cmd=() host=()
  case "${1:-}" in
    "" | -*) ;;
    *) host=("$1") && shift ;;
  esac
  # Never fall back to the developer's own ~/.ssh/id_ed25519: unless a test says otherwise, the
  # admin key is the harness's.
  case " $* " in
    *" --admin-key "*) ;;
    *) set -- --admin-key "$(e2e_keypair admin)" "$@" ;;
  esac
  if [ "${E2E_LAUNCHER:-sh}" = ps1 ]; then
    cmd=(pwsh -NoProfile -File harden.ps1 ${host[@]+"${host[@]}"})
    while [ $# -gt 0 ]; do
      case "$1" in
        --password) cmd+=(-Password) ;;
        --first-run) cmd+=(-FirstRun) ;;
        --key) cmd+=(-Key "$(_e2e_native_file "$2")") && shift ;;
        --admin-key) cmd+=(-AdminKey "$(_e2e_native_file "$2")") && shift ;;
        --tailnet-address) cmd+=(-TailnetAddress "$2") && shift ;;
        # pwsh -File refuses a bare "--" ("parameter name '' is ambiguous"), and "-e" is ambiguous with
        # -ErrorAction: harden.ps1 takes the extra arguments as ONE string, -AnsibleArgs '<words>'.
        --) shift && cmd+=(-AnsibleArgs "$(_e2e_ps1_words "$@")") && break ;;
        *) cmd+=("$1") ;;
      esac
      shift
    done
  else
    cmd=(bash ./harden.sh ${host[@]+"${host[@]}"} "$@")
  fi
  # E2E_HARDEN_DOCKER_ARGS (whitespace-split, optional): extra `docker run` arguments, e.g. "--name x".
  (
    cd "$E2E_REPO" &&
      export HARDEN_INVENTORY=tests/e2e/.work/inventory/hosts.yml HARDEN_STATE_DIR=tests/e2e/.work/state \
        HARDEN_SECRETS=tests/e2e/.work/secrets.yml \
        HARDEN_DOCKER_ARGS="--network container:$_E2E_TSCLIENT ${E2E_HARDEN_DOCKER_ARGS:-}" &&
      "${cmd[@]}"
  )
}

# Stage 1 and the gate only. A complete run now locks the server down (stages 2 and 3), so scenarios
# that test stage 1, the launcher or the gate and want the public door left open run through this.
# Same arguments as e2e_harden.
e2e_harden_stage1() { e2e_harden "$@" -- --skip-tags stage2,stage3; }

# --- the launcher on a terminal ------------------------------------------------------------------

# Git Bash has no pty, so the interactive cases cannot go through harden.sh (its `docker run -it`
# needs a terminal). e2e_harden_pty makes the same `docker run` the wrapper makes (repo at /work, the
# harness admin key at /keys/admin, the secrets from the caller's environment, tsclient's network) but
# runs harden-entrypoint on a pseudo-terminal INSIDE the container, driven by a small expect-style
# Python script: it waits for each prompt text and only then types the answer. (Piping every answer in
# at once would lose input: `read -s` changes the terminal and can drop what was typed ahead.)
# The wrapper script itself is bypassed for these cases only; its own behaviour is covered through
# e2e_harden.
_E2E_PTY_DRIVER=$(
  cat <<'PY'
import os, select, signal, sys, time, pty

argv = sys.argv[1:]
cut = argv.index("--")
script = list(zip(argv[:cut:2], argv[1:cut:2]))
command = argv[cut + 1:]
prompt_timeout = float(os.environ.get("E2E_PTY_PROMPT_TIMEOUT", "120"))
total_timeout = float(os.environ.get("E2E_PTY_TIMEOUT", "1800"))

pid, fd = pty.fork()
if pid == 0:
    os.execvp(command[0], command)

pending = b""

def emit(data):
    sys.stdout.buffer.write(data.replace(b"\r\n", b"\n"))
    sys.stdout.buffer.flush()

def pump(seconds):
    """Read and show what the program prints for up to `seconds`; False when it has ended."""
    global pending
    end = time.time() + seconds
    while True:
        left = end - time.time()
        if left <= 0:
            return True
        if not select.select([fd], [], [], min(left, 1.0))[0]:
            continue
        try:
            data = os.read(fd, 4096)
        except OSError:
            return False
        if not data:
            return False
        emit(data)
        pending += data
        return True

def give_up(why, code):
    sys.stderr.write("pty: %s\n" % why)
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
    sys.exit(code)

started = last = time.time()
alive = True
while alive:
    if script and script[0][0].encode() in pending:
        prompt, answer = script.pop(0)
        pending = pending[pending.index(prompt.encode()) + len(prompt):]
        alive = pump(0.4)  # let the prompt finish and the terminal settle (noecho) before typing
        if alive:
            os.write(fd, answer.encode() + b"\n")
        last = time.time()
        continue
    alive = pump(0.2)
    now = time.time()
    if script and now - last > prompt_timeout:
        give_up("timed out waiting for the prompt %r" % script[0][0], 98)
    if now - started > total_timeout:
        give_up("the run took longer than %d s" % total_timeout, 98)

code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
if script:
    sys.stderr.write("pty: the program ended before the prompt %r\n" % script[0][0])
    sys.exit(99)
sys.exit(code)
PY
)

# _e2e_pty <docker run args> -- <prompt> <answer> ... -- <command in the container>
# One `docker run` of the runner image that runs the command on a pseudo-terminal, driven by the
# script above. Exit 98 = a prompt never came, 99 = the program ended before all answers were used.
_e2e_pty() {
  local -a dargs=() pairs=()
  while [ "${1:-}" != -- ]; do
    [ $# -gt 0 ] || fail "_e2e_pty: no -- after the docker arguments"
    dargs+=("$1")
    shift
  done
  shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do
    [ $# -ge 2 ] || fail "_e2e_pty: no answer for the prompt '$1'"
    pairs+=("$1" "$2")
    shift 2
  done
  [ "${1:-}" = -- ] || fail "_e2e_pty: the answers must be followed by --"
  shift
  docker run --rm "${dargs[@]}" -e E2E_PTY_PROMPT_TIMEOUT -e E2E_PTY_TIMEOUT \
    "$E2E_RUNNER_IMAGE" python3 -I -c "$_E2E_PTY_DRIVER" ${pairs[@]+"${pairs[@]}"} -- "$@"
}

# e2e_harden_pty <prompt-substring> <answer> ... -- <harden-entrypoint arguments>
# The arguments are the entrypoint's, not the wrapper's: [host] [--password] [--first-run]
# [--tailnet-address IP] [-- extra ansible-playbook args]. Output (what a user sees: prompts, echoed
# answers, but not the silently typed ones) and exit status are the entrypoint's.
e2e_harden_pty() {
  local -a pairs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do
    [ $# -ge 2 ] || fail "e2e_harden_pty: no answer for the prompt '$1'"
    pairs+=("$1" "$2")
    shift 2
  done
  [ "${1:-}" = -- ] || fail "e2e_harden_pty: the answers must be followed by --"
  shift
  _e2e_pty --network "container:$_E2E_TSCLIENT" \
    -v "$(_e2e_native "$E2E_REPO"):/work" \
    -v "$(_e2e_native_file "$(e2e_keypair admin)"):/keys/admin:ro" \
    -e TS_AUTHKEY -e HARDEN_SSH_PASSWORD -e HARDEN_ADMIN_PASSWORD -e HARDEN_SUDO_PASSWORD -e HARDEN_VAULT_PASSWORD \
    -e HARDEN_INVENTORY=tests/e2e/.work/inventory/hosts.yml -e HARDEN_STATE_DIR=tests/e2e/.work/state \
    -e HARDEN_SECRETS=tests/e2e/.work/secrets.yml -e ANSIBLE_NOCOLOR=1 \
    -- ${pairs[@]+"${pairs[@]}"} -- harden-entrypoint "$@"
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

# A TCP listener on the target (so "is this port publicly reachable" can be tested). Lives until the
# target is reset.
e2e_target_listen() {
  local port="$1" i
  docker exec -d "$_E2E_TARGET" python3 -I -c '
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", int(sys.argv[1])))
s.listen(16)
while True:
    s.accept()[0].close()
' "$port"
  for i in $(seq 1 20); do
    e2e_target sh -c 'ss -ltn | grep -q ":$1 "' _ "$port" && return 0
    sleep 0.5
  done
  fail "no listener came up on target port $port"
}

# From the client, to the target's public address.
assert_public_port_open() {
  e2e_client_can_connect "$E2E_PUBLIC_IP" "$1" 5 || fail "public port $1 does not accept connections"
}
assert_public_port_closed() {
  local rc=0
  e2e_client_can_connect "$E2E_PUBLIC_IP" "$1" 5 || rc=$?
  case "$rc" in
    3) return 0 ;;
    0) fail "public port $1 accepts connections" ;;
    *) fail "closed-port probe itself failed (exit $rc)" ;;
  esac
}

# From the client, to the target's tailnet address.
assert_tailnet_port_open() {
  local ip
  ip="$(e2e_target_tailnet_ip)" || fail "target is not on the tailnet"
  e2e_client_can_connect "$ip" "$1" 5 || fail "tailnet port $1 does not accept connections"
}
assert_tailnet_port_closed() {
  local ip rc=0
  ip="$(e2e_target_tailnet_ip)" || fail "target is not on the tailnet"
  e2e_client_can_connect "$ip" "$1" 5 || rc=$?
  case "$rc" in
    3) return 0 ;;
    0) fail "tailnet port $1 accepts connections" ;;
    *) fail "closed-port probe itself failed (exit $rc)" ;;
  esac
}

# Root with the password, on the public address, must be turned away (the port itself may be open).
assert_public_ssh_password_refused() {
  local out
  if out="$(_e2e_public_ssh_password true 2>&1)"; then
    fail "public ssh with root password still works"
  fi
  grep -qF 'Permission denied' <<<"$out" || fail "public ssh login failed, but not by refusal: $out"
}

# A password login attempt over the tailnet as <user>; prints ssh's output, returns its status.
e2e_tailnet_ssh_password() {
  local user="$1" password="$2" ip
  shift 2
  ip="$(e2e_target_tailnet_ip)" || return 255
  e2e_client sshpass -p "$password" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o PubkeyAuthentication=no -o PreferredAuthentications=password \
    -o ConnectTimeout=10 "$user@$ip" "$@"
}

# Run a command on the target over the tailnet, key only, on a fresh connection, as <user>.
# key is the host path printed by e2e_keypair. Prints the command's output; non-zero if ssh fails.
e2e_tailnet_ssh() {
  local user="$1" key="$2" ip
  shift 2
  ip="$(e2e_target_tailnet_ip)" || return 255
  e2e_client sh -c '
    install -m 0600 "$1" /tmp/id && key="$1" user="$2" ip="$3" && shift 3 &&
    exec ssh -i /tmp/id -o BatchMode=yes -o IdentitiesOnly=yes       -o PasswordAuthentication=no -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null       -o LogLevel=ERROR -o ControlPath=none -o ConnectTimeout=10 "$user@$ip" "$@"
  ' _ "$(_e2e_client_path "$key")" "$user" "$ip" "$@"
}

# Fresh connection over the tailnet, key only, as <user>.
assert_tailnet_ssh_works() {
  local user="$1" key="$2" out
  e2e_target_tailnet_ip >/dev/null || fail "target is not on the tailnet"
  out="$(e2e_tailnet_ssh "$user" "$key" true 2>&1)" ||
    fail "ssh over the tailnet as $user failed: $out"
}

# --- running the launcher in a scenario ---------------------------------------------------------

out="" rc=0
# harden <args...>: run the launcher, keep its output in $out and its exit status in $rc.
harden() {
  rc=0
  out="$(e2e_harden "$@" 2>&1)" || rc=$?
}
# harden_pty <prompt answer ...> -- <entrypoint args>: the same on a pseudo-terminal (see e2e_harden_pty).
harden_pty() {
  rc=0
  out="$(e2e_harden_pty "$@" 2>&1)" || rc=$?
}
# harden_stage1 <args...>: the same, for stage 1 and the gate only (see e2e_harden_stage1).
harden_stage1() {
  rc=0
  out="$(e2e_harden_stage1 "$@" 2>&1)" || rc=$?
}
refused() { # <what> <expected text>: the last run failed and said <text>
  [ "$rc" -ne 0 ] || { echo "$out"; fail "$1: expected a non-zero exit, got 0"; }
  grep -qF -- "$2" <<<"$out" || { echo "$out"; fail "$1: output lacks '$2'"; }
}
succeeded() { # <what>: the last run exited 0 and Ansible reported no failures
  [ "$rc" -eq 0 ] || { echo "$out"; fail "$1: exit $rc"; }
  grep -qF 'unreachable=0' <<<"$out" && grep -qF 'failed=0' <<<"$out" || { echo "$out"; fail "$1: no clean recap"; }
}
