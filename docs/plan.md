# harden-linux: plan

Status: implemented. This document describes what the code does; the open decisions are settled below. Not yet verified on a real server: see Testing. Last updated: 2026-11-18.

## Summary

`harden-linux` hardens a fresh Linux server, normally a VPS, from your own machine with one command. It connects over SSH with a root password or a key you set up beforehand, joins the server to your Tailscale network, proves that the tailnet path works, and only then closes every public port.

It is an Ansible playbook with a launcher around it. The launcher runs Ansible inside a container, so the only requirement on your machine is Docker. It works from Windows, Linux and macOS.

The roles started from an existing, working playbook that was generalised. That playbook joins Tailscale and closes the firewall inside a single root session over the public address, so nothing proves the tailnet path before the public door closes. Fixing that is the main design change here.

## Goals

- One command from Windows, Linux or macOS, with nothing to install except Docker.
- First contact by root password or by SSH key.
- Access moves to the tailnet before anything is locked, and the lockdown is done through the tailnet.
- A failed or interrupted run never leaves the server unreachable.
- Safe to run again at any time.

## Out of scope

- Creating servers or talking to any provider's API.
- Installing application platforms, reverse proxies, tunnels or the applications themselves.
- Managing the tailnet's access rules.

## What the launcher looks like

```powershell
# Windows
.\harden.ps1 web1 -Password                # first run, root password (prompted)
.\harden.ps1 web1 -Key ~\.ssh\id_ed25519   # first run, SSH key
.\harden.ps1 web1                          # any later run, goes over the tailnet
```

```bash
# Linux and macOS
./harden.sh web1 --password
./harden.sh web1 --key ~/.ssh/id_ed25519
./harden.sh web1
```

With `--key`, that file is also the admin key unless `--admin-key` (`-AdminKey`) names another; without either, the admin key is `~/.ssh/id_ed25519`. Extra `ansible-playbook` arguments follow `--` in bash; PowerShell takes them as one string, `-AnsibleArgs '<args>'`, because a literal `--` does not survive `pwsh -File`.

`web1` is an entry in `inventory/hosts.yml` (gitignored; an example file is committed):

```yaml
all:
  hosts:
    web1:
      public_address: 203.0.113.10
      bootstrap_user: root            # or a sudo-capable user such as "ubuntu"
      admin_username: deploy
      admin_ssh_public_key: "ssh-ed25519 AAAA... you@laptop"
      public_ports: []                # e.g. ["80/tcp", "443/tcp"]; empty = nothing public
```

### Why a container

Ansible cannot run natively on Windows. The choices were WSL, a container, or rewriting the roles as shell scripts.

| Option | Verdict |
| --- | --- |
| Container with Ansible (chosen) | Same image on all three operating systems, versions pinned in the repo, nothing to install except Docker |
| WSL on Windows, native Ansible elsewhere | Three different setups to document and keep working, each with whatever Ansible version happens to be installed |
| Plain shell scripts over `ssh` | No dependencies at all, but gives up Ansible's idempotency and the roles that already work |

People who already have Ansible on Linux or macOS can still run `ansible-playbook site.yml` directly. The launcher is a convenience, not the only way in.

### How the launcher is built

Two thin wrappers and one shared entrypoint, so behaviour cannot drift between operating systems.

- `harden.ps1` and `harden.sh` (50 to 60 lines each): check Docker is running, build the image (cached unless `Dockerfile` or the pinned requirements changed), mount the repo and the key files (first-contact key and admin key), pass arguments through, run `docker run --rm -it` (`-i` without a terminal). Their own refusals exit 1.
- `runner/entrypoint.sh` (inside the container, holds all the logic): copy each mounted key to a tmpfs with mode `0600` (files mounted from Windows arrive world-readable and `ssh` refuses them), load it into an agent and delete the copy (a key is never handed to Ansible as a path; a passphrase is asked for on a terminal), prompt for anything missing, decide which stages to run, call `ansible-playbook`. Its refusals exit 64, before anything connects. On a Linux host it hands the state directory back to the checkout's owner at exit, since the container runs as root.
- Everything the launcher prompts for can come from the environment instead, so it also runs without a terminal: `TS_AUTHKEY`, `HARDEN_SSH_PASSWORD`, `HARDEN_ADMIN_PASSWORD`, `HARDEN_VAULT_PASSWORD`. `HARDEN_INVENTORY`, `HARDEN_STATE_DIR` and `HARDEN_SECRETS` move the inventory, state directory and secrets file (paths relative to the repo), and `HARDEN_DOCKER_ARGS` adds `docker run` arguments.
- `runner/Dockerfile`: slim Python base, `openssh-client`, `sshpass` (needed for password login), `openssl` (hashes the admin console password), pinned `ansible-core`, pinned collections.
- `.gitattributes` forcing LF on `*.sh`, `*.yml`, `*.j2` and `Dockerfile`. Without it a Windows checkout gives the entrypoint CRLF endings and it fails inside the container.

### Secrets

| Secret | Where it comes from | Where it goes |
| --- | --- | --- |
| Root password (password mode) | `HARDEN_SSH_PASSWORD`, or prompted by the launcher | A `0600` file on the container's tmpfs, passed to Ansible as a password file, removed at exit |
| Tailscale auth key | `TS_AUTHKEY` environment variable, or prompted on a first run (empty is fine if the server is already on the tailnet). Joining uses a key only; `tailscale_login_server` points it at a Headscale server | Passed into the container as an environment variable, then to Ansible as a variable through a `0600` file on the tmpfs; staged on the server under `/run` and deleted after the join |
| Admin console password (break-glass) | `HARDEN_ADMIN_PASSWORD`, or prompted twice on a first run; empty leaves the account alone | Only its SHA-512 hash reaches Ansible, through the same tmpfs file |
| CrowdSec Telegram and Discord secrets | Optional `secrets.yml` at the repo root (`HARDEN_SECRETS`), encrypted with ansible-vault; the vault password is `HARDEN_VAULT_PASSWORD` or prompted | Read on every run; only needed if those channels are switched on |

Nothing secret is written to disk on your machine unless you choose the vault file. The launcher reads `secrets.yml` only from the repo root: Ansible loads every file in `group_vars/all/` by itself, which would bypass the launcher's vault handling.

## The run, stage by stage

One command runs all three stages. Each stage is a play in `site.yml`, as is the gate between stages 1 and 2. A play before stage 1 checks the inventory values on your machine and never contacts the server.

### Stage 1: open the second door (over the public address)

Connects as `bootstrap_user` with a password or key. Changes nothing that could lock anyone out.

1. Check the distribution is supported (read from `/etc/os-release`, so nothing on the server has changed if it is not), then install Python if the image lacks it.
2. Create the admin user, install its public key and sudoers entry, and set its console password if one was given.
3. Install Tailscale and join the tailnet using the server's inventory name as the hostname.
4. Record the tailnet IPv4 on the server and in `.state/web1.json` on your machine (gitignored).
5. **Refuse to continue if the node key will expire** (`tailscale status --json`, `Self.KeyExpiry`). An untagged node's key expires after 180 days by default. With public SSH closed, that would leave the provider's console as the only way in. The README recommends a tagged, single-use auth key, since tagged nodes do not expire. A variable (`tailscale_allow_key_expiry`) overrides the check for people who accept the risk. Stage 2 runs the check again, so a plain rerun after a refusal cannot lock the server down behind an expiring key.

At the end of this stage the public door is still fully open, including root and password login.

### The gate

From your machine, wait for port 22 on the tailnet address, then open a new SSH session there as the admin user with the admin key. If this fails, the run stops with the public door untouched and a message naming the likely causes: your machine is not on the tailnet, the tailnet's access rules do not let it reach the server, or the new node is waiting for device approval.

### Stage 2: lock down (over the tailnet, as the admin user)

Everything here runs through the connection that will be the only way in afterwards, so the whole stage is also a soak test of that path.

1. Preconditions, checked before anything changes: the distribution is supported, the node key does not expire (the check from stage 1, since later runs skip stage 1), and the break-glass account has a console password.
2. OS baseline: package upgrade, unattended upgrades (the security archive and the vendor repositories the playbook adds), sysctl, journald, time sync, AppArmor checks. This runs before the timer is armed: a package upgrade can outlast the timer's window and locks nothing. The upgrade runs detached and is polled, so it survives `tailscaled` restarting.
3. **Arm a rollback timer.** `systemd-run --on-active=15m` schedules a script. Every run that reaches this point arms it, first run or later. On a server that has never completed a confirmed lockdown, the script disables UFW, stops the CrowdSec firewall bouncer, removes the SSH hardening drop-in and restarts sshd: the public door reopens. On a confirmed server the run first saves a snapshot of the lockdown (the sshd drop-in, `/etc/ufw`, `/etc/default/ufw` and the records of public ports, tailnet ports and Swarm peers), and the script restores it: the public door stays closed and the server stays confirmed.
4. SSH hardening: no root login, keys only, `AllowUsers` set to the admin. Validated with `sshd -t`, then a **fresh** connection is opened to prove new logins work. A session that survives the restart proves nothing.
5. UFW: allow SSH and `tailnet_ports` on `tailscale0`, allow only `public_ports`, allow the Docker Swarm ports and ESP from `swarm_peers` on `swarm_interface`, default deny incoming, and remove any legacy allow-all rule on `tailscale0` once the SSH rule is in place. Tailscale's own firewall rules are switched off (`tailscale set --netfilter-mode=off`). A fresh connection is opened again.
6. IPv6 off and auditd (toggles, on by default); fail2ban and CrowdSec (toggles, off by default: they read only sshd's log, and public SSH is closed).
7. Docker firewall rules (`DOCKER-USER`), so containers that publish ports later are not reachable from outside the server except over the tailnet.

### Stage 3: verify and confirm

1. On-host checks: services active, firewall rules as declared, SSH settings in effect, and again the break-glass account's console password.
2. Outside-in checks from your machine: port 22 on the public address no longer answers (skipped when `22/tcp` is in `public_ports`); SSH over the tailnet does.
3. Cancel the rollback timer, drop the snapshot, and write a `lockdown-confirmed` marker on the server.

If your connection is lost during stage 2 for any reason, the timer fires. A server that was never confirmed returns to its stage 1 state; a server that was already confirmed returns to the lockdown it had when the run started. The rollback undoes only the firewall and SSH changes: package upgrades, sysctl and journald settings, IPv6 and the installed optional software stay.

### Later runs

The launcher reads `.state/web1.json`. If the tailnet address answers on port 22 (three attempts, since the first packets on a cold path can be lost), it skips stage 1 and runs the gate and stages 2 and 3 as the admin user. If the state file is gone, `--tailnet-address` supplies the address.

## Repository layout

```
harden-linux/
  harden.ps1
  harden.sh
  site.yml
  ansible.cfg
  requirements.yml            # pinned collections
  runner/
    Dockerfile
    entrypoint.sh
    requirements.txt          # pinned ansible-core
  inventory/
    hosts.example.yml
  group_vars/all/
    main.yml                  # defaults; no personal values
  secrets.yml.example         # copy to secrets.yml (gitignored, read by the launcher)
  roles/
    preflight/  admin_user/  tailscale/  tailnet_gate/  rollback_timer/
    os_baseline/  ssh_hardening/  ufw/  disable_ipv6/
    fail2ban/  crowdsec/  auditd/  docker_lockdown/  verify/
  docs/
    plan.md
  tests/
    e2e/                      # Headscale + systemd containers, scenarios
    unit/                     # key-expiry decision on fixtures
  .state/                     # gitignored: tailnet IPs, known_hosts
  .gitattributes
  .gitignore
  .dockerignore
  README.md
  LICENSE                     # MIT
```

## Roles

| Role | Stage | What it does | Toggle |
| --- | --- | --- | --- |
| `preflight` | Validate, 1 and 2 | Validates the inventory values on your machine, checks the distribution (again in stage 2), installs Python if missing | Always |
| `admin_user` | 1 | Admin user, authorized key, sudoers entry, console password when one is given. Does not touch `sshd` | Always |
| `tailscale` | 1 and 2 | Installs Tailscale, joins the tailnet with an auth key and with Tailscale's own firewall rules off, records the address, checks key expiry (at the end of stage 1 and again at the start of stage 2) | Always |
| `tailnet_gate` | Gate | Proves a new SSH login over the tailnet as the admin user | Always |
| `rollback_timer` | 2 and 3 | Arms the timed rollback before every lockdown, snapshotting a confirmed server first; cancels it after verification | Always |
| `os_baseline` | 2 | Package upgrade (before the timer is armed, detached and polled), unattended upgrades for the security archive and for `os_baseline_auto_update_origins` (Tailscale and CrowdSec by default), with a reboot at `os_baseline_auto_reboot_time` when an update needs one, sysctl hardening, journald limits, an optional timezone, time sync, AppArmor checks | Always |
| `ssh_hardening` | 2 | Key-only login, no root, `AllowUsers`, connection limits, in a drop-in named `00-<prefix>-hardening.conf` so it wins over cloud-init's `50-cloud-init.conf`. sshd is restarted through a script that compares the effective configuration with the one the daemon was started with. `AllowTcpForwarding` is a variable, since `no` breaks port forwarding and remote editors | Always |
| `ufw` | 2 | Allow SSH (`22/tcp`) and `tailnet_ports` on `tailscale0`, allow `public_ports` (plus `41641/udp` for direct Tailscale connections when `tailscale_direct_connections` is on), default deny incoming; an entry on either side can name the one source it is open to. Allow the Docker Swarm ports and ESP from each of `swarm_peers` on `swarm_interface`. Rules that are no longer declared are removed on every side, using records kept on the server. Removes the legacy allow-all rule on `tailscale0` after the SSH rule is in place, and switches Tailscale's own firewall rules off on a node that still has them | Always |
| `disable_ipv6` | 2 | Turns IPv6 off in sysctl and UFW | On by default |
| `fail2ban` | 2 | `sshd` jail with UFW as the ban action; never bans the tailnet (`tailnet_cidrs`) | Off by default |
| `crowdsec` | 2 | CrowdSec from its apt repository (no `curl \| bash`), with the firewall bouncer and the SSH collection, reading sshd from journald; a `cscli` allowlist for the tailnet ranges; optional Telegram and Discord alerts | Off by default |
| `auditd` | 2 | Audit rules for identity files, privilege escalation, SSH configuration and login records | On by default |
| `docker_lockdown` | 2 | `DOCKER-USER` rules that drop new connections from every interface except the tailnet, loopback and Docker's own bridges (`docker*`, `br-*`). Valid before Docker is installed | On by default |
| `verify` | 3 | The daily check (a timer that posts failing checks and a pending reboot to the alert channels that are on), on-host checks (a pending reboot is reported as a warning, not a failure) plus the outside-in checks from your machine; also the break-glass check, which stage 2 runs before it locks anything | Always |

Every file, marker and comment the roles write on the server carries one prefix, set by `managed_prefix` (default `harden-linux`). The prefix must not change after the first run: the playbook does not adopt files written under another name, so a different prefix writes a second set beside the first.

## Design decisions worth recording

1. **The firewall trusts an interface, not an address range.** The tailnet's addresses come from `100.64.0.0/10`, which is shared carrier-grade NAT space. A rule that allows that range on any interface would also accept it on the public NIC if the provider's network uses it. Rules bind to `tailscale0` instead, in UFW and in the `DOCKER-USER` block. Ban lists (fail2ban, CrowdSec) work on source addresses, so their ignore lists use the ranges in `tailnet_cidrs`.
   **And ufw is the only firewall.** By default Tailscale adds its own chains (`ts-input`, `ts-forward`) ahead of ufw's. They accept everything on `tailscale0`, and `41641/udp` from any address, so ufw's rules would not be the whole firewall and `ufw status` would not show what is open. The node runs with `--netfilter-mode=off`, and `verify` checks the kernel's rules for those chains, not ufw's report.
2. **Break-glass has to be real.** If SSH and the tailnet both fail, the provider's console is the way back in, and it needs an account with a password. Creating the admin user does not give it one. The first run sets one from a password prompted at run time (or `HARDEN_ADMIN_PASSWORD`), and only its hash reaches Ansible; `break_glass_user: root` relies on the provider's root console login instead. Either way the account is checked in stage 2 before anything is locked, and again in `verify`.
3. **Collections are pinned and complete.** The image carries `ansible-core` only, so every collection in use is listed in `requirements.yml`, including `ansible.posix` for `authorized_key`.
4. **Roles take their inputs as plain variables.** No role reads a vault variable by name, so secrets can come from a prompt, an environment variable or a vault file.
5. **Unsupported distributions fail early.** Some tasks are distribution-specific (unattended-upgrades origins, the sshd unit layout). `preflight` stops with a clear message instead of failing halfway through.

## Testing

The cases below run in the end-to-end harness in `tests/e2e/`: local Docker containers for a simulated public network, a Headscale tailnet, a client machine ("your machine") and a fresh server with real systemd. The scenarios drive the real launcher and playbook, on Ubuntu 22.04 and 24.04 and Debian 12 and 13. The same cases are meant to be repeated on a throwaway VPS with an ephemeral Tailscale key; that has not been done.

| Case | Expected |
| --- | --- |
| Fresh Ubuntu 24.04, root password | Completes; public 22 closed; tailnet SSH works |
| Fresh Ubuntu 24.04, SSH key, non-root sudo user | Same |
| Second run straight after | Skips stage 1; no changes reported |
| Control machine blocked by tailnet access rules | Stops at the gate; public SSH still open |
| Auth key that produces an expiring node | Stops in stage 1 with the expiry message |
| Tailnet connection cut during stage 2, server never confirmed | Rollback timer fires; public SSH works again |
| Unconfirmed run on an already confirmed server | Rollback timer fires; the confirmed lockdown is restored and the public door stays closed |
| Launcher on Windows, Linux and macOS | Same result on each |

The harness covers every case but the last, plus the launcher's refusals and the optional roles. Every scenario runs the launcher through `harden.sh` by default, and through `harden.ps1` under `pwsh` with `E2E_LAUNCHER=ps1`. It cannot simulate a provider's firewall or console, a real kernel (the server shares the Docker host's kernel), Tailscale's own service, or a real internet path.

Not yet verified:

- A full run against a real VPS with the real Tailscale service.
- Console break-glass login on a real provider.
- The macOS launcher, and the launcher run from Linux or WSL against a real checkout (the state-directory ownership fix has only been exercised on a Docker volume).
- Interactive prompts on a real terminal, including the vault password prompt.
- `auditd`, the AppArmor check and the time-sync wait on a real kernel. The harness cannot run auditd and has no AppArmor.
- A full Ansible run over the path where the container reaches the tailnet through the host's Tailscale client (Docker Desktop on Windows can open port 22 that way, but a full run is untested, and so is Docker Desktop on macOS). The container's MTU is 1500 and the tailnet's is 1280, which can stall large transfers.

## Decisions that were open

These were open in the first draft. Each is settled as the default below, which the code implements.

| Decision | Settled as | Alternative not taken |
| --- | --- | --- |
| Installing Docker | Not installed. The `DOCKER-USER` firewall rules are still applied so that whatever installs Docker later is covered | Add an optional `docker` role (official apt repo, log rotation), off by default |
| Distributions | Ubuntu 22.04 and 24.04, Debian 12 and 13, each passing its part of the harness (`preflight_supported_distributions`) | Ubuntu only |
| Tailscale install | Official apt repository with its signing key | The `curl \| sh` installer |
| Break-glass account | Prompt for an admin console password on the first run; `break_glass_user: root` for root console login | Document root console login only |
| Licence | MIT | |

## Build order

1. Scaffold the repo: layout, `.gitattributes`, `.gitignore`, licence, pinned runner image.
2. Bring the roles in under `managed_prefix`, with nothing specific to any project or provider.
3. Write `preflight`, `admin_user`, `tailnet_gate` and `rollback_timer`; structure `site.yml` as a validation play, the three stage plays and the gate between stages 1 and 2.
4. Write `entrypoint.sh`, then `harden.ps1` and `harden.sh`.
5. Build `ufw` and `verify` around `public_ports`; add the outside-in checks.
6. Run the test table on Ubuntu 24.04 from Windows, in the end-to-end harness; fix what it finds.
7. Add Ubuntu 22.04 and Debian to the harness. Repeating the launcher cases from Linux and macOS, and the table on a real VPS, is still to do (see Testing).
8. Write the README: quick start, break-glass, Tailscale key advice.
