#!/usr/bin/env bash
# harden-entrypoint: all launcher logic. Runs inside the runner image; harden.sh and harden.ps1
# only start the container. Every refusal exits non-zero (64) before any connection is made.
#
#   harden-entrypoint <host> [--password] [--tailnet-address IP] [-- <extra ansible-playbook args>]
#
# Secrets of a first run (environment variable, else a silent prompt on a terminal):
#   HARDEN_SSH_PASSWORD     password for the bootstrap user (--password)
#   TS_AUTHKEY              Tailscale auth key; empty is fine when the server is already on the tailnet
#   HARDEN_ADMIN_PASSWORD   console (break-glass) password of the admin account; empty = leave it alone
# Every run, when secrets.yml (HARDEN_SECRETS, relative to the repository) exists:
#   HARDEN_VAULT_PASSWORD   password of the file when it is encrypted with ansible-vault
# The auth key and the password's SHA-512 hash reach Ansible as plain variables through one 0600 vars
# file on the tmpfs; the clear-text password never does. The vault password reaches Ansible through
# a 0600 password file on the same tmpfs.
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
state_top="" # the topmost state directory this run may have created (set before the mkdir below)
cleanup() {
  [ -z "${SSH_AGENT_PID:-}" ] || kill "$SSH_AGENT_PID" 2>/dev/null || true
  rm -rf "$secrets"
  # The container runs as root; on a Linux host that would leave root-owned files in the user's
  # checkout. Everything under the state directory goes to the owner of /work. On Docker Desktop
  # (Windows and macOS mounts) the chown has no effect.
  [ -z "$state_top" ] || chown -R --reference=/work "$state_top" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- the optional vault file --------------------------------------------------------------------
# secrets.yml holds plain variables for the roles (the CrowdSec Telegram and Discord secrets). It is
# read on every run, since stage 2 runs on every run. Encrypted with ansible-vault or not, it is passed
# as -e @file; an encrypted one needs its password, asked for like the other secrets.
args=()
secrets_rel="${HARDEN_SECRETS:-secrets.yml}"
secrets_file="/work/$secrets_rel"
if [ -f "$secrets_file" ]; then
  args+=(-e "@$secrets_file")
  IFS= read -r first_line <"$secrets_file" || true
  case "$first_line" in
    '$ANSIBLE_VAULT'*)
      vault_password="${HARDEN_VAULT_PASSWORD:-}"
      if [ -z "$vault_password" ]; then
        [ -t 0 ] || die "$secrets_rel is encrypted: set HARDEN_VAULT_PASSWORD, or run the launcher from a terminal so it can ask."
        read -rsp "Vault password for $secrets_rel: " vault_password
        echo >&2
      fi
      [ -n "$vault_password" ] || die "the vault password is empty"
      (umask 077 && printf '%s' "$vault_password" >"$secrets/vault-password")
      unset vault_password
      args+=(--vault-password-file "$secrets/vault-password")
      ;;
  esac
fi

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

# Up to 3 attempts, 5 s each, 2 s apart: the first packets on a cold tailnet path can be lost.
tcp22_answers() {
  python3 -I -c '
import socket, sys, time
for attempt in range(3):
    try:
        socket.create_connection((sys.argv[1], 22), timeout=5).close()
        sys.exit(0)
    except OSError:
        time.sleep(2)
sys.exit(1)
' "$1"
}

mode=first
if [ -n "$tailnet_address" ] && tcp22_answers "$tailnet_address"; then
  mode=later
fi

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

  # Tailscale auth key and admin console password. Both may be empty.
  auth_key="${TS_AUTHKEY:-}"
  if [ -z "$auth_key" ] && [ -t 0 ]; then
    read -rsp "Tailscale auth key (leave empty if the server is already on the tailnet): " auth_key
    echo >&2
  fi
  admin_password="${HARDEN_ADMIN_PASSWORD:-}"
  if [ -z "$admin_password" ] && [ -t 0 ]; then
    read -rsp "Console password for the admin account (leave empty to keep what it has): " admin_password
    echo >&2
    if [ -n "$admin_password" ]; then
      read -rsp "Same password again: " admin_password_again
      echo >&2
      [ "$admin_password" = "$admin_password_again" ] || die "the two passwords differ"
    fi
  fi
  admin_password_hash=""
  if [ -n "$admin_password" ]; then
    admin_password_hash="$(printf '%s' "$admin_password" | openssl passwd -6 -stdin)" ||
      die "could not hash the admin password"
  fi
  # Keys are present only when non-empty.
  (umask 077 && python3 -I -c '
import json, sys
vars_ = {"tailscale_auth_key": sys.argv[1], "admin_password_hash": sys.argv[2]}
print(json.dumps({k: v for k, v in vars_.items() if v}))
' "$auth_key" "$admin_password_hash" >"$secrets/secret-vars.json")
  args+=(-e "@$secrets/secret-vars.json")
  unset auth_key admin_password admin_password_again admin_password_hash
fi

# Nothing below needs the environment's secrets, and Ansible's children should not inherit them.
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD HARDEN_SSH_PASSWORD HARDEN_VAULT_PASSWORD

# --- run ---------------------------------------------------------------------------------------
state_top="$state"
while [ ! -e "$(dirname "$state_top")" ]; do state_top="$(dirname "$state_top")"; done # mkdir -p may create parents
mkdir -p "$state"
# Host keys live in the state dir. Fresh connections (no ControlMaster) are ansible.cfg's ssh_args;
# Ansible appends these to them.
export ANSIBLE_SSH_COMMON_ARGS="-o UserKnownHostsFile=$state/known_hosts -o StrictHostKeyChecking=accept-new"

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
