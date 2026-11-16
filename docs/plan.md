# harden-linux: plan

Status: plan only. Nothing is built. Last updated: 2026-11-16.

## Summary

`harden-linux` hardens a fresh Linux server, normally a VPS, from your own machine with one command. It connects over SSH with a root password or a key you set up beforehand, joins the server to your Tailscale network, proves that the tailnet path works, and only then closes every public port.

It is an Ansible playbook with a launcher around it. The launcher runs Ansible inside a container, so the only requirement on your machine is Docker. It works from Windows, Linux and macOS.

The roles start from an existing, working playbook that is being generalised. That playbook joins Tailscale and closes the firewall inside a single root session over the public address, so nothing proves the tailnet path before the public door closes. Fixing that is the main design change here.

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

- `harden.ps1` and `harden.sh` (about 30 lines each): check Docker is running, build the image if `Dockerfile` or the pinned requirements changed, mount the repo and the key file, pass arguments through, run `docker run --rm -it`.
- `runner/entrypoint.sh` (inside the container, holds all the logic): copy the mounted key to a tmpfs with mode `0600` (files mounted from Windows arrive world-readable and `ssh` refuses them), load it into an agent if it has a passphrase, prompt for anything missing, decide which stages to run, call `ansible-playbook`.
- `runner/Dockerfile`: slim Python base, `openssh-client`, `sshpass` (needed for password login), pinned `ansible-core`, pinned collections.
- `.gitattributes` forcing LF on `*.sh`, `*.yml`, `*.j2` and `Dockerfile`. Without it a Windows checkout gives the entrypoint CRLF endings and it fails inside the container.

### Secrets

| Secret | Where it comes from | Where it goes |
| --- | --- | --- |
| Root password (password mode) | Prompted by Ansible (`--ask-pass`) | Memory only |
| Tailscale auth key | `TS_AUTHKEY` environment variable, or prompted when the server is not on the tailnet yet | Passed into the container as an environment variable; staged on the server under `/run` and deleted after the join |
| CrowdSec Telegram and Discord secrets | Optional `secrets.yml`, encrypted with ansible-vault | Only needed if those channels are switched on |

Nothing secret is written to disk on your machine unless you choose the vault file.

## The run, stage by stage

One command runs all three stages. Each stage is a play in `site.yml`.

### Stage 1: open the second door (over the public address)

Connects as `bootstrap_user` with a password or key. Changes nothing that could lock anyone out.

1. Install Python if the image lacks it, then check the distribution is supported.
2. Create the admin user, install its public key and sudoers entry.
3. Install Tailscale and join the tailnet using the server's inventory name as the hostname.
4. Record the tailnet IPv4 on the server and in `.state/web1.json` on your machine (gitignored).
5. **Refuse to continue if the node key will expire** (`tailscale status --json`, `Self.KeyExpiry`). An untagged node's key expires after 180 days by default. With public SSH closed, that would leave the provider's console as the only way in. The README will recommend a tagged, single-use auth key, since tagged nodes do not expire. A variable overrides the check for people who accept the risk.

At the end of this stage the public door is still fully open, including root and password login.

### The gate

From your machine, wait for port 22 on the tailnet address, then open a new SSH session there as the admin user with the admin key. If this fails, the run stops with the public door untouched and a message naming the likely causes: your machine is not on the tailnet, the tailnet's access rules do not let it reach the server, or the new node is waiting for device approval.

### Stage 2: lock down (over the tailnet, as the admin user)

Everything here runs through the connection that will be the only way in afterwards, so the whole stage is also a soak test of that path.

1. **Arm a rollback timer.** `systemd-run --on-active=15m` schedules a script that disables UFW and removes the SSH hardening drop-in. Skipped once a server has completed a confirmed lockdown.
2. OS baseline: package upgrade, unattended security upgrades, sysctl, journald, time sync, AppArmor checks.
3. SSH hardening: no root login, keys only, `AllowUsers` set to the admin. Validated with `sshd -t`, then a **fresh** connection is opened to prove new logins work. A session that survives the restart proves nothing.
4. UFW: allow in on `tailscale0`, default deny incoming, allow only `public_ports`. A fresh connection is opened again.
5. IPv6 off (toggle), fail2ban, CrowdSec, auditd (toggles, all on by default).
6. Docker firewall rules (`DOCKER-USER`), so containers that publish ports later are not reachable from the public interface.

### Stage 3: verify and confirm

1. On-host checks: services active, firewall rules as declared, SSH settings in effect.
2. Outside-in checks from your machine: port 22 on the public address no longer answers; SSH over the tailnet does.
3. Cancel the rollback timer and write a `lockdown-confirmed` marker on the server.

If your connection is lost during stage 2 for any reason, the timer fires and the server returns to its stage 1 state.

### Later runs

The launcher reads `.state/web1.json`. If the tailnet address answers, it skips stage 1 and runs stages 2 and 3 as the admin user. If the state file is gone, `--tailnet-address` supplies the address.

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
    secrets.yml.example
  roles/
    preflight/  admin_user/  tailscale/  tailnet_gate/  rollback_timer/
    os_baseline/  ssh_hardening/  ufw/  disable_ipv6/
    fail2ban/  crowdsec/  auditd/  docker_lockdown/  verify/
  docs/
    plan.md
  .state/                     # gitignored: tailnet IPs, known_hosts
  .gitattributes
  .gitignore
  README.md
  LICENSE
```

## Roles

| Role | Stage | What it does | Toggle |
| --- | --- | --- | --- |
| `preflight` | 1 | Installs Python if missing, checks the distribution, validates the admin key | Always |
| `admin_user` | 1 | Admin user, authorized key, sudoers entry. Does not touch `sshd` | Always |
| `tailscale` | 1 | Installs Tailscale, joins the tailnet, records the address, checks key expiry. Optional `41641/udp` allow for direct connections | Always |
| `tailnet_gate` | Gate | Proves a new SSH login over the tailnet as the admin user | Always |
| `rollback_timer` | 2 and 3 | Arms the timed rollback before the first lockdown, cancels it after verification | Always |
| `os_baseline` | 2 | Package upgrade, security-only unattended upgrades, sysctl hardening, journald limits, time sync, AppArmor checks | Always |
| `ssh_hardening` | 2 | Key-only login, no root, `AllowUsers`, connection limits. `AllowTcpForwarding` is a variable, since `no` breaks port forwarding and remote editors | Always |
| `ufw` | 2 | Allow in on `tailscale0`, default deny, allow `public_ports` only | Always |
| `disable_ipv6` | 2 | Turns IPv6 off in sysctl and UFW | On by default |
| `fail2ban` | 2 | `sshd` jail with UFW as the ban action; never bans the tailnet | On by default |
| `crowdsec` | 2 | CrowdSec with the firewall bouncer and the SSH collection; optional Telegram and Discord alerts | On by default |
| `auditd` | 2 | Audit rules for identity files, privilege escalation, SSH configuration and login records | On by default |
| `docker_lockdown` | 2 | `DOCKER-USER` rules that drop new connections from the public interface to container-published ports. Valid before Docker is installed | On by default |
| `verify` | 3 | On-host checks plus the outside-in checks from your machine | Always |

Every file, marker and comment the roles write on the server carries one prefix, set by `managed_prefix` (default `harden-linux`). Changing it lets the playbook adopt a server that was set up earlier under another name instead of writing a second set of files.

## Design decisions worth recording

1. **The firewall trusts an interface, not an address range.** The tailnet's addresses come from `100.64.0.0/10`, which is shared carrier-grade NAT space. A rule that allows that range on any interface would also accept it on the public NIC if the provider's network uses it. Rules bind to `tailscale0` instead, in UFW and in the `DOCKER-USER` block.
2. **Break-glass has to be real.** If SSH and the tailnet both fail, the provider's console is the way back in, and it needs an account with a password. Creating the admin user does not give it one. The playbook either sets one from a hash prompted at run time, or the README documents root console login as the break-glass. Whichever is chosen, `verify` checks that it exists.
3. **Collections are pinned and complete.** The image carries `ansible-core` only, so every collection in use is listed in `requirements.yml`, including `ansible.posix` for `authorized_key`.
4. **Roles take their inputs as plain variables.** No role reads a vault variable by name, so secrets can come from a prompt, an environment variable or a vault file.
5. **Unsupported distributions fail early.** Some tasks are distribution-specific (unattended-upgrades origins, the syslog user). `preflight` stops with a clear message instead of failing halfway through.

## Testing

Each case runs against a throwaway VM or VPS with an ephemeral Tailscale key.

| Case | Expected |
| --- | --- |
| Fresh Ubuntu 24.04, root password | Completes; public 22 closed; tailnet SSH works |
| Fresh Ubuntu 24.04, SSH key, non-root sudo user | Same |
| Second run straight after | Skips stage 1; no changes reported |
| Control machine blocked by tailnet access rules | Stops at the gate; public SSH still open |
| Auth key that produces an expiring node | Stops in stage 1 with the expiry message |
| Tailnet connection cut during stage 2 | Rollback timer fires; public SSH works again |
| Launcher on Windows, Linux and macOS | Same result on each |

Checked so far: a container under Docker Desktop on Windows can open port 22 on a tailnet server through the host's Tailscale client. Not yet checked: a full Ansible run over that path (the container's MTU is 1500 and the tailnet's is 1280, which can stall large transfers), and the same path under Docker Desktop on macOS.

## Open decisions

Each has a default that the plan above assumes.

| Decision | Default | Alternative |
| --- | --- | --- |
| Installing Docker | Not installed. The `DOCKER-USER` firewall rules are still applied so that whatever installs Docker later is covered | Add an optional `docker` role (official apt repo, log rotation), off by default |
| Distributions | Ubuntu 22.04 and 24.04 first, Debian 12 and 13 as a second pass | Ubuntu only |
| Tailscale install | Official apt repository with its signing key | The `curl | sh` installer |
| Break-glass account | Prompt for an admin console password on the first run | Document root console login only |

## Build order

1. Scaffold the repo: layout, `.gitattributes`, `.gitignore`, licence, pinned runner image.
2. Bring the roles in under `managed_prefix`, with nothing specific to any project or provider.
3. Write `preflight`, `admin_user`, `tailnet_gate` and `rollback_timer`; structure `site.yml` as three plays.
4. Write `entrypoint.sh`, then `harden.ps1` and `harden.sh`.
5. Build `ufw` and `verify` around `public_ports`; add the outside-in checks.
6. Run the test table on Ubuntu 24.04 from Windows; fix what it finds.
7. Repeat the launcher cases from Linux and macOS; add Debian.
8. Write the README: quick start, break-glass, Tailscale key advice.
