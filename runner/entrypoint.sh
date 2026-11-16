#!/usr/bin/env bash
# harden-entrypoint: all launcher logic. Runs inside the runner image; harden.sh and harden.ps1
# only start the container. Every refusal exits non-zero (64) before any connection is made.
#
#   harden-entrypoint <host> [--password] [--tailnet-address IP] [-- <extra ansible-playbook args>]
#
# Private keys arrive as /keys/bootstrap and /keys/admin (read-only mounts, optional). They are
# used only through an ssh-agent; no key path is ever handed to Ansible.
set -euo pipefail

# /work is world-writable on Windows mounts and Ansible ignores an ansible.cfg in such a directory
# unless it is named explicitly.
export ANSIBLE_CONFIG=/work/ansible.cfg

die() {
  echo "harden: $*" >&2
  exit 64
}
info() { echo "harden: $*" >&2; }

# --- arguments ---------------------------------------------------------------------------------
host="" use_password=0 tailnet_flag="" extra=()
while [ $# -gt 0 ]; do
  case "$1" in
    --password) use_password=1 ;;
    --tailnet-address)
      [ $# -ge 2 ] || die "--tailnet-address needs an address"
      tailnet_flag="$2"
      shift
      ;;
    --)
      shift
      extra=("$@")
      break
      ;;
    -*) die "unknown option: $1" ;;
    *)
      [ -z "$host" ] || die "more than one host given: $host and $1"
      host="$1"
      ;;
  esac
  shift
done
[ -n "$host" ] || die "usage: harden.sh <host> [--password | --key PATH] [--admin-key PATH] [--tailnet-address IP] [-- <ansible-playbook args>]"
case "$tailnet_flag" in
  "" | [0-9]*.[0-9]*.[0-9]*.[0-9]*) ;;
  *) die "--tailnet-address must be an IPv4 address, got: $tailnet_flag" ;;
esac

inventory_rel="${HARDEN_INVENTORY:-inventory/hosts.yml}"
inventory="/work/$inventory_rel"
state_rel="${HARDEN_STATE_DIR:-.state}"
state="/work/$state_rel"

[ -f "$inventory" ] ||
  die "inventory file $inventory_rel not found. Copy inventory/hosts.example.yml to inventory/hosts.yml and edit it."
inv_out="$(ansible-inventory -i "$inventory" --host "$host" 2>&1)" ||
  die "host '$host' is not in the inventory $inventory_rel (or the file cannot be read):
$inv_out"
if [ "$use_password" = 1 ] && [ -e /keys/bootstrap ]; then
  die "--password and --key are two ways of making first contact; give one of them"
fi

# --- secrets: tmpfs only, removed on exit ------------------------------------------------------
[ -d /dev/shm ] || die "/dev/shm is not available; refusing to handle secrets without a tmpfs"
secrets="$(mktemp -d /dev/shm/harden.XXXXXX)"
chmod 0700 "$secrets"
cleanup() {
  [ -z "${SSH_AGENT_PID:-}" ] || kill "$SSH_AGENT_PID" 2>/dev/null || true
  rm -rf "$secrets"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Keys: files from a Windows mount are world-readable and ssh refuses them, so each goes through a
# 0600 copy that exists only while ssh-add reads it.
agent_started=0
for name in bootstrap admin; do
  [ -f "/keys/$name" ] || continue
  if [ "$agent_started" = 0 ]; then
    eval "$(ssh-agent -s)" >/dev/null
    agent_started=1
  fi
  install -m 0600 "/keys/$name" "$secrets/$name"
  if [ -t 0 ]; then
    ssh-add -q "$secrets/$name" || die "could not load the $name key into the ssh-agent"
  else
    ssh-add -q "$secrets/$name" </dev/null ||
      die "could not load the $name key. If it has a passphrase, run the launcher from a terminal so it can ask."
  fi
  rm -f "$secrets/$name"
done

# --- first run or later run --------------------------------------------------------------------
tailnet_address="$tailnet_flag"
if [ -z "$tailnet_address" ] && [ -f "$state/$host.json" ]; then
  tailnet_address="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get("tailnet_ipv4", ""))' "$state/$host.json")" ||
    die "cannot read the state file $state_rel/$host.json"
fi

tcp22_answers() {
  python3 -I -c '
import socket, sys
try:
    socket.create_connection((sys.argv[1], 22), timeout=5).close()
except OSError:
    sys.exit(1)
' "$1"
}

mode=first
if [ -n "$tailnet_address" ] && tcp22_answers "$tailnet_address"; then
  mode=later
fi

args=()
if [ "$mode" = later ]; then
  info "later run: $host answers on the tailnet at $tailnet_address, skipping stage 1"
  args+=(--skip-tags stage1)
else
  if [ "$use_password" = 0 ] && [ ! -f /keys/bootstrap ]; then
    if [ -z "$tailnet_address" ]; then
      die "first run needs --password or --key (the server is not on the tailnet yet)."
    fi
    die "$host is expected on the tailnet at $tailnet_address, but that address does not answer on port 22.
Likely causes: this machine is not on the tailnet; the tailnet's access rules do not let it reach the server;
the server is down. Fix that, or give --password or --key to run stage 1 again over the public address."
  fi
  info "first run: connecting to $host over its public address"
  if [ "$use_password" = 1 ]; then
    password="${HARDEN_SSH_PASSWORD:-}"
    if [ -z "$password" ]; then
      [ -t 0 ] || die "no password: set HARDEN_SSH_PASSWORD, or run the launcher from a terminal so it can ask."
      read -rsp "SSH password for the bootstrap user of $host: " password
      echo >&2
    fi
    [ -n "$password" ] || die "the password is empty"
    (umask 077 && printf '%s' "$password" >"$secrets/ssh-password")
    unset password HARDEN_SSH_PASSWORD
    args+=(--connection-password-file "$secrets/ssh-password" --become-password-file "$secrets/ssh-password")
  fi
fi

# --- run ---------------------------------------------------------------------------------------
mkdir -p "$state"
# Fresh connections only: no ControlMaster, so a broken login can never hide behind a live session.
export ANSIBLE_SSH_ARGS="-o UserKnownHostsFile=$state/known_hosts -o StrictHostKeyChecking=accept-new -o ControlMaster=no -o ControlPath=none"

# One place that builds -e values, so paths with spaces survive.
extra_vars() { python3 -I -c 'import json, sys; print(json.dumps(dict(zip(sys.argv[1::2], sys.argv[2::2]))))' "$@"; }
if [ "$mode" = later ]; then
  args+=(-e "$(extra_vars harden_state_dir "$state" tailnet_address "$tailnet_address")")
else
  args+=(-e "$(extra_vars harden_state_dir "$state")")
fi

rc=0
ansible-playbook -i "$inventory" /work/site.yml --limit "$host" ${args[@]+"${args[@]}"} ${extra[@]+"${extra[@]}"} || rc=$?
exit "$rc"
