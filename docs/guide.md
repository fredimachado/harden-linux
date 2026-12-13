# Beginner's guide to harden-linux

This guide walks you through hardening one fresh server, from the moment your provider hands you a root password to the moment the server accepts SSH only over your Tailscale network. The [README](../README.md) is the reference for every option, variable and table; this guide tells you what to do, in what order, and what to expect. It links to the README instead of repeating its tables.

Contents:

1. [Who this is for and what you end up with](#1-who-this-is-for-and-what-you-end-up-with)
2. [How it works, in plain words](#2-how-it-works-in-plain-words)
3. [What you must do yourself](#3-what-you-must-do-yourself-the-tool-cannot)
4. [Step by step: hardening a fresh Ubuntu 24.04 server](#4-step-by-step-hardening-a-fresh-ubuntu-2404-server)
5. [When something goes wrong](#5-when-something-goes-wrong)
6. [Everyday use after hardening](#6-everyday-use-after-hardening)
7. [What has not been verified](#7-what-has-not-been-verified)
8. [Glossary](#8-glossary)

Placeholders used throughout: the server is `web1`, its public IP is `203.0.113.10`, its tailnet IP will be `100.101.102.103`, the admin user is `deploy`, the admin key is `~/.ssh/id_ed25519`, and the Tailscale auth key is `tskey-auth-XXXXXXXX`. Replace them with your own values.

## 1. Who this is for and what you end up with

You have a new VPS (a virtual server from a hosting provider). You can open a terminal, use SSH and edit a text file. You may never have used Ansible, and you may never have written Tailscale access rules. You are worried that locking down a server you cannot touch could lock you out of it. The tool is built around that worry: it does not close anything until it has proved that the way back in works, and it sets a timer that undoes an unconfirmed run.

You run one command on your own computer. The command starts a Docker container that holds Ansible (the tool that does the work), connects to the server over SSH, and hardens it.

**Before** (what the provider gives you):

- You log in as `root`, probably with a password.
- SSH is open to the whole internet on port 22.
- No firewall, or whatever the image happened to ship with.
- Packages are as old as the image.

**After** (what the tool leaves, with the defaults):

- An admin user, `deploy`, with your SSH key and passwordless `sudo` (you can make sudo ask for a password instead, see step e). The user also has a console password, used only if everything else fails.
- SSH accepts keys only, only for `deploy`, and root login is refused. The server is reachable over your tailnet (your private Tailscale network).
- The firewall denies all incoming traffic except SSH and the ports you listed in `tailnet_ports` on `tailscale0`, and the ports you listed in `public_ports` (for a web server, 80 and 443). Public SSH on port 22 is closed.
- Security updates install automatically, and so do new versions of Tailscale. The packages were upgraded once during the run. The server reboots itself at 04:30 on a day when an update needs it, unless you change the time or turn that off.
- Kernel network hardening, persistent and size-limited system logs, and a synchronized clock.
- Optional extras, on by default: IPv6 off, auditd (audit trail), and firewall rules that keep Docker-published ports closed to the outside except over the tailnet. fail2ban and CrowdSec are available and off by default. See [Optional hardening](../README.md#optional-hardening).

## 2. How it works, in plain words

### The two doors

The server has two ways in. The **public door** is SSH on the server's public IP address. You use it once, for first contact, because at that point nothing else exists. The **tailnet door** is SSH over Tailscale: the server joins your tailnet and gets a private address (here `100.101.102.103`), and only machines on your tailnet can reach it.

The tool moves you from the first door to the second. It closes the public door only after it has opened the tailnet door and proved, from your machine, that you can really log in through it with your admin key.

### The five steps of a run

```
 your machine                                      the server (web1)
 ------------                                      -----------------
 1 validate   inventory values checked here        (not contacted)

 2 stage 1  --- public address, SSH ----------->   admin user, Tailscale joined
               public door: OPEN                    nothing locked

 3 gate     --- tailnet, key-only login -------->   proof that door 2 works
               public door: still OPEN              nothing locked

 4 stage 2  --- tailnet ------------------------>   upgrade, ARM TIMER,
                                                    SSH keys only, firewall
 5 stage 3  --- tailnet + a probe of the public     checks; cancel timer;
               address ---------------------------> write marker
               public door: CLOSED
```

**1. Validate.** The tool checks the values you put in the inventory (the file that describes your servers): that the public address is set, that the admin name is a valid user name and not `root`, that the public key is a full key line, and that each entry of `public_ports` and `tailnet_ports` looks like `443/tcp`. The server is not contacted. What can go wrong: a typo in the file. You are safe because nothing has happened to the server yet, and the message names the variable.

**2. Stage 1: open the second door.** Still over the public address, the tool checks that the server runs a supported distribution, creates the admin user with your public key and passwordless `sudo`, sets the console password you typed, installs Tailscale from its official apt repository, and joins the tailnet with your auth key. It records the server's tailnet address on your machine and refuses a node whose Tailscale key expires (see [section 3](#3-what-you-must-do-yourself-the-tool-cannot)). Nothing at this stage locks anything: SSH, including root and password login, is exactly as open as when you started. What can go wrong: an unsupported distribution, a wrong password, a bad auth key, an expiring node key. You are safe because the public door is untouched; at worst you have an extra user and Tailscale installed.

**3. The gate.** From your machine, the tool waits for port 22 on the server's tailnet address, then opens a brand-new SSH login as `deploy` using only your key. A password cannot satisfy this login, so it proves the key. What can go wrong: your machine is not on the tailnet, the tailnet's access rules block you, the new node waits for approval, or the private key does not match the public key in the inventory. You are safe because the run stops here with the public door untouched, and it prints those likely causes.

**4. Stage 2: lock down, over the tailnet.** From now on the tool connects through the tailnet, as `deploy`. The order matters:

- First it re-checks things that must be true before anything is closed: the distribution, the node key expiry, and that the console (break-glass) account has a password.
- Then it brings the OS to a baseline: it upgrades all packages (this can take a while), configures automatic security updates and kernel settings, makes sure the clock is synchronized, and checks AppArmor. The upgrade runs before the timer exists because it can outlast the timer's window, and it locks nothing.
- Then it **arms the rollback timer** (next section).
- Then it hardens SSH (keys only, no root, only `deploy`), checks the configuration with `sshd -t`, restarts sshd, and proves with a fresh login that logging in still works. Then it sets the firewall (deny incoming, allow SSH and your `tailnet_ports` on `tailscale0`, allow your `public_ports`), makes sure Tailscale has no firewall rules of its own beside it, and again proves a fresh login.
- Last come the optional hardening roles.

What can go wrong: a failed check before the timer (nothing was locked, you fix the cause and rerun), or the connection is cut while SSH or the firewall is changing. You are safe because of the timer.

**5. Stage 3: verify and confirm.** The tool runs the checks on the server (every line says OK or FAIL), then, from your machine, checks that port 22 on the public address no longer answers and that a tailnet login still works. Only if all of that passes does it cancel the rollback timer and write a `lockdown-confirmed` marker on the server. What can go wrong: any check fails. You are safe because the timer is cancelled last; if the run stops before that, the timer fires.

### The rollback timer

Every run that reaches stage 2 arms a timer on the server (a transient systemd timer named `harden-linux-rollback`, 15 minutes by default) before it touches SSH or the firewall. Stage 3 cancels it once every check has passed. If the run is cut, if you close the laptop, if a check fails, nobody cancels the timer, and after the delay it fires by itself and runs a rollback script on the server. There are two kinds of rollback, depending on whether the server had ever been confirmed:

- **A server that was never confirmed** (the first lockdown, or the first run after a rollback) goes back to its stage 1 state: the firewall is disabled, the SSH hardening file is removed, sshd restarts. The public door is open again, with root and password login as before, so you can log in the way you did at the start and try again.
- **A server that was already confirmed** (the marker `/var/lib/harden-linux/lockdown-confirmed` exists) is never opened. Before the run changes anything, it saves a snapshot of the working lockdown. If the timer fires, the SSH settings and firewall go back to that snapshot. The public door stays closed and your tailnet login keeps working.

The rollback undoes only SSH and the firewall. Package upgrades, kernel settings, and the optional software stay. The full details are in [The rollback timer](../README.md#the-rollback-timer).

The reasoning behind all this (the two doors, the order of the stages, the break-glass account) is in [plan.md](plan.md).

## 3. What you must do yourself (the tool cannot)

Work through this list before the first run.

- [ ] **A server from a provider.** The tool does not create servers and never talks to a provider. You need the server's public IP, and the way you log in the first time: the `root` password, or an SSH key the provider installed. The first-contact account may also be a sudo-capable user such as `ubuntu` (the guided setup asks for it as "User to log in as now"; in the inventory it is `bootstrap_user`). The server must run Ubuntu 22.04, 24.04 or 26.04, or Debian 12 or 13.
- [ ] **Know where the provider's web console is.** This is your break-glass: if SSH and Tailscale both fail, the console is the only way in. Find it now, and check that you can open it. The tool cannot reach it for you.
- [ ] **A Tailscale account, with Tailscale installed and connected on the machine you run the launcher from.** The launcher's container must reach the server's tailnet address, so your machine has to be on the tailnet. If `tailscale status` shows your machine as connected, you are set. Docker Desktop reaching the tailnet through the host's Tailscale client is part of what is [not verified](#7-what-has-not-been-verified).
- [ ] **A Tailscale auth key, created by hand.** The tool cannot create one. You make it in the Tailscale admin console, in your browser. The tool joins the server with that key and nothing else: there is no browser login flow, and no OAuth client or tag option in the tool. Choosing the key's settings:
  - **Single-use or reusable.** A single-use key can register one machine, then it is dead. That is the safer choice: if it leaks later, it is worthless. A reusable key can register many machines, which saves time if you harden several servers in a row, but must be treated like a password until it expires or you revoke it.
  - **Pre-approved.** If your tailnet requires device approval, a key that is not pre-approved leaves the new node waiting; the gate then fails until you approve it in the admin console. Tick pre-approved if the console offers it.
  - **Not ephemeral.** An ephemeral node is meant to disappear when it goes offline, which is wrong for a server (this is Tailscale behaviour, not the tool's).
  - **Key expiry matters for a server.** An ordinary node key expires (180 days by default on Tailscale's service, per the README). When that happens the server silently drops off the tailnet. With public SSH already closed, the provider's console is then your only way in. So the playbook refuses a node whose key expires, at the end of stage 1 and again before the lockdown. A node joined with a **tagged** key gets no key expiry. Otherwise you can turn off key expiry for that machine in the admin console and rerun. The last resort is to set `tailscale_allow_key_expiry: true` for the host in the inventory, which means you accept that you must re-authenticate the node before it expires. The README explains this in [Tailscale auth key](../README.md#tailscale-auth-key).
  - **Tags are your job.** The tool does not set tags: its `tailscale up` command has no tag option. A tag only comes from the key you create, and you may need to define the tag in your tailnet's policy first. If you are not sure how, skip tags and use the "turn off key expiry" route described in [step d](#d-create-the-tailscale-auth-key) below.
  - The key itself has a lifetime too, chosen when you create it. Pick a short one. It is only used for the first join.
- [ ] **Tailnet access rules that let your machine reach the server on TCP 22.** A new tailnet usually allows everything. If you or someone else wrote stricter rules, make sure your machine may reach the server's address on port 22, and remember that a tagged server is covered by the rules for its tag. The tool does not manage your rules. The gate fails with a message naming this as a likely cause.
- [ ] **Docker installed and running** on your machine (Docker Desktop on Windows or macOS, Docker Engine on Linux). That is the only software the tool needs; Ansible lives inside the container.
- [ ] **An SSH key pair for the admin account.** The private half stays on your machine; by default the launcher uses the first of `~/.ssh/id_ed25519` and `~/.ssh/id_rsa` that exists, or the file you name with `--admin-key`. The guided setup takes the public half from it, so there is nothing to paste; if you write the inventory yourself, the public half (a line of text in a `.pub` file) goes into it. Step c shows how to create a key. If you have none, the launcher also offers to create one when you start it.
- [ ] **A console password for the admin account, chosen and remembered.** The launcher asks for it on the first run. It is the break-glass password: you type it on the provider's web console if SSH and the tailnet fail. Choose something you can type reliably on a console that may use a different keyboard layout. Write it in a password manager. If you give none for a new account, the run stops in stage 2, before anything is locked down.
- [ ] **A decision about which ports stay public.** For a web server, `80,443` in the guided setup (`["80/tcp", "443/tcp"]` in an inventory). For a server that is only reached over the tailnet, none (an empty answer, or `[]`). Do not list 22 (`22/tcp`) unless you want public SSH to stay open. Also read the note on Docker in [step e](#e-choose-the-optional-hardening).

What the tool does for you, so the boundary is clear: it checks the inventory; checks the distribution; installs Python if missing; creates the admin user, sudo entry and key; installs Tailscale and joins the tailnet; proves the tailnet login before closing anything; upgrades packages; hardens SSH; configures the firewall; installs the optional hardening; arms and cancels the rollback timer; and verifies the result from the server and from your machine. It does not create servers, tailnets, auth keys, tags or access rules, it does not install your applications, and a run never reboots the server. Afterwards the server reboots itself at night when an update needs it (see [step e](#e-choose-the-optional-hardening)).

## 4. Step by step: hardening a fresh Ubuntu 24.04 server

### a. The starting point

You have just created an Ubuntu 24.04 server. The provider gave you its public IP, `203.0.113.10`, and a root password (or installed your SSH key). Check that you can log in:

```bash
ssh root@203.0.113.10
```

Type `exit` to leave again. If this does not work, fix that first (wrong IP, provider firewall, password) because the tool uses the same door. SSH may ask you to accept the server's host key the first time; that is normal.

### b. Get the tool

Clone the repository (or download and unpack it):

```bash
git clone <repository URL>
cd harden-linux
```

If the folder has another name, `cd` into that one. Everything below runs from the repository's root folder.

On Windows you can use PowerShell for `harden.ps1`, or Git Bash for `harden.sh`. If PowerShell refuses to run the script because of a Windows policy (for example because it was downloaded as a zip), that is a Windows setting, not the tool; `Unblock-File .\harden.ps1` is the usual fix.

### c. Create the admin key pair

Skip this step if you already have `~/.ssh/id_ed25519` (or `~/.ssh/id_rsa`) and want to use it. You can also skip it if you have no key: when you start the launcher in step f it offers to create one. Doing it here lets you see what is made. Otherwise:

```bash
ssh-keygen -t ed25519 -C "you@laptop"
```

Press Enter to accept the default location. A passphrase is optional but sensible; the launcher asks for it on a terminal when it loads the key. The command makes two files: the private key `~/.ssh/id_ed25519` (never share it) and the public key `~/.ssh/id_ed25519.pub`. Show the public key, one line starting with `ssh-ed25519`:

```bash
cat ~/.ssh/id_ed25519.pub
```

```powershell
Get-Content ~\.ssh\id_ed25519.pub
```

On Windows run the same `ssh-keygen` command in PowerShell. You only need to copy the public key line (from `ssh-ed25519` to the comment at the end) if you write the inventory yourself, as in the alternative in step f. The guided setup reads it from the key.

### d. Create the Tailscale auth key

In your browser, open the Tailscale admin console and look for the page that creates auth keys (at the time of writing it sits under Settings, then Keys, then Generate auth key; the layout may differ). Choose:

- **Single-use** (reusable off), **pre-approved** on if offered, **ephemeral** off, and a short key lifetime.
- **Tags:** if you already have a tag for servers and know it is allowed to be used with auth keys, add it. A node joined with a tagged key has no key expiry, which is what you want. If you have no tags, leave this empty.

Copy the key (it starts with `tskey-auth-`) and keep it somewhere safe for the next ten minutes. The console shows it once.

If you did not use a tag, expect the run to stop at the end of stage 1 with the key-expiry message (see [The node key expires](#the-node-key-expires)). That is the tool doing its job. You then open the machine's page in the admin console, turn off key expiry for it, and rerun the same command without credentials. How exactly Tailscale reports a node with expiry turned off is part of what has not been verified against the real service.

### e. Choose the optional hardening

The `os_baseline` role always runs (unattended upgrades, ufw, kernel hardening, journald limits). On top of that, these are **on by default**, and each can be turned off by adding a line under the host in the inventory:

| Variable | What it does | Why you might turn it off |
| --- | --- | --- |
| `os_baseline_upgrade_packages` | full package upgrade on each run | you want a faster run; not recommended on the first one |
| `os_baseline_require_apparmor` | fails unless AppArmor enforces profiles | container-based VPS types (LXC, OpenVZ) have no AppArmor |
| `os_baseline_require_time_sync` | waits for the clock to synchronize | the clock belongs to the hypervisor or container host |
| `disable_ipv6_enabled` | turns IPv6 off | you need IPv6 for your own services |
| `auditd_enabled` | audit rules | your server's kernel does not support auditd; the README lists auditd on a real kernel as not verified |
| `docker_lockdown_enabled` | keeps Docker-published ports closed to the outside except over the tailnet | see the note below |

**Docker note.** With `docker_lockdown_enabled` on, new connections from outside the server to ports that Docker containers publish are dropped unless they arrive over the tailnet, even when that port is in `public_ports` (covering both the public interface and any second interface such as a private network); the server itself and other containers still reach them. `public_ports` opens ports for services that run directly on the host. Ports that Docker containers publish are not covered by `tailnet_ports` either, and stay reachable from the whole tailnet. While the rules are in place, a Docker host forwards new connections only for the tailnet and Docker's own bridges (`docker*`, `br-*`), so other forwarding on the host (libvirt, LXD, a WireGuard server) or a Docker network with a custom bridge name is dropped. Set `docker_lockdown_enabled: false` before the first run to leave the rules out; switching it to `false` later does not remove rules already on the server (see [Optional hardening](../README.md#optional-hardening) for how to remove them).

**Reboot note.** The server reboots itself at 04:30, in its own timezone (UTC on most images), on a day when an installed update needs a reboot. Your services go down for that minute. Set `os_baseline_auto_reboot_time` to another quoted time such as `"03:15"`, or to `""` to reboot only by hand. See [Updates and reboots](../README.md#updates-and-reboots).

**fail2ban and CrowdSec note.** Both are off by default (`fail2ban_enabled`, `crowdsec_enabled`). They ban addresses that fail SSH logins, they read nothing but sshd's log, and they never ban the tailnet. Once public SSH is closed, every login arrives over the tailnet, so they would have nothing to do. Turn both on if you keep `22/tcp` in `public_ports`. A Telegram or Discord channel that is on carries the daily check without CrowdSec; CrowdSec posts its bans there only when `crowdsec_enabled` is true.

Off by default, for later: `tailnet_ports` (open extra host ports on `tailscale0` besides SSH; ports published by Docker containers are not covered and stay reachable from the whole tailnet), `swarm_peers` with `swarm_interface` (let the other servers of a Docker Swarm reach this one on their private network, see [Docker Swarm between servers](../README.md#docker-swarm-between-servers)), `tailscale_direct_connections` (also allow `41641/udp` so a peer can open a direct path to the server; without it Tailscale still works), `ssh_allow_tcp_forwarding` (set `true` for SSH port forwarding and remote editors), `os_baseline_timezone` (the server's timezone, for example `UTC`), and the Telegram and Discord alerts (a channel that is on carries the daily check; CrowdSec posts to it only when `crowdsec_enabled` is true).

One setting is on by default and you may want to turn it off: `admin_passwordless_sudo`. With `admin_passwordless_sudo: false`, sudo asks the admin for its password (the console password you type on the first run). Someone who steals your SSH key then gets a shell but not root. In exchange, every later run of the launcher asks for that password too (or reads it from `HARDEN_SUDO_PASSWORD`). See [Sudo with a password](../README.md#sudo-with-a-password).

A beginner on a normal (virtual-machine type) VPS can use the defaults. If your VPS is a container type, add to the host entry:

```yaml
      os_baseline_require_apparmor: false
      os_baseline_require_time_sync: false
```

The guided setup does not ask about these, so it uses the defaults. To change one before the first run, write the inventory yourself (the alternative in step f). Otherwise add the line to `inventory/hosts.yml` later and run the launcher again. On a container-type VPS the first run stops at the AppArmor or clock check, before anything is locked down; add the lines then (see [The AppArmor or clock check fails](#the-apparmor-or-clock-check-fails)).

### f. The first run

Run the launcher with no arguments. `inventory/hosts.yml` does not exist yet, so it starts the guided setup: a few questions, then the first run.

```bash
./harden.sh
```

```powershell
.\harden.ps1
```

The launcher needs your admin private key, because it installs the matching public key on the server. By default it uses the first of `~/.ssh/id_ed25519` and `~/.ssh/id_rsa` that exists. If you have neither and skipped step c, it offers to create one before anything else (`No SSH key found in ~/.ssh. Create one now (ssh-keygen, ed25519)? [Y/n]`); answer `y`. The first launch then builds the runner image with Docker, quietly. This needs internet and can take a few minutes, and prints nothing while it builds. If your key has a passphrase, `ssh-add` asks for it before the first question.

The questions come in this order. A default is in brackets; Enter accepts it.

1. `Server address (public IP or host name):` Type `203.0.113.10`. The launcher checks that port 22 answers there. If it does not, it says so and asks `Use it anyway? [y/N]`. Answer `n` and retype the address unless you know why port 22 is silent.
2. `Name for this server [server1]:` Type `web1`. This is the name you give the launcher later, and the name the server gets on your tailnet.
3. `User to log in as now [root]:` Press Enter for `root`, or type the account your provider gave you, such as `ubuntu`. This is the account for first contact only.
4. `Log in with  1) password  2) your SSH key [1]:` Type `1` if the provider gave you a password. Type `2` only if the provider installed your admin key on the server. For any other key, stop the launcher with Ctrl+C and start it again with `--key PATH --admin-key PATH` (the first is the key your provider installed, the second your admin key); the launcher then does not ask this question.
5. `Admin account to create [deploy]:` Press Enter for `deploy`. This is the account you use from now on. It cannot be `root`, because root login is turned off.
6. `Admin SSH key to install for deploy: ssh-ed25519 AAAAC3NzaC...xhV4LE+L you@laptop`. This is not a question. It shows the public key the launcher will install, taken from your admin private key, so there is nothing to paste. Check that it is your key.
7. `Ports to keep open to the public, e.g. 80,443 (empty = none):` Type `80,443` for a web server, or press Enter for none. A number alone means TCP; write `53/udp` for UDP. Do not list 22 unless you want public SSH to stay open.

Then the launcher prints a summary and asks for the last go-ahead:

```
Summary
  server        203.0.113.10 (called web1)
  first login   root, with a password
  admin         deploy, key ssh-ed25519 AAAAC3NzaC...xhV4LE+L you@laptop
  public ports  80/tcp, 443/tcp
  inventory     inventory/hosts.yml (will be created)

At the end of the run public SSH is closed: from then on the server is reached over the
tailnet only. Keep your provider's console at hand as the fallback.
Save and start? [y/N]:
```

Type `y` to write `inventory/hosts.yml` and start. Type `n` to stop: nothing is written and nothing has happened to the server. The file holds only your answers and the public key, never a password or an auth key.

The first run then prints `harden: first run: connecting to web1 over its public address` and asks for the secrets, only those not already in the environment:

1. `SSH password for the bootstrap user of web1:` Type the root password. Nothing is echoed. This question is asked only if you chose password login.
2. `Tailscale auth key (leave empty if the server is already on the tailnet):` Before this prompt the launcher prints where to create a key (the page from step d). Paste `tskey-auth-XXXXXXXX`. Nothing is echoed. (To avoid typing it, set `TS_AUTHKEY` in the environment before you start: `export TS_AUTHKEY=tskey-auth-XXXXXXXX` in bash, `$env:TS_AUTHKEY = 'tskey-auth-XXXXXXXX'` in PowerShell. The launcher then does not print that explanation.)
3. `Console password for the admin account (leave empty to keep what it has):` Before this prompt the launcher prints a short note on why the password exists. Type the break-glass password you chose. Nothing is echoed. Do not leave it empty on a new server.
4. `Same password again:` Type it again. If the two differ the launcher stops with `harden: the two passwords differ`.

Without a terminal (for example in a script) the guided setup does not run. Write the inventory yourself and set `TS_AUTHKEY`, `HARDEN_SSH_PASSWORD` and `HARDEN_ADMIN_PASSWORD` in the environment instead.

If the run stops before it finishes, the inventory stays. Fix the cause and run `./harden.sh` again; see [section 5](#5-when-something-goes-wrong). To start the guided setup over, delete `inventory/hosts.yml`.

#### Alternative: write the inventory yourself

Use this to set the optional variables of step e before the first run, to prepare several servers, or to run without a terminal.

Copy the example to the path the launcher reads. The copy is git-ignored.

```bash
cp inventory/hosts.example.yml inventory/hosts.yml
```

```powershell
Copy-Item inventory\hosts.example.yml inventory\hosts.yml
```

Edit `inventory/hosts.yml`. Here is the complete file for `web1`, a web server:

```yaml
all:
  hosts:
    web1:
      public_address: 203.0.113.10
      bootstrap_user: root
      admin_username: deploy
      admin_ssh_public_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... you@laptop"
      public_ports: ["80/tcp", "443/tcp"]
```

- `web1` is the name you pass to the launcher. It is also the name the server gets on your tailnet.
- Replace the whole `admin_ssh_public_key` value with your own line from the `.pub` file (step c). A value that still has the `AAAA...` placeholder is refused in the validate step.
- `bootstrap_user` is the account for first contact: `root`, or a sudo-capable user such as `ubuntu`.
- `public_ports` is the list of ports reachable from the whole internet after the lockdown. Each entry is a port and a protocol, like `443/tcp`. An entry can also be open to one source only, like `443/tcp from 203.0.113.0/24`. See [Ports open to some sources only](../README.md#ports-open-to-some-sources-only).

The meaning of every variable is in [Configuration](../README.md#configuration). Several servers go in the same file under `hosts:`; see [section 6](#6-everyday-use-after-hardening).

Set the auth key in the environment, or leave `TS_AUTHKEY` unset to be asked for it at the prompt (typing it there keeps it out of your shell history). Then name the host and the way of first contact. With the root password:

```bash
./harden.sh web1 --password
```

```powershell
.\harden.ps1 web1 -Password
```

Or with an SSH key for first contact, instead of the password:

```bash
./harden.sh web1 --key ~/.ssh/id_ed25519
```

```powershell
.\harden.ps1 web1 -Key ~\.ssh\id_ed25519
```

`--password` and `--key` cannot be combined. With neither, a terminal is asked how to log in. With `--key`, the same file is also used as the admin key unless you add `--admin-key PATH`. If your provider's key and your admin key are different files, give both: `--key PATH --admin-key PATH`. If a key has a passphrase, `ssh-add` asks for it (twice if you used `--key` alone, because the same file is loaded as both the first-contact key and the admin key). The same questions as above follow, minus the ones the options already answer. See [Launcher reference](../README.md#launcher-reference) for every option, and [What the first run asks](../README.md#what-the-first-run-asks) for the secrets.

### g. What you will see

Ansible prints a section per play, with a line per task. The plays, in order, have these names:

```
PLAY [Validate inventory]
PLAY [Stage 1: open the second door (over the public address)]
PLAY [The gate: prove the tailnet path]
PLAY [Stage 2: lock down (over the tailnet, as the admin user)]
PLAY [Stage 3: verify and confirm]
```

Task lines are shown as `TASK [role : task name]`. A few real task names per stage:

- **Validate:** `Check public_address`, `Check admin_username`, `Check admin_ssh_public_key`, `Check public_ports and tailnet_ports`.
- **Stage 1:** `Check the distribution is supported`, `Look for python3 on the server`, `Create the admin user`, `Install the admin's public key`, `Install the tailscale package`, `Run tailscale up`, `Wait for the tailnet IPv4 address`, `Record the tailnet address on this machine`, `Refuse a node key that expires`.
- **Gate:** `Wait for SSH on the tailnet address`, `Log in as the admin with the key`.
- **Stage 2:** `Check the break-glass account can log in on the console`, `Start the package upgrade`, `Poll the package upgrade`, `Wait for the system clock to synchronize`, `Start the rollback timer`, `Install the SSH hardening drop-in`, `Restart sshd when it runs another configuration than the one on disk`, `Enable the firewall`, `Keep Tailscale's own rules out of the firewall`, `Disable IPv6 in the kernel`, `Install auditd`, `Manage the DOCKER-USER block in after.rules`.
- **Stage 3:** `Run the checks on the server`, `Show the checks`, `Check public SSH no longer answers`, `Log in over the tailnet with the key`, `Cancel the rollback timer`, `Record the confirmed lockdown`.

Illustrative excerpt (not a real log; the exact decoration depends on your Ansible version):

```
harden: first run: connecting to web1 over its public address

PLAY [Stage 1: open the second door (over the public address)] ***************

TASK [admin_user : Create the admin user] ************************************
changed: [web1]

TASK [tailscale : Run tailscale up] ******************************************
changed: [web1]
```

**The package upgrade takes the longest.** During `Poll the package upgrade` Ansible prints `FAILED - RETRYING` lines every few seconds. That is the tool waiting for the upgrade to finish, not an error. It checks every 5 seconds and gives the upgrade up to an hour. The upgrade runs before the rollback timer is armed, so waiting costs nothing. On a fresh image it often takes a few minutes, and it depends on the provider's mirror. The same retry lines appear while the tool waits for the tailnet address and for the clock to synchronize.

**The gate.** When `Log in as the admin with the key` shows `ok`, the tailnet door is proved. If you see a red failure here, go to [The gate fails](#the-gate-fails); nothing has been locked down.

**The verification.** In stage 3, the `Show the checks` task prints one line per check, all starting with `OK` when things are right. Illustrative excerpt:

```
OK    ufw is active
OK    ufw denies incoming by default
INFO  ports allowed on tailscale0: [22/tcp]
OK    the ports allowed on tailscale0 are exactly [22/tcp]
OK    Tailscale leaves the firewall to ufw
INFO  publicly allowed ports: [443/tcp 80/tcp]
OK    the publicly allowed ports are exactly [443/tcp 80/tcp]
OK    sshd refuses root login
OK    sshd refuses passwords
OK    sshd admits only deploy
OK    Tailscale is running
...
all checks passed
```

A `FAIL` line stops the run and leaves the timer armed, so the rollback will undo the lockdown.

**The recap.** Ansible ends with a `PLAY RECAP` line for `web1` with counts of `ok`, `changed`, `unreachable`, `failed`. `failed=0` and `unreachable=0` mean the run completed. The launcher exits with Ansible's status, so a non-zero exit means something stopped.

### h. Check the result yourself

The tool already checked, but look for yourself. The server's tailnet address is in `.state/web1.json` on your machine (or in the Tailscale admin console):

```bash
cat .state/web1.json
```

```powershell
Get-Content .state\web1.json
```

Log in over the tailnet as the admin:

```bash
ssh deploy@100.101.102.103
```

If your admin key is not the default, add `-i PATH`. Public SSH must no longer work. This should time out or be refused:

```bash
ssh -o ConnectTimeout=10 root@203.0.113.10
```

Back on the server, run the on-host checks (every line should say OK, and the command exits non-zero if any check failed):

```bash
sudo /usr/local/sbin/harden-linux-verify
```

At this point also store the console password in your password manager, and check that you can open the provider's web console, if you have not yet.

### i. The second run, and making a change later

Run the launcher again with no credentials:

```bash
./harden.sh
```

```powershell
.\harden.ps1
```

While the inventory has only one host you can leave its name out. The launcher prints `harden: using web1, the only host in inventory/hosts.yml`. The launcher knows the server's tailnet address from `.state/web1.json`. It prints `harden: later run: web1 answers on the tailnet at 100.101.102.103, skipping stage 1`, then runs the gate and stages 2 and 3 over the tailnet. It asks for no credentials. With nothing to change, the recap shows `changed=0`, unless the package upgrade finds new updates. Running the tool again is safe at any time.

To make a change, edit the inventory and run the same command. For example, to open one more port, add it to the list:

```yaml
      public_ports: ["80/tcp", "443/tcp", "8443/tcp"]
```

```bash
./harden.sh web1
```

The run reconciles the firewall: new ports are opened and ports you removed from the list are closed. Every run that reaches stage 2 arms the rollback timer, so a change that cuts the run does not strand you. On an already confirmed server the timer restores the lockdown as it was before the run (your tailnet login keeps working); it does not open the public door.

### j. Where things live afterwards

On your machine, in the repository:

- `inventory/hosts.yml` is your inventory (git-ignored).
- `.state/web1.json` holds the server's tailnet address. `.state/known_hosts` holds the server host keys the launcher has seen. Keep this folder. If you lose it, pass `--tailnet-address 100.101.102.103` (`-TailnetAddress` in PowerShell) on every run.
- `secrets.yml`, if you create one, is optional and git-ignored (see [section 6](#6-everyday-use-after-hardening)).

On the server:

| Path | What it is |
| --- | --- |
| `/usr/local/sbin/harden-linux-verify` | the on-host checks |
| `/var/lib/harden-linux/lockdown-confirmed` | timestamp, written when stage 3 first confirms the lockdown |
| `/var/lib/harden-linux/rolled-back` | timestamp of the last automatic rollback; removed when a run confirms |
| `/var/lib/harden-linux/tailnet-ipv4` | the server's tailnet address |
| `/var/lib/harden-linux/public-ports` | the public ports the firewall allowed on the last run |
| `/var/lib/harden-linux/tailnet-ports` | the ports the firewall allowed on `tailscale0` on the last run |
| `/etc/ssh/sshd_config.d/00-harden-linux-hardening.conf` | the SSH hardening drop-in |

The whole table, including the snapshot folder, is in [Checking the server](../README.md#checking-the-server).

## 5. When something goes wrong

Organised by what you see. In almost every case the server is either untouched or still reachable the way it was, because the public door is closed last.

### The launcher refuses to start

The launcher refuses before it contacts the server. Messages you may meet:

- `harden: inventory file inventory/hosts.yml not found. Copy inventory/hosts.example.yml to inventory/hosts.yml and edit it.`, followed by a line that points to the guided setup. You named a host (`./harden.sh web1`) before the inventory exists. Run the launcher without a host to get the guided setup, or make the file as in the alternative of step f. It can also mean you run the launcher from a different folder.
- `harden: no host given and no inventory file (inventory/hosts.yml). ...` You gave no host, there is no inventory, and the launcher has no terminal to ask on. Run it from a terminal window.
- `harden: the guided setup installs your SSH public key on the server, and no admin key was found. ...` The guided setup needs your admin private key, and you declined to create one (or have none). Create one (step c) or give `--admin-key PATH`.
- `harden: no host given, and the inventory inventory/hosts.yml has several hosts:` followed by the names. Name the one you want. The same message says `has no hosts` for an empty inventory.
- `harden: host 'web1' is not in the inventory inventory/hosts.yml (or the file cannot be read):` followed by Ansible's explanation. Check the spelling of the name you passed (it is the key under `hosts:`), and the indentation of the YAML file (spaces only, no tabs).
- `harden: first run needs --password or --key (the server is not on the tailnet yet).` The launcher has no saved tailnet address for this host, so it is a first run, and it needs a way to log in over the public address. On a terminal the launcher asks how to log in instead of printing this. Without a terminal, add `--password` or `--key PATH`.
- `harden: --password and --key are two ways of making first contact; give one of them`.
- `harden.sh: Docker is not running (or not installed). Start Docker and try again.` (`harden.ps1:` in PowerShell.) Start Docker Desktop or the Docker service and run again.
- `harden.sh: key file not found: PATH`. The path after `--key` or `--admin-key` does not exist.
- `harden: no password: set HARDEN_SSH_PASSWORD, or run the launcher from a terminal so it can ask.` You used `--password` without a terminal. Run it from a real terminal window.

Refusals made inside the container exit with status 64, refusals made by the launcher itself (Docker, missing key file) with 1; see [Launcher reference](../README.md#launcher-reference).

If validation fails, for example `admin_ssh_public_key must be a full public key line...`, Ansible prints the message with the variable name. Fix the inventory and rerun. Nothing happened to the server.

### The SSH password is wrong, or first contact fails

Ansible reports `UNREACHABLE` for `web1` with a message such as `Permission denied` (the exact text comes from SSH). Check the password by logging in yourself (`ssh root@203.0.113.10`). Some providers refuse root password logins; then use `--key`. The public address in the inventory must be correct, and the provider's own firewall must allow port 22. Nothing was changed, so rerun as described in [The first run stopped before the gate](#the-first-run-stopped-before-the-gate), with the right password.

If you rebuilt the server and SSH warns that the host key changed, remove the old entry from `.state/known_hosts` (the launcher stores host keys there, not in your normal `known_hosts`).

### No auth key

```
web1 is not on the tailnet yet and no Tailscale auth key was given. Set TS_AUTHKEY to an auth key and run again (or run from a terminal to be asked for it).
```

You left the auth key prompt empty (or ran without a terminal and without `TS_AUTHKEY`), and the server was not already on the tailnet. Create a key (step d) and rerun as described in [The first run stopped before the gate](#the-first-run-stopped-before-the-gate). If the key is rejected (wrong, used, expired), `Run tailscale up` fails with Tailscale's own message; create a new key and rerun the same way.

### The first run stopped before the gate

Stage 1 can stop before the gate: a wrong SSH password, a missing or rejected auth key, an unsupported distribution. Stage 1 writes the server's tailnet address to `.state/web1.json` only after the server has joined the tailnet. Until that file exists, the next run is a first run again, so run the same short command again:

```bash
./harden.sh
```

```powershell
.\harden.ps1
```

(Name the host if the inventory has several.) On a terminal the launcher asks `How do you log in to the server today?  1) password  2) SSH key`, then the secrets, as in step f. Without a terminal, give `--password` or `--key PATH`. If the server already joined the tailnet before the run stopped, leave the auth key empty. Stage 1 is repeatable: it does not create a second user.

If `.state/web1.json` already exists, the run got as far as the key-expiry check or the gate. A plain rerun is then a later run: see [The node key expires](#the-node-key-expires) and [The gate fails](#the-gate-fails).

### The node key expires

```
web1: the Tailscale node key expires at <date>. Once public SSH is closed, an expired key leaves only the provider console as a way in. Join with a tagged, single-use auth key (tagged nodes do not expire), or disable key expiry for this machine in the Tailscale admin console, and run again. ...
```

The server joined, but its node key has an expiry date. Nothing is locked. Either turn off key expiry for the machine in the Tailscale admin console and rerun with a plain `./harden.sh web1` (the saved tailnet address answers, so it is a later run and no credentials are needed), or, next time, use a tagged key. The message also names `tailscale_allow_key_expiry: true`, which accepts the risk; if you set it, you must re-authenticate the node before the date, or the server drops off the tailnet.

### The gate fails

```
The tailnet path to deploy@100.101.102.103 could not be proven (...). The public door has NOT been touched: nothing was locked down, and the server is reachable the way it was before. Likely causes: this machine is not on the tailnet; the tailnet's access rules do not let it reach the server; the new node is waiting for device approval in the tailnet's admin console; the admin private key (--admin-key) does not match admin_ssh_public_key in the inventory.
```

Go through the causes in this order:

1. **Is your machine on the tailnet?** `tailscale status` on your machine. Connect Tailscale if it is off.
2. **Does the server show up in the admin console?** If it is waiting for approval, approve it.
3. **Do the access rules let your machine reach it on TCP 22?** Adjust the rules in the admin console.
4. **Is the private key the right one?** The key used by the gate must belong to the public key in the inventory. By default it is `~/.ssh/id_ed25519`, or the file you gave with `--admin-key` (or `--key`). If you edit the inventory to the correct public key, the earlier key remains in the server's authorized keys for `deploy` (the tool adds keys, never removes them).
5. **Can the container reach the tailnet?** The gate runs inside the launcher's container, which reaches the tailnet through your machine's connection. This path is part of [what has not been verified](#7-what-has-not-been-verified).

Then run again. What to type depends on the cause:

- **Causes 1 to 3** (your machine, approval, access rules). Once fixed, the server's tailnet address answers, so a plain `./harden.sh web1` is enough: it is a later run, it skips stage 1 and goes straight to the gate. If the address still does not answer, the launcher prints `harden: web1 is expected on the tailnet at 100.101.102.103, but that address does not answer on port 22.` (see [below](#the-tailnet-address-does-not-answer-on-a-later-run)). Fix the connection, or rerun stage 1 with `--first-run`; on a terminal the launcher asks how to log in (`--password` or `--key` answers that in advance). Stage 1 is repeatable: it does not create a second user, and with Tailscale already joined it needs no auth key, so leave both prompts empty.
- **Cause 4** (wrong key). Two cases. If the public key in the inventory is the wrong one, correct `admin_ssh_public_key` and rerun with `--first-run`. The address answers, so without the flag a plain rerun would skip stage 1 and never install the corrected key, and `--password` would be ignored.

  ```bash
  ./harden.sh web1 --first-run
  ```

  ```powershell
  .\harden.ps1 web1 -FirstRun
  ```

  The launcher runs stage 1 again over the public address and, on a terminal, asks how to log in; answer as the first time, and leave the auth key empty because the server is already on the tailnet. Stage 1 installs the key. If the inventory is right and you gave the wrong private key, a plain rerun with the right file (`./harden.sh web1 --admin-key PATH`) is enough, because the matching public key is already on the server.

### The run is cut during stage 2

The connection dropped, the machine went to sleep, or a check failed after the timer was armed. The run fails (a cut connection is noticed in under a minute, via the SSH keepalive settings) and the rollback timer is still counting.

1. Do not panic and do not try to fix by hand. Wait for the delay, 15 minutes by default (`rollback_timer_delay`), counted from the moment the timer was armed.
2. After that time, check how the server is. If it had never been confirmed, the public door is open again: `ssh root@203.0.113.10` works with the same credentials as before. If it had been confirmed, it keeps its confirmed lockdown, and `ssh deploy@100.101.102.103` works.
3. To see whether the rollback ran, look for the marker `/var/lib/harden-linux/rolled-back` on the server.
4. Find out why it failed (the last red lines of the output), fix it, and run the launcher again. After a rollback of an unconfirmed server, the tailnet address usually still answers, so a plain `./harden.sh web1` is a later run. If the launcher reports the address does not answer, give `--password` or `--key`. A new run re-arms the timer.

If a run takes longer than the timer's delay between arming and confirming (a very slow server), the timer can fire in the middle of a healthy run. You can raise `rollback_timer_delay` for that host in the inventory, for example `rollback_timer_delay: 30m`.

### Unsupported distribution

```
web1: unsupported distribution <name> <version>. Supported: Ubuntu 22.04, 24.04, 26.04; Debian 12, 13.
```

The tool reads `/etc/os-release` as its first step on the server, before anything is changed, and refuses anything else. Rebuild the server with a supported image.

### The AppArmor or clock check fails

```
web1: AppArmor is not enabled in the kernel. On a kernel or container without AppArmor (LXC, OpenVZ), set os_baseline_require_apparmor: false.
web1: the system clock did not synchronize within a minute. If the clock belongs to the hypervisor or the container host, set os_baseline_require_time_sync: false.
```

These checks run in the OS baseline, before the rollback timer is armed, so nothing has been locked down. If your server really should have AppArmor or a synchronized clock, find out why not. If it is a container-type VPS, add the named variable set to `false` to the host in the inventory (step e) and rerun.

### The break-glass check fails

```
web1: the account 'deploy' has no usable console password. If SSH and the tailnet both fail, there is then no way back in through the provider's console. ... Nothing has been locked down.
```

You left the console password empty on a new account (or the account never got one). Stage 1 is done and the gate passed, so the tailnet door works. Log in with `ssh deploy@100.101.102.103`, run `sudo passwd deploy`, then run `./harden.sh web1` again. The prompt for the console password only exists on a first run, so do not wait for it on this rerun. The other way out is `break_glass_user: root` in the inventory, if you rely on the provider's root console login.

### "The tailnet address does not answer" on a later run

```
harden: web1 is expected on the tailnet at 100.101.102.103, but that address does not answer on port 22.
Likely causes: this machine is not on the tailnet; the tailnet's access rules do not let it reach the server;
the server is down. Fix that, or give --password or --key to run stage 1 again over the public address.
```

The launcher knows the address, but port 22 there did not answer after up to three tries. First check that Tailscale is connected on your machine, that the server is up, and that your access rules allow you. `--password` or `--key` only helps if the public door is still open (a server that has not yet been through a confirmed lockdown). On a locked-down server, public SSH is closed, so use the provider's console (next section) if the tailnet cannot be reached.

When the saved tailnet address does answer, the launcher treats the run as a later run and does not use `--password` or `--key`, unless you add `--first-run`.

### "I am locked out"

You cannot reach the server over the tailnet, and public SSH is closed (or you have no key). The way back in is the provider's web console.

1. Open the provider's console for the server.
2. Log in as the break-glass user, by default `deploy`, with the console password you typed on the first run (or `root`, if you set `break_glass_user: root` in the inventory and the provider's root console login works).
3. To undo the lockdown by hand, run the steps the rollback of a never-confirmed server runs:

   ```bash
   sudo ufw disable
   sudo systemctl stop crowdsec-firewall-bouncer
   sudo rm /etc/ssh/sshd_config.d/00-harden-linux-hardening.conf
   sudo /usr/local/sbin/harden-linux-restart-sshd
   ```

   These commands open the server the same way that rollback does. Every run arms a rollback timer, so nothing else needs resetting. Unless you switched CrowdSec on, the second command reports that the unit does not exist; that is harmless.
4. Find the cause (is Tailscale running on the server? `sudo tailscale status`; is your machine on the tailnet?), then run the launcher again.

If the account has no console password, you cannot log in on the console. Use the provider's rescue or password-reset feature (that is outside this tool), then set a password with `sudo passwd deploy`. To set a missing password while you still have access, run `sudo passwd deploy` on the server, or set `break_glass_user: root` in the inventory if you rely on the provider's root console login. The full text is in [If you are locked out](../README.md#if-you-are-locked-out).

## 6. Everyday use after hardening

- **Rerun.** `./harden.sh web1` (or just `./harden.sh` while there is one host) re-applies everything and fixes drift. It needs no credentials. See [Re-running and changing things](../README.md#re-running-and-changing-things).
- **Change ports.** Edit `public_ports`, `tailnet_ports` or `swarm_peers` and run again (step i). New ports open, removed ones close. The lists the server last applied are in `/var/lib/harden-linux/public-ports`, `/var/lib/harden-linux/tailnet-ports` and `/var/lib/harden-linux/swarm-ports`.
- **Add another server.** Add another entry under `hosts:` in `inventory/hosts.yml`, with its own `public_address`, `admin_username`, `admin_ssh_public_key` and `public_ports`. The entry's name becomes its tailnet hostname. Create a new auth key (a single-use key is already used up) and run `./harden.sh web2`; on a terminal the launcher asks how to log in, or add `--password` or `--key`. With two hosts in the inventory the name is required. A run handles one host at a time.
- **Keep `.state/`.** It holds the tailnet addresses and the host keys. Without it, pass `--tailnet-address` every time.
- **Alerts.** The Telegram and Discord alerts are off by default. With one on, once a day the server runs its own checks and reports a failing check or a pending reboot there (see [The daily check](../README.md#the-daily-check)). When `crowdsec_enabled` is also true, CrowdSec reports its bans on the same channel. If you switch one on, its tokens go in `secrets.yml` at the repository root (git-ignored), which you can copy from `secrets.yml.example` and encrypt with ansible-vault. See [Secrets](../README.md#secrets).
- **Turning a toggle off does not uninstall.** Setting `auditd_enabled: false` skips the role on later runs. It does not remove or stop auditd, and the checks no longer look at it.
- **Updates and reboots.** Security updates install automatically, and so do new versions of Tailscale (and of CrowdSec, if you turned it on). Each run also does a full package upgrade unless you turned that off. A new kernel is not in use until the server reboots, and the server does that itself at 04:30 on a day when one is due. The checks at the end of a run print `WARN  a reboot is pending` until then. If you install Docker or cloudflared from their own apt repositories, add them to `os_baseline_auto_update_origins` so they update too. See [Updates and reboots](../README.md#updates-and-reboots).

## 7. What has not been verified

The tool has been exercised in a container test harness (a simulated public network, a Headscale tailnet, a client machine and a fresh Ubuntu or Debian server with systemd). It has **not** been run on a real VPS with the real Tailscale service. The real provider's firewall, console and kernel, and Tailscale's real service, can behave differently from the harness. Several things in this guide, such as the key-expiry behaviour with real Tailscale, console break-glass on a real provider, and AppArmor, auditd and time synchronization on a real kernel, rest on the code and not on a real run. The guided setup and the other questions have been driven only on a pseudo-terminal in the harness, not on a real terminal. The README keeps the list in [Not verified](../README.md#not-verified).

So for your first real run, use a throwaway server (one you can delete and recreate), with the provider's web console open in another window, and do not put anything on it that you cannot lose. Treat the first run as a test of the tool. After it works on a throwaway server, use it on the real one.

## 8. Glossary

- **Tailnet.** Your private Tailscale network. Machines on it reach each other over private addresses (here `100.101.102.103`), whatever the public internet does.
- **Auth key.** A secret you create in the Tailscale admin console. A machine presents it once to join your tailnet without a browser login. This tool joins servers with an auth key only.
- **Node key expiry.** Each machine on a tailnet has a node key. By default it expires after some time, and an expired machine drops off the tailnet until someone re-authenticates it. The tool refuses such a server because with public SSH closed you could not get back in. A tagged node does not expire.
- **Break-glass.** The way in when everything else fails: the provider's web console, plus an account on the server that has a console password.
- **Stage.** One of the three parts of a run: stage 1 opens the tailnet door, stage 2 locks down, stage 3 verifies and confirms.
- **Gate.** The check between stage 1 and stage 2: a fresh key-only SSH login as the admin over the tailnet. If it fails, nothing is locked.
- **Rollback timer.** A timer on the server, armed before the lockdown and cancelled only after verification. If it fires, the server goes back to its stage 1 state, or to its last confirmed lockdown if it had one.
- **Drop-in.** A small configuration file in a folder that a program reads in addition to its main file. The tool writes its SSH settings to `/etc/ssh/sshd_config.d/00-harden-linux-hardening.conf` and never edits the main SSH configuration.
- **Inventory.** The file `inventory/hosts.yml` that lists your servers and their settings. The name of an entry (here `web1`) is what you give the launcher. You can leave it out while the inventory has only one host.
