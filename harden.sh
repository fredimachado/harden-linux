#!/usr/bin/env bash
# Thin launcher: builds the runner image and runs runner/entrypoint.sh in it. All logic lives there.
#   ./harden.sh [<host>] [--password | --key PATH] [--admin-key PATH] [--first-run] [--tailnet-address IP] [-- <ansible-playbook args>]
# Without a host: the only host of the inventory, or, with no inventory file yet, a guided setup.
set -e
export MSYS_NO_PATHCONV=1 # Git Bash on Windows: never rewrite the paths handed to docker

die() { echo "harden.sh: $*" >&2; exit 1; }
# Docker-friendly absolute path of an existing file (C:/... under Git Bash, unchanged elsewhere).
native_file() { printf '%s/%s' "$(cd "$(dirname "$1")" && { pwd -W 2>/dev/null || pwd; })" "$(basename "$1")"; }

repo="$(cd "$(dirname "$0")" && { pwd -W 2>/dev/null || pwd; })"
host="" key="" admin_key="" entry=()
while [ $# -gt 0 ]; do
  case "$1" in
    --key) [ $# -ge 2 ] || die "--key needs a path"; key="$2"; shift ;;
    --admin-key) [ $# -ge 2 ] || die "--admin-key needs a path"; admin_key="$2"; shift ;;
    --password) entry+=(--password) ;;
    --first-run) entry+=(--first-run) ;;
    --tailnet-address) [ $# -ge 2 ] || die "--tailnet-address needs an address"; entry+=(--tailnet-address "$2"); shift ;;
    --) entry+=(-- "${@:2}"); break ;;
    *) if [ -z "$host" ]; then host="$1"; else entry+=("$1"); fi ;;
  esac
  shift
done

mounts=(-v "$repo:/work")
if [ -n "$key" ]; then
  [ -f "$key" ] || die "key file not found: $key"
  mounts+=(-v "$(native_file "$key"):/keys/bootstrap:ro")
  [ -n "$admin_key" ] || admin_key="$key"
fi
if [ -n "$admin_key" ]; then
  [ -f "$admin_key" ] || die "admin key file not found: $admin_key"
else
  # The admin key defaults to the first of the usual ones that exists.
  for candidate in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [ -f "$candidate" ]; then admin_key="$candidate"; break; fi
  done
  # A new user with no key at all, no inventory yet and a terminal to answer on is offered one.
  # Nothing that exists is ever overwritten.
  if [ -z "$admin_key" ] && [ -t 0 ] && [ ! -f "$repo/${HARDEN_INVENTORY:-inventory/hosts.yml}" ] &&
    [ ! -e "$HOME/.ssh/id_ed25519" ] && [ ! -e "$HOME/.ssh/id_ed25519.pub" ]; then
    read -r -p "No SSH key found in ~/.ssh. Create one now (ssh-keygen, ed25519)? [Y/n] " answer
    case "$answer" in
      "" | [Yy]*)
        mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
        ssh-keygen -t ed25519 -f "$HOME/.ssh/id_ed25519" || die "ssh-keygen failed"
        admin_key="$HOME/.ssh/id_ed25519"
        ;;
    esac
  fi
fi
[ -z "$admin_key" ] || mounts+=(-v "$(native_file "$admin_key"):/keys/admin:ro")

docker info >/dev/null 2>&1 || die "Docker is not running (or not installed). Start Docker and try again."
docker build -q -f "$repo/runner/Dockerfile" -t harden-linux-runner "$repo" >/dev/null

tty=-i
[ ! -t 0 ] || tty=-it
env=()
for name in TS_AUTHKEY HARDEN_SSH_PASSWORD HARDEN_ADMIN_PASSWORD HARDEN_SUDO_PASSWORD HARDEN_VAULT_PASSWORD HARDEN_INVENTORY HARDEN_STATE_DIR HARDEN_SECRETS; do
  env+=(-e "$name")
done

hostarg=()
[ -z "$host" ] || hostarg=("$host")

set +e
# shellcheck disable=SC2086 # HARDEN_DOCKER_ARGS is whitespace-split on purpose
docker run --rm $tty "${mounts[@]}" "${env[@]}" $HARDEN_DOCKER_ARGS harden-linux-runner harden-entrypoint ${hostarg[@]+"${hostarg[@]}"} ${entry[@]+"${entry[@]}"}
exit $?
