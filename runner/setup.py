#!/usr/bin/env python3
"""harden-setup: the interactive half of the launcher (installed in the runner image).

Called by harden-entrypoint; prompts go to stderr, answers come from stdin, and the only thing on
stdout is the result the entrypoint reads. Exit status: 0 done, 1 negative answer to a probe,
64 the user refused or the input ended (the entrypoint's usual "refused" status).

  harden-setup probe HOST [ATTEMPTS]        0 when HOST answers on tcp/22 (default 3 attempts, 5 s each, 2 s apart)
  harden-setup login                        asks how the user logs in today; prints "password" or "key"
  harden-setup interview --inventory FILE --admin-public-key LINE [--login password|key] [--label TEXT]
                                            asks for the facts of one server, writes FILE (never over an
                                            existing one) and prints "<host name> <password|key>"

The rules for the values are the ones roles/preflight/tasks/validate.yml enforces; the inventory is
written in the shape of inventory/hosts.example.yml.
"""

import argparse
import json
import os
import re
import socket
import subprocess
import sys
import time

REFUSED = 64

# --- the rules of roles/preflight (keep in step with validate.yml) -----------------------------
ADMIN_USERNAME = re.compile(r"[a-z_][a-z0-9_-]{0,31}")
PUBLIC_KEY = re.compile(
    r"(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com"
    r"|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]{50,}={0,3}( [^\r\n]*)?"
)
PORT = re.compile(r"([0-9]{1,5})(?:/(tcp|udp))?", re.IGNORECASE)
# What the guided setup adds: an inventory host name (it is also the Tailscale host name and the
# state file name).
HOST_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]*")


class Refused(Exception):
    """The setup cannot go on; the message says why."""


def say(text=""):
    print(text, file=sys.stderr, flush=True)


# --- the probe ---------------------------------------------------------------------------------
def tcp22_answers(host, attempts=3, timeout=5, pause=2):
    """True when host accepts a TCP connection on port 22 within `attempts` tries."""
    for attempt in range(attempts):
        try:
            socket.create_connection((host, 22), timeout=timeout).close()
            return True
        except OSError:
            if attempt + 1 < attempts:
                time.sleep(pause)
    return False


# --- asking ------------------------------------------------------------------------------------
def ask(label, check, default=None, show_default=True):
    """Ask until check(answer) returns a value; check raises ValueError(message) for a bad answer."""
    while True:
        sys.stderr.write(f"{label}{f' [{default}]' if default and show_default else ''}: ")
        sys.stderr.flush()
        line = sys.stdin.readline()
        if not line:
            raise Refused("the input ended before the answers were complete")
        answer = line.strip() or (default or "")
        try:
            return check(answer)
        except ValueError as error:
            say(f"  {error}")


def confirm(label, default_yes=False):
    def check(answer):
        word = answer.lower()
        if word in ("y", "yes"):
            return True
        if word in ("n", "no"):
            return False
        raise ValueError("please answer y or n")

    hint = "Y/n" if default_yes else "y/N"
    return ask(f"{label} [{hint}]", check, default="y" if default_yes else "n", show_default=False)


def agent_keys():
    """The public keys the ssh-agent holds (empty when there is no agent or it is empty)."""
    try:
        done = subprocess.run(["ssh-add", "-L"], capture_output=True, text=True)
    except OSError:
        return []
    return done.stdout.splitlines() if done.returncode == 0 else []


def ask_login(question, default=None):
    """'password' or 'key'. 'key' needs a key in the agent; the user is told when there is none."""

    def check(answer):
        if answer in ("1", "password"):
            return "password"
        if answer in ("2", "key"):
            if not agent_keys():
                raise ValueError(
                    "no SSH key is loaded: give the launcher --key PATH (or --admin-key PATH), or choose 1"
                )
            return "key"
        raise ValueError("please answer 1 or 2")

    return ask(question, check, default=default)


# --- the values --------------------------------------------------------------------------------
def check_address(answer):
    if not answer:
        raise ValueError("an address is required")
    if re.search(r"\s", answer) or answer.startswith("-"):
        raise ValueError("an address has no spaces and does not start with '-'")
    return answer


def check_host_name(answer):
    if not HOST_NAME.fullmatch(answer):
        raise ValueError("use letters, digits, '-' and '_', starting with a letter or digit")
    return answer


def check_login_user(answer):
    if not answer or re.search(r"\s", answer) or answer.startswith("-"):
        raise ValueError("a user name has no spaces and does not start with '-'")
    return answer


def check_admin_username(answer):
    if answer == "root":
        raise ValueError("the admin account must not be root")
    if not ADMIN_USERNAME.fullmatch(answer):
        raise ValueError("lowercase letters, digits, '_' and '-', at most 32, not starting with a digit")
    return answer


def check_ports(answer):
    """'80, 443/tcp 53/udp' -> ['80/tcp', '443/tcp', '53/udp'] (the form public_ports takes)."""
    ports = []
    for word in re.split(r"[,\s]+", answer.strip()):
        if not word:
            continue
        match = PORT.fullmatch(word)
        if not match or not 1 <= int(match.group(1)) <= 65535:
            raise ValueError(f"'{word}' is not a port: use 443, 443/tcp or 53/udp (1-65535)")
        entry = f"{int(match.group(1))}/{(match.group(2) or 'tcp').lower()}"
        if entry not in ports:
            ports.append(entry)
    return ports


def shorten_key(line):
    kind, body, *comment = line.split(None, 2)
    return " ".join([kind, f"{body[:10]}...{body[-8:]}", *comment])


# --- the inventory -----------------------------------------------------------------------------
def inventory_text(name, address, user, admin, key, ports):
    q = json.dumps  # a JSON string is a valid, safely quoted YAML scalar
    return f"""---
# Written by the guided setup. The host name below is what you pass to the launcher (it can be left
# out while this is the only host).
all:
  hosts:
    {name}:
      # Address of the server on the public internet, used for the first run only.
      public_address: {q(address)}
      # Account for the first contact: root, or a sudo-capable user such as "ubuntu".
      bootstrap_user: {q(user)}
      # Admin account that is created and used from then on. Not "root".
      admin_username: {q(admin)}
      # Public key of that admin (the private half is --admin-key, default ~/.ssh/id_ed25519).
      admin_ssh_public_key: {q(key)}
      # Ports left open to the public after the lockdown, e.g. ["80/tcp", "443/tcp"]. Empty = nothing public.
      public_ports: {q(ports)}
"""


def write_inventory(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    try:
        with open(path, "x", encoding="utf-8") as handle:  # "x": never over an existing file
            handle.write(text)
    except FileExistsError:
        raise Refused(f"{path} already exists; nothing was written")


# --- the interview -----------------------------------------------------------------------------
def interview(args):
    if not PUBLIC_KEY.fullmatch(args.admin_public_key):
        raise Refused(
            "the admin key in the ssh-agent is not one the playbook accepts (ed25519, rsa, ecdsa or a "
            "security-key type). Create one with ssh-keygen -t ed25519, or pass --admin-key"
        )
    say("Guided setup: a few questions, then the first run starts. Nothing is written until you confirm.")
    say()
    while True:
        address = ask("Server address (public IP or host name)", check_address)
        say(f"  checking that {address} answers on port 22 ...")
        if tcp22_answers(address, attempts=1):
            break
        say(f"  {address} does not answer on port 22 (SSH).")
        if confirm("Use it anyway?"):
            break
    name = ask("Name for this server", check_host_name, default="server1")
    user = ask("User to log in as now", check_login_user, default="root")
    login = args.login
    if login:
        say(f"Logging in with {'a password' if login == 'password' else 'your SSH key'} (given on the command line).")
    else:
        login = ask_login("Log in with  1) password  2) your SSH key", default="1")
    admin = ask("Admin account to create", check_admin_username, default="deploy")
    key = args.admin_public_key
    say(f"Admin SSH key to install for {admin}: {shorten_key(key)}")
    ports = ask("Ports to keep open to the public, e.g. 80,443 (empty = none)", check_ports)

    say()
    say("Summary")
    say(f"  server        {address} (called {name})")
    say(f"  first login   {user}, {'with a password' if login == 'password' else 'with your SSH key'}")
    say(f"  admin         {admin}, key {shorten_key(key)}")
    say(f"  public ports  {', '.join(ports) or 'none'}")
    say(f"  inventory     {args.label or args.inventory} (will be created)")
    say()
    say("At the end of the run public SSH is closed: from then on the server is reached over the")
    say("tailnet only. Keep your provider's console at hand as the fallback.")
    if not confirm("Save and start?"):
        raise Refused("stopped at your request; nothing was written")

    write_inventory(args.inventory, inventory_text(name, address, user, admin, key, ports))
    say(f"Wrote {args.label or args.inventory}.")
    return f"{name} {login}"


def main(argv):
    parser = argparse.ArgumentParser(prog="harden-setup")
    commands = parser.add_subparsers(dest="command", required=True)
    probe = commands.add_parser("probe")
    probe.add_argument("host")
    probe.add_argument("attempts", nargs="?", type=int, default=3)
    commands.add_parser("login")
    iv = commands.add_parser("interview")
    iv.add_argument("--inventory", required=True)
    iv.add_argument("--admin-public-key", required=True)
    iv.add_argument("--login", choices=("password", "key"))
    iv.add_argument("--label")
    args = parser.parse_args(argv)

    try:
        if args.command == "probe":
            return 0 if tcp22_answers(args.host, attempts=args.attempts) else 1
        if args.command == "login":
            print(ask_login("How do you log in to the server today?  1) password  2) SSH key", None))
        else:
            print(interview(args))
        return 0
    except Refused as why:
        say(f"harden: {why}")
        return REFUSED
    except KeyboardInterrupt:
        say()
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
