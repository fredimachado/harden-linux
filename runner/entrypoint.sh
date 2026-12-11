#!/usr/bin/env bash
# harden-entrypoint: all launcher logic. Runs inside the runner image; harden.sh and harden.ps1
# only start the container. Every refusal exits non-zero (64) before any connection is made.
#
#   harden-entrypoint [<host>] [--password] [--first-run] [--tailnet-address IP] [-- <extra ansible-playbook args>]
#
# The host is a name from the inventory. Without one: the only host of the inventory is used; with no
# inventory file at all, on a terminal, a guided setup asks a few questions, writes the inventory and
# goes straight into the first run (harden-setup does the asking); anywhere else it is a refusal.
#
# First contact, for a first run: --password, or the key mounted as /keys/bootstrap (the ssh-agent's
# keys are offered to the server), or, on a terminal and when neither was given, a question.
# --first-run forces the first-run path (stage 1) even when the known tailnet address answers.
#
# Secrets of a first run (environment variable, else a silent prompt on a terminal):
#   HARDEN_SSH_PASSWORD     password for the bootstrap user (--password)
#   TS_AUTHKEY              Tailscale auth key; empty is fine when the server is already on the tailnet
#   HARDEN_ADMIN_PASSWORD   console (break-glass) password of the admin account; empty = leave it alone
# Every run, when the host has admin_passwordless_sudo: false (given anyway, it is used anyway):
#   HARDEN_SUDO_PASSWORD    the admin's password, for sudo in stages 2 and 3; on a first run the console
#                           password above is used when this is not set
# Every run, when secrets.yml (HARDEN_SECRETS, relative to the repository) exists:
#   HARDEN_VAULT_PASSWORD   password of the file when it is encrypted with ansible-vault
# The auth key and the password's SHA-512 hash reach Ansible as plain variables through one 0600 vars
# file on the tmpfs; the clear-text console password does only as the sudo password, through another. The vault password reaches Ansible through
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
usage="usage: harden.sh [<host>] [--password | --key PATH] [--admin-key PATH] [--first-run] [--tailnet-address IP] [-- <ansible-playbook args>]"
# harden-setup: the interview, the login question and the port probe (runner/setup.py).
setup_helper() { python3 -I /usr/local/bin/harden-setup "$@"; }

# --- the facts of this run -----------------------------------------------------------------------
# However they were obtained (arguments, inventory, interview), these are what the rest needs.
host=""          # inventory host name
first_contact="" # password | key | "" (not known yet). key = whatever the ssh-agent holds.
force_first=0    # 1 = --first-run
tailnet_flag="" extra=()
inventory_rel="${HARDEN_INVENTORY:-inventory/hosts.yml}"
inventory="/work/$inventory_rel"
state_rel="${HARDEN_STATE_DIR:-.state}"
state="/work/$state_rel"

# --- arguments ---------------------------------------------------------------------------------
password_flag=0
while [ $# -gt 0 ]; do
  case "$1" in
    --password) password_flag=1 ;;
    --first-run) force_first=1 ;;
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
case "$tailnet_flag" in
  "" | [0-9]*.[0-9]*.[0-9]*.[0-9]*) ;;
  *) die "--tailnet-address must be an IPv4 address, got: $tailnet_flag" ;;
esac

# --- which host: refusals that need no secret, before any passphrase is asked --------------------
want_interview=0
guided_hint="Run the launcher from a terminal without arguments for a guided setup, or copy inventory/hosts.example.yml to inventory/hosts.yml and edit it."
if [ -n "$host" ]; then
  [ -f "$inventory" ] ||
    die "inventory file $inventory_rel not found. Copy inventory/hosts.example.yml to inventory/hosts.yml and edit it.
Or run the launcher from a terminal without a host for a guided setup that writes it for you."
  inv_out="$(ansible-inventory -i "$inventory" --host "$host" 2>&1)" ||
    die "host '$host' is not in the inventory $inventory_rel (or the file cannot be read):
$inv_out"
elif [ ! -f "$inventory" ]; then
  [ -t 0 ] || die "no host given and no inventory file ($inventory_rel). $guided_hint"
  [ -f /keys/admin ] ||
    die "the guided setup installs your SSH public key on the server, and no admin key was found. Create one (ssh-keygen -t ed25519) or pass --admin-key PATH."
  want_interview=1
else
  inv_json="$(ansible-inventory -i "$inventory" --list 2>/dev/null)" ||
    die "the inventory $inventory_rel cannot be read:
$(ansible-inventory -i "$inventory" --list 2>&1 || true)"
  inv_hosts="$(python3 -I -c '
import json, sys
data = json.load(sys.stdin)
names = set(data.get("_meta", {}).get("hostvars", {}))
for group in data.values():
    if isinstance(group, dict):
        names.update(group.get("hosts", []))
print("\n".join(sorted(names)))
' <<<"$inv_json")"
  case "$inv_hosts" in
    "") die "no host given, and the inventory $inventory_rel has no hosts. $usage" ;;
    *$'\n'*) die "no host given, and the inventory $inventory_rel has several hosts:
$(sed 's/^/  /' <<<"$inv_hosts")
$usage" ;;
  esac
  host="$inv_hosts"
  info "using $host, the only host in $inventory_rel"
fi

# First contact, where it is already known: one variable, set here and nowhere else.
[ "$password_flag" = 0 ] || first_contact=password
if [ -e /keys/bootstrap ]; then
  [ -z "$first_contact" ] || die "--password and --key are two ways of making first contact; give one of them"
  first_contact=key
fi

# --- secrets: tmpfs only, removed on exit ------------------------------------------------------
[ -d /dev/shm ] || die "/dev/shm is not available; refusing to handle secrets without a tmpfs"
secrets="$(mktemp -d /dev/shm/harden.XXXXXX)"
chmod 0700 "$secrets"
created=() # topmost paths this run may have created (set before they are): handed back in cleanup
claim() {
  local top="$1"
  while [ ! -e "$(dirname "$top")" ]; do top="$(dirname "$top")"; done # mkdir -p may create parents
  created+=("$top")
}
cleanup() {
  [ -z "${SSH_AGENT_PID:-}" ] || kill "$SSH_AGENT_PID" 2>/dev/null || true
  rm -rf "$secrets"
  # The container runs as root; on a Linux host that would leave root-owned files in the user's
  # checkout. The inventory file the guided setup wrote and everything under the state directory go to
  # the owner of /work. On Docker Desktop (Windows and macOS mounts) the chown has no effect.
  local path
  for path in ${created[@]+"${created[@]}"}; do
    chown -R --reference=/work "$path" 2>/dev/null || true
  done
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
admin_public_key="" # the public half of /keys/admin, as the agent lists it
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
  # The admin key is loaded last, so it is the agent's last entry (the only one when it is the
  # bootstrap key too). No second passphrase prompt: the agent already holds it.
  [ "$name" != admin ] || admin_public_key="$(ssh-add -L | tail -n 1)"
done

# --- the guided setup: asks for the facts of one server, writes the inventory --------------------
run_interview() {
  [ -n "$admin_public_key" ] || die "no admin public key could be read from the ssh-agent"
  local result login=()
  [ -z "$first_contact" ] || login=(--login "$first_contact")
  claim "$inventory"
  result="$(setup_helper interview --inventory "$inventory" --label "$inventory_rel" \
    --admin-public-key "$admin_public_key" ${login[@]+"${login[@]}"})" || exit $?
  read -r host first_contact <<<"$result"
}
[ "$want_interview" = 0 ] || run_interview

# --- the host's settings the launcher itself needs ------------------------------------------------
# From the inventory and the repository's group_vars (--playbook-dir), as the playbook will see them.
read -r admin_name passwordless_sudo < <(
  ansible-inventory -i "$inventory" --playbook-dir /work --host "$host" 2>/dev/null | python3 -I -c '
import json, sys
hostvars = json.load(sys.stdin)
value = hostvars.get("admin_passwordless_sudo", True)
on = value if isinstance(value, bool) else str(value).strip().lower() in ("true", "yes", "on", "1")
print(hostvars.get("admin_username") or "the admin", "true" if on else "false")
'
) || die "cannot read the settings of $host from $inventory_rel"

# --- first run or later run --------------------------------------------------------------------
tailnet_address="$tailnet_flag"
if [ -z "$tailnet_address" ] && [ -f "$state/$host.json" ]; then
  tailnet_address="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get("tailnet_ipv4", ""))' "$state/$host.json")" ||
    die "cannot read the state file $state_rel/$host.json"
fi

# Up to 3 attempts, 5 s each, 2 s apart: the first packets on a cold tailnet path can be lost.
tcp22_answers() { setup_helper probe "$1"; }

mode=first
if [ "$force_first" = 1 ]; then
  : # --first-run: stage 1 whatever the tailnet address does
elif [ -n "$tailnet_address" ] && tcp22_answers "$tailnet_address"; then
  mode=later
fi

if [ "$mode" = later ]; then
  info "later run: $host answers on the tailnet at $tailnet_address, skipping stage 1"
  args+=(--skip-tags stage1)
else
  if [ -z "$first_contact" ]; then
    if [ -n "$tailnet_address" ] && [ "$force_first" = 0 ]; then
      die "$host is expected on the tailnet at $tailnet_address, but that address does not answer on port 22.
Likely causes: this machine is not on the tailnet; the tailnet's access rules do not let it reach the server;
the server is down. Fix that, or give --password or --key to run stage 1 again over the public address."
    elif [ -t 0 ]; then
      first_contact="$(setup_helper login)" || exit $?
    elif [ "$force_first" = 1 ]; then
      die "first run needs --password or --key (--first-run runs stage 1 again over the public address)."
    else
      die "first run needs --password or --key (the server is not on the tailnet yet)."
    fi
  fi
  if [ "$force_first" = 1 ]; then
    info "first run (forced by --first-run): connecting to $host over its public address"
  else
    info "first run: connecting to $host over its public address"
  fi
  if [ "$first_contact" = password ]; then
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
    cat >&2 <<'EOF'

The server joins your tailnet with a Tailscale auth key. Create one at
https://login.tailscale.com/admin/settings/keys (Generate auth key; one-time is enough).
This machine must be on the same tailnet, or the launcher cannot reach the server afterwards.
EOF
    read -rsp "Tailscale auth key (leave empty if the server is already on the tailnet): " auth_key
    echo >&2
  fi
  admin_password="${HARDEN_ADMIN_PASSWORD:-}"
  if [ -z "$admin_password" ] && [ -t 0 ]; then
    cat >&2 <<'EOF'

The admin account can have a console password: the fallback login at your provider's web console
once SSH is reachable over the tailnet only.
EOF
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
  first_run_admin_password="$admin_password"
  unset auth_key admin_password admin_password_again admin_password_hash
fi

# --- the admin's sudo password --------------------------------------------------------------------
# Stages 2 and 3 run sudo as the admin. With admin_passwordless_sudo false that takes the admin's
# password: HARDEN_SUDO_PASSWORD, else the console password typed for this first run, else a prompt.
# Given while sudo is passwordless (to switch a server back to passwordless sudo), it is used too.
sudo_password="${HARDEN_SUDO_PASSWORD:-}"
if [ -z "$sudo_password" ] && [ "$passwordless_sudo" = false ]; then
  if [ -n "${first_run_admin_password:-}" ]; then
    sudo_password="$first_run_admin_password"
  elif [ -t 0 ]; then
    read -rsp "Sudo password of $admin_name on $host: " sudo_password
    echo >&2
  else
    die "$host has admin_passwordless_sudo: false, so sudo needs the password of $admin_name: set HARDEN_SUDO_PASSWORD, or run the launcher from a terminal so it can ask."
  fi
  [ -n "$sudo_password" ] || die "$host has admin_passwordless_sudo: false, and the password of $admin_name is empty."
fi
if [ -n "$sudo_password" ]; then
  (umask 077 && python3 -I -c 'import json, sys; print(json.dumps({"admin_sudo_password": sys.argv[1]}))' \
    "$sudo_password" >"$secrets/sudo-vars.json")
  args+=(-e "@$secrets/sudo-vars.json")
fi
unset sudo_password first_run_admin_password

# Nothing below needs the environment's secrets, and Ansible's children should not inherit them.
unset TS_AUTHKEY HARDEN_ADMIN_PASSWORD HARDEN_SSH_PASSWORD HARDEN_VAULT_PASSWORD HARDEN_SUDO_PASSWORD

# --- run ---------------------------------------------------------------------------------------
claim "$state"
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
