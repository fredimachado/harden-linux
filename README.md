# harden-linux

An Ansible playbook, run from a Docker container by a small launcher. It takes a fresh Linux server, joins it to your Tailscale tailnet, proves that SSH over the tailnet works with your admin key, and only then closes the public ports. If the run is not confirmed, a rollback timer reopens the public door.

New to this tool? Start with the [beginner's guide](docs/guide.md), a walk-through from a fresh server to a hardened one. This README is the reference.

## What it does

The server has two doors. The public door is SSH on the server's public address, used for first contact. The tailnet door is SSH over Tailscale, used from then on. The run moves access from the first door to the second, and closes the first only after the second has been proven.

1. **Validate.** Checks the inventory values. The server is not contacted.
2. **Stage 1, public door open.** Creates the admin user (sudo group, passwordless sudo unless you turn it off, your public key), installs Tailscale and joins the tailnet. Refuses a node key that expires. Public SSH, including password login, is still fully open at the end of this stage.
3. **Gate.** From your machine, opens a new key-only SSH login as the admin over the tailnet. If that fails, the run stops with the public door untouched.
4. **Stage 2, lockdown over the tailnet.** Re-checks the key expiry and the break-glass password. Then upgrades packages, before the timer is armed, because the upgrade can outlast the rollback window and locks nothing. Then arms a rollback timer (15 minutes by default; later runs on a confirmed server arm it too), hardens SSH (keys only, no root, admin only) and sets the firewall: deny incoming by default, allow SSH and `tailnet_ports` on `tailscale0`, allow `public_ports`. Tailscale's own firewall rules are off, so ufw alone decides what gets in. Optional hardening follows.
5. **Stage 3, verify and confirm.** Runs checks on the server, then checks from your machine that public SSH no longer answers and that the tailnet login still works. If everything passes, the rollback timer is cancelled and a `lockdown-confirmed` marker is written. If the run stops before that, the timer rolls the server back: to the stage 1 state on a server that was never confirmed, to the last confirmed lockdown on one that was.

At the end, SSH accepts keys only, over the tailnet. Tailnet traffic to the host reaches SSH, the ports in `tailnet_ports`, and any port that `public_ports` opens to everyone. Public traffic reaches only the ports in `public_ports` (and `41641/udp` when `tailscale_direct_connections` is on). A server listed in `swarm_peers` reaches the Docker Swarm ports on `swarm_interface`. The admin account has passwordless sudo (or, with `admin_passwordless_sudo: false`, sudo that asks for its password) and, if you set one, a console password for break-glass.

## Requirements

- **Docker**, running, on the control machine. Docker Desktop on Windows or Docker Engine on Linux.
- **The control machine on the tailnet**, and allowed by the tailnet's access rules to reach the server on TCP port 22. The tailnet probe and the gate both run from the launcher's container, so the container must be able to reach the server's tailnet address too.
- **A Tailscale auth key.** See [Tailscale auth key](#tailscale-auth-key).
- **A supported distribution** on the server: Ubuntu 22.04, 24.04 or 26.04, Debian 12 or 13. The first step on the server reads `/etc/os-release` and refuses anything else before the server is changed.
- **First contact:** a root account, or a sudo-capable user, that accepts either a password or a key on port 22 at the public address.
- **An admin key pair.** The private half stays on your machine. By default the launcher uses the first of `~/.ssh/id_ed25519` and `~/.ssh/id_rsa` that exists. The gate logs in with it, so the launcher must be able to use it. The guided setup takes the public half from that key; written by hand, the public half goes in the inventory. With no key at all, no inventory yet and a terminal, the launcher offers to create `~/.ssh/id_ed25519` with `ssh-keygen -t ed25519`. It never overwrites a file.
- **A shell for the launcher:** `bash` for `harden.sh` (Linux, macOS or Git Bash on Windows), or PowerShell 7 or Windows PowerShell 5.1 for `harden.ps1`.

## Quick start

### Guided setup

The easiest first run. The launcher asks a few questions, writes the inventory for you and starts the first run. It needs a terminal.

1. From the repository root, run the launcher with no arguments:

   ```bash
   ./harden.sh
   ```

   ```powershell
   .\harden.ps1
   ```

   The guided setup starts when you give no host and `inventory/hosts.yml` does not exist. If you have no SSH key in `~/.ssh`, the launcher first offers to create one (`ssh-keygen -t ed25519`). It never overwrites a file that exists.

2. Answer the questions. A default is shown in brackets; Enter accepts it.

   | Question | Meaning |
   | --- | --- |
   | `Server address (public IP or host name)` | The launcher checks that port 22 answers there. If it does not, it asks `Use it anyway?`. |
   | `Name for this server` | Default `server1`. It becomes the host name in the inventory, the server's name on the tailnet and the name of its file in `.state/`. |
   | `User to log in as now` | Default `root`. The account for first contact. |
   | `Log in with  1) password  2) your SSH key` | Default `1`. Not asked when you gave `--password` or `--key`. Choosing 2 logs in with your admin key, so choose it only if your provider installed that key. Otherwise give `--key PATH` on the command line. |
   | `Admin account to create` | Default `deploy`. Not `root`. |
   | `Ports to keep open to the public` | For example `80,443` or `53/udp`. A port with no protocol is TCP. Empty means no public ports. |

   The admin public key is not a question. The launcher shows the key it will install (`Admin SSH key to install for <admin>: ...`), taken from your admin private key, so there is nothing to paste.

3. Read the summary. It ends with a reminder that public SSH is closed at the end of the run. `Save and start?` with `y` writes `inventory/hosts.yml` and goes straight into the first run. `n` writes nothing and stops with exit status 64.

The inventory holds only these answers and the admin public key. A password or an auth key is never written to it. To change a setting the questions do not cover, such as the [optional hardening](#optional-hardening), edit `inventory/hosts.yml` and run the launcher again. The guided setup does not start again while that file exists.

The first run then asks for the secrets. See [What the first run asks](#what-the-first-run-asks).

Without a terminal the guided setup is refused with a message that points to it. It is also refused when no admin key can be found and you decline to create one.

### Write the inventory yourself

For a server you set up without a terminal, for several servers, or to set optional variables before the first run.

1. Copy the example inventory to the path the launcher reads. The copy is git-ignored.

   ```bash
   cp inventory/hosts.example.yml inventory/hosts.yml
   ```

   ```powershell
   Copy-Item inventory\hosts.example.yml inventory\hosts.yml
   ```

2. Edit the `web1` entry in `inventory/hosts.yml`: `public_address`, `bootstrap_user`, `admin_username`, `admin_ssh_public_key` (the whole line from your `.pub` file) and `public_ports`. The placeholder `AAAA...` is refused.

3. Set the Tailscale auth key. Leave it unset to be prompted for it on a terminal; the prompt does not echo.

   ```bash
   export TS_AUTHKEY=tskey-auth-XXXXXXXX
   ```

   ```powershell
   $env:TS_AUTHKEY = 'tskey-auth-XXXXXXXX'
   ```

4. First run. Choose one way of first contact.

   With the root password (or the bootstrap user's password):

   ```bash
   ./harden.sh web1 --password
   ```

   ```powershell
   .\harden.ps1 web1 -Password
   ```

   With an SSH key:

   ```bash
   ./harden.sh web1 --key ~/.ssh/id_ed25519
   ```

   ```powershell
   .\harden.ps1 web1 -Key ~\.ssh\id_ed25519
   ```

   `--password` and `--key` cannot be combined. With `--key`, that file is also the admin key unless you give `--admin-key`. On a terminal you can give neither, and the launcher asks. While `web1` is the only host in the inventory you can also leave its name out.

### What the first run asks

When a terminal is attached, and the value is not already in the environment, the launcher asks for these, in this order:

- **How you log in** (only when you gave neither `--password` nor `--key`): `How do you log in to the server today?  1) password  2) SSH key`. Answer 2 only if your provider installed your admin key. For another key, give `--key PATH`.
- **The SSH password** of the bootstrap user (password login only).
- **The Tailscale auth key.** Leave it empty if the server is already on the tailnet. Before the prompt, the launcher prints where to create a key (`https://login.tailscale.com/admin/settings/keys`) and that this machine must be on the same tailnet.
- **The console password of the admin account**, typed twice. This is the break-glass password. Before the prompt, the launcher prints a short note on why it exists. Leave it empty to keep the account's existing password. A new account with no password stops the run at the break-glass check in stage 2, before anything is locked down.

The explanatory lines are not printed when the value comes from the environment. Without a terminal, set `TS_AUTHKEY`, `HARDEN_SSH_PASSWORD` and `HARDEN_ADMIN_PASSWORD` in the environment instead, and give `--password` or `--key`. An SSH password that is neither in the environment nor typed at a prompt stops the run.

### Later runs

Later runs need no credentials:

```bash
./harden.sh
```

```powershell
.\harden.ps1
```

With more than one host in the inventory, name the one you want (`./harden.sh web1`). With several hosts and no name, the launcher stops and lists them. With exactly one it uses it and prints `harden: using web1, the only host in inventory/hosts.yml`.

The launcher treats a run as a later run when it knows the server's tailnet address and that address answers on port 22. It knows the address from `.state/web1.json`, which the first run writes, or from `--tailnet-address`:

```bash
./harden.sh web1 --tailnet-address 100.x.y.z
```

```powershell
.\harden.ps1 web1 -TailnetAddress 100.x.y.z
```

A later run skips stage 1 and runs stages 2 and 3 over the tailnet as the admin. If the address is known but does not answer, the run stops with a message. Adding `--password` or `--key` takes effect only then: stage 1 runs again over the public address. When the known address answers, the run is a later run regardless of those options.

To force a first run against a server whose tailnet address answers (for example to install a corrected admin key), add `--first-run`. The launcher skips the check of the tailnet address and runs stage 1 over the public address. If you gave neither `--password` nor `--key`, it asks how to log in.

```bash
./harden.sh web1 --first-run
```

```powershell
.\harden.ps1 web1 -FirstRun
```

Deleting `.state/<host>.json` has the same effect. Keep `.state/`; without it you must pass `--tailnet-address` each time.

## Tailscale auth key

The join uses `TS_AUTHKEY` (or the prompt) and nothing else. The key is used only for the first join, so later runs do not need it. The node joins with the inventory name as its hostname.

- Use a **single-use, pre-authorized key, tagged** if you can. Tagged nodes do not get a key expiry.
- **Key expiry.** An untagged node's key expires after 180 days by default on Tailscale's service. The playbook refuses a node whose key expires, at the end of stage 1 and again before the lockdown, unless `tailscale_allow_key_expiry: true` is set for the host. The reason: when the node key expires the server drops off the tailnet. With public SSH already closed, the provider's console is then the only way in.
- **Headscale.** Set `tailscale_login_server` for the host in `inventory/hosts.yml` to your control server's URL. Empty means Tailscale's own service.
- Join settings (`tailscale_login_server`, `tailscale_accept_dns`) apply when the node joins. A later run does not run `tailscale up` again.
- **Tailscale's firewall rules are off.** By default Tailscale adds its own chains ahead of ufw's. They accept everything on `tailscale0`, and `41641/udp` from any address, whatever ufw says. The node joins with `--netfilter-mode=off`, and every run sets it again with `tailscale set`, so a server hardened by an earlier version loses those rules on its next run. `verify` reads the kernel's rules to check. If you later run `tailscale up` by hand with other options, repeat `--netfilter-mode=off`; Tailscale refuses the command otherwise and prints the one to use. A subnet router or an exit node needs those rules, so do not make this server one.

## Launcher reference

```bash
./harden.sh [<host>] [--password | --key PATH] [--admin-key PATH] [--first-run] [--tailnet-address IP] [-- <ansible-playbook args>]
```

```powershell
.\harden.ps1 [<host>] [-Password | -Key PATH] [-AdminKey PATH] [-FirstRun] [-TailnetAddress IP] [-AnsibleArgs '<ansible-playbook args>']
```

The host name, when given, is the first argument. It is optional:

- With exactly one host in the inventory, the launcher uses it and prints `harden: using <host>, the only host in <inventory>`.
- With several hosts, or none, it stops. With several, it lists their names.
- With no host and no inventory file, a terminal gets the [guided setup](#guided-setup). Without a terminal the launcher stops and points to it.

Options:

| bash | PowerShell | Meaning |
| --- | --- | --- |
| `--password` | `-Password` | First contact with the bootstrap user's password. Taken from `HARDEN_SSH_PASSWORD` or prompted. |
| `--key PATH` | `-Key PATH` | First contact with a private key. Copied to a 0600 file on a tmpfs, loaded into an ssh-agent, then removed. A key with a passphrase needs a terminal so the launcher can ask. |
| `--admin-key PATH` | `-AdminKey PATH` | Private key of the admin account, used by the gate and by later runs. Default: the `--key` file if given, otherwise the first of `~/.ssh/id_ed25519` and `~/.ssh/id_rsa` that exists. |
| `--first-run` | `-FirstRun` | Run the first-run path (stage 1, over the public address) even when the known tailnet address answers. The tailnet address is not probed. See [Later runs](#later-runs). |
| `--tailnet-address IP` | `-TailnetAddress IP` | The server's tailnet IPv4 address. Used when `.state/<host>.json` is missing. |
| `-- <args>` | `-AnsibleArgs '<args>'` | Extra `ansible-playbook` arguments, for example `-- -vv`. PowerShell takes one string with shell-style quoting, and a literal `--` does not work there. |

Environment variables:

| Variable | Meaning |
| --- | --- |
| `TS_AUTHKEY` | Tailscale auth key for the first join. Empty is fine when the server is already on the tailnet. |
| `HARDEN_SSH_PASSWORD` | SSH password of the bootstrap user, for `--password`. |
| `HARDEN_ADMIN_PASSWORD` | Console (break-glass) password of the admin account. First run only. Empty leaves the account as it is. |
| `HARDEN_SUDO_PASSWORD` | The admin's password, for sudo in stages 2 and 3. Needed on every run of a host with `admin_passwordless_sudo: false`; on a first run the console password is used when this is not set, and on a terminal the launcher asks. Given for a host with passwordless sudo, it is used as well, which is how a server is switched back. |
| `HARDEN_VAULT_PASSWORD` | Password of an ansible-vault encrypted `secrets.yml`. |
| `HARDEN_INVENTORY` | Inventory file, relative to the repository root. Default `inventory/hosts.yml`. |
| `HARDEN_STATE_DIR` | Control-machine state directory, relative to the repository root. Default `.state`. |
| `HARDEN_SECRETS` | Secrets file, relative to the repository root. Default `secrets.yml`. |
| `HARDEN_DOCKER_ARGS` | Extra `docker run` arguments, split on whitespace. |

Exit codes: a refusal made inside the container (missing inventory or host, no host to choose, conflicting options, missing password or vault password, a guided setup that you decline) exits with **64**, before Ansible connects to anything. A refusal made by the launcher itself (Docker not running, missing key file, bad options) exits with **1**. Otherwise the exit status is that of `ansible-playbook`.

Timing: when the launcher knows a tailnet address (and you did not give `--first-run`), it first tries TCP port 22 on that address, up to three times. This can take up to about 20 seconds before the run starts.

Host keys: the launcher accepts a server's host key on first connection and keeps it in `.state/known_hosts`. Compare the fingerprint with your provider's console if that matters to you.

## Configuration

Set these in the host entry of `inventory/hosts.yml`. Any variable in `group_vars/all/main.yml` can be overridden there.

| Variable | Default | Meaning |
| --- | --- | --- |
| `public_address` | none, required | The server's public IP or DNS name. Used on the first run, and by the check that public SSH is closed. |
| `bootstrap_user` | `root` | Account for first contact. A sudo-capable user such as `ubuntu` also works. |
| `admin_username` | none, required | The admin account. Lowercase letters, digits, `_` and `-`, not `root`. |
| `admin_ssh_public_key` | none, required | The full public key line of the admin key. |
| `public_ports` | `[]` | Ports open to the public internet after the lockdown, for example `["80/tcp", "443/tcp"]`. Empty means nothing is public. An entry can be open to one source only, see [Ports open to some sources only](#ports-open-to-some-sources-only). |
| `tailnet_ports` | `[]` | Host ports open on `tailscale0` besides SSH (`22/tcp`, always allowed), for example `["9100/tcp", "9101/tcp from 100.64.0.99"]`. Empty opens only SSH on `tailscale0`. Uses the same form as `public_ports`, see [Ports open to some sources only](#ports-open-to-some-sources-only). A port that `public_ports` opens to everyone is reachable over the tailnet as well; an entry of `public_ports` that names a source stays open to that source only. Ports that Docker containers publish are not covered by `tailnet_ports` and stay reachable from the whole tailnet. |
| `swarm_peers` | `[]` | Private addresses of the other servers of this server's Docker Swarm, for example `["10.0.0.3"]`. Each one may reach the Swarm ports and ESP on `swarm_interface`. Empty opens nothing. See [Docker Swarm between servers](#docker-swarm-between-servers). |
| `swarm_interface` | `""` | This server's interface on the private network the Swarm runs on, for example `eth1`. Required when `swarm_peers` is set. |
| `tailscale_direct_connections` | `false` | Also allow `41641/udp` from anywhere, so a peer can open a direct path to the server. With `false` nothing is open for Tailscale. A direct path still forms when the server's own outgoing packets open it, and Tailscale's relays carry the traffic when it does not. |
| `tailscale_allow_key_expiry` | `false` | Accept a node key that expires. See [Tailscale auth key](#tailscale-auth-key). |
| `tailscale_login_server` | `""` | Headscale control server URL. Empty means Tailscale's service. |
| `rollback_timer_delay` | `15m` | How long an unconfirmed lockdown stays in place before the rollback runs (systemd time span). |
| `admin_passwordless_sudo` | `true` | `false` = sudo asks the admin for its password (the console password), on the server and in every run of the launcher. See [Sudo with a password](#sudo-with-a-password). |
| `break_glass_user` | the admin account | The account that must have a console password. Set `root` to rely on the provider's root console login instead. |
| `managed_prefix` | `harden-linux` | Prefix of every file, unit and comment the roles write on the server. See the note below. |
| `ssh_allow_tcp_forwarding` | `false` | `true` keeps SSH port forwarding and remote editors working. |
| `tailnet_gate_timeout` | `60` | Seconds the gate waits for port 22 on the tailnet address. |

Do not change `managed_prefix` after the first run. It renames every file the roles write, and the roles do not remove the files written under the old name.

Putting `22/tcp` in `public_ports`, with or without a source, keeps public SSH open. `verify` then skips its check that public SSH is closed.

### Ports open to some sources only

An entry of `public_ports` or `tailnet_ports` can end in `from` and a source. The port is then open to that source and to nobody else on that side.

```yaml
      public_ports:
        - "80/tcp"
        - "443/tcp from 203.0.113.0/24"
        - "443/tcp from 198.51.100.7"
```

- The source is one IPv4 address, or an IPv4 network written as its first address and a prefix (`203.0.113.0/24`, not `203.0.113.5/24`). IPv6 sources are not supported.
- For several sources, write one entry for each.
- The usual case is a web server behind a proxy or CDN. List the provider's published ranges, and the server answers on that port only when the request comes through the provider. Cloudflare publishes its ranges at `https://www.cloudflare.com/ips-v4`.
- The playbook does not fetch or refresh such a list. When the provider changes its ranges, edit `public_ports` (or `tailnet_ports`) and run again.

### Docker Swarm between servers

The servers of a Docker Swarm talk to each other directly, usually over a private network that the provider gives them. That traffic arrives on neither `tailscale0` nor a public port, so the firewall drops it until you name the other servers.

```yaml
      swarm_interface: eth1
      swarm_peers:
        - "10.0.0.3"
```

- `swarm_interface` is this server's interface on the private network. `ip -br addr` on the server lists the interfaces with their addresses.
- `swarm_peers` holds the private addresses of the other servers of the Swarm, one IPv4 address each. Every server of the Swarm needs the setting, with the others as its peers.
- Each peer may reach, on that interface only, `2377/tcp` (cluster management), `7946/tcp` and `7946/udp` (node discovery), `4789/udp` (the overlay network) and ESP. ESP is the IPsec protocol that carries an overlay network created with `--opt encrypted`.
- The firewall lets this traffic in. It does not encrypt it. Swarm encrypts its own management traffic. Container traffic between servers is encrypted only on an overlay network created with `--opt encrypted`. A provider's private network keeps other customers out, which is not the same as encryption.
- The rules are reconciled like the port lists. A peer you remove loses its rules on the next run, also when `swarm_interface` changed or is gone. `verify` checks the rules, and the list is kept in `/var/lib/harden-linux/swarm-ports`.
- A name that is not an interface of the server stops the run before the rollback timer is armed. `tailscale0` is refused: for ports on the tailnet use `tailnet_ports`.
- Rules for these ports that someone added by hand stay. The playbook removes only rules it added. Delete the old ones yourself once `swarm_peers` covers them. One exception: a hand-made rule with the same interface, source and port as one of the playbook's is that rule. The run puts its own comment on it and manages it from then on.

### Optional hardening

The `os_baseline` role always runs. It installs unattended-upgrades and ufw, enables unattended upgrades for the distribution's security archive and for the sources in `os_baseline_auto_update_origins`, applies kernel hardening (SYN cookies, no redirects, reverse-path filtering, martian logging), and keeps persistent journald logs capped at 500 MB. The toggles below control the rest.

| Variable | Default | What it does |
| --- | --- | --- |
| `os_baseline_upgrade_packages` | `true` | Runs a full `apt` dist-upgrade and autoremove on each run, before the rollback timer is armed. |
| `os_baseline_require_apparmor` | `true` | Fails unless AppArmor is enabled with enforcing profiles. Set `false` on kernels without AppArmor, such as LXC or OpenVZ. |
| `os_baseline_require_time_sync` | `true` | Waits for the clock to synchronize. Installs systemd-timesyncd unless another time daemon is present. Set `false` where the clock belongs to the host. |
| `os_baseline_auto_update_origins` | `["origin=Tailscale", "origin=packagecloud.io/crowdsec/crowdsec"]` | Package sources that update by themselves, besides the distribution's security archive. See [Updates and reboots](#updates-and-reboots). |
| `os_baseline_auto_reboot_time` | `"04:30"` | A quoted time, in the server's timezone. unattended-upgrades reboots the server at that time when an installed update needs it. `""` means nothing reboots the server. See [Updates and reboots](#updates-and-reboots). |
| `os_baseline_timezone` | `""` | The server's timezone, for example `UTC` or `Europe/Lisbon`. Empty keeps the one the image came with. |
| `disable_ipv6_enabled` | `true` | Turns IPv6 off in sysctl and in ufw. Refuses if the tailnet address is not IPv4. |
| `fail2ban_enabled` | `false` | Bans repeated SSH failures for an hour, through ufw. The tailnet is never banned. See the note below. |
| `crowdsec_enabled` | `false` | CrowdSec with the iptables firewall bouncer, the sshd collection, and an allowlist that covers the tailnet. See the note below. |
| `crowdsec_telegram_enabled` | `false` | Telegram alerts: [the daily check](#the-daily-check), and CrowdSec's bans when `crowdsec_enabled` is true. Needs `crowdsec_telegram_bot_token` and `crowdsec_telegram_chat_id` in `secrets.yml`. |
| `crowdsec_discord_enabled` | `false` | Discord alerts: [the daily check](#the-daily-check), and CrowdSec's bans when `crowdsec_enabled` is true. Needs `crowdsec_discord_webhook_url` in `secrets.yml`. |
| `auditd_enabled` | `true` | Audit rules for identity files, sudo, SSH configuration and login records. |
| `docker_lockdown_enabled` | `true` | `DOCKER-USER` rules that drop new connections from every interface except the tailnet, loopback and Docker's own bridges. |
| `tailnet_cidrs` | `["100.64.0.0/10", "fd7a:115c:a1e0::/48"]` | Address ranges that fail2ban and CrowdSec never ban. The firewall does not use these ranges; it trusts the `tailscale0` interface. |

fail2ban and CrowdSec are off by default. Both read sshd's log and nothing else, and both are told never to ban the tailnet. With public SSH closed, the only logins sshd sees come over the tailnet, so neither has anything to act on. Turn them on when you keep `22/tcp` in `public_ports`. A Telegram or Discord channel that is on carries the daily check whether CrowdSec is on or not; CrowdSec posts its bans to that channel only when `crowdsec_enabled` is true.

With `docker_lockdown_enabled` (on by default), `DOCKER-USER` drops new connections from every interface except `tailscale0`, loopback and Docker's own bridges (`docker*`, `br-*`), so ports that containers publish are not reachable on the public interface or on any second interface (such as a provider private network), even when that port is listed in `public_ports`. `public_ports` opens ports for services that run on the host itself. Ports that Docker containers publish are not covered by `tailnet_ports` either, and stay reachable from the whole tailnet. Because the last rule drops all other new forwarded connections on a Docker host, other forwarding on that host (libvirt, LXD, a WireGuard server) is dropped while the rules are in place, and a Docker network given another bridge name cannot open new connections out. Set `docker_lockdown_enabled: false` before the first run to leave the rules out.

On a server that already has those rules, switching `docker_lockdown_enabled` to `false` later does not remove them: the playbook only stops managing and checking them. To remove the rules there:

1. In `/etc/ufw/after.rules`, delete the lines from `# BEGIN <managed_prefix> DOCKER-USER` to `# END <managed_prefix> DOCKER-USER` (`managed_prefix` is `harden-linux` unless you changed it). A `ufw reload` alone leaves the rules in the live chain.
2. Inspect the live chain with `sudo iptables -S DOCKER-USER`.
3. If the chain holds only the six rules of the block, run `sudo iptables -F DOCKER-USER` to empty it. If it also holds rules of your own, delete the block's rules one at a time instead: run `sudo iptables -D DOCKER-USER` followed by each rule as `-S` prints it, without the leading `-A DOCKER-USER` (for example, `sudo iptables -D DOCKER-USER -m conntrack --ctstate NEW -j DROP`).

## Secrets

The Telegram and Discord alert channels need values that should not sit in the inventory. They go in `secrets.yml` at the repository root, which is git-ignored.

```bash
cp secrets.yml.example secrets.yml
```

Edit the values for the channels you switch on. A channel that is on without its values is refused before anything reaches the server. A plain `secrets.yml` is read as it is. The file is read on every run, because stage 2 runs on every run.

To encrypt it with ansible-vault, run the tool in the runner image. The launcher builds that image; if you have not run it yet, build it first with `docker build -f runner/Dockerfile -t harden-linux-runner .`

```bash
docker run --rm -it -v "$PWD:/work" -w /work harden-linux-runner ansible-vault encrypt secrets.yml
```

```powershell
docker run --rm -it -v "${PWD}:/work" -w /work harden-linux-runner ansible-vault encrypt secrets.yml
```

An encrypted file needs its password on every run. The launcher takes it from `HARDEN_VAULT_PASSWORD`, or asks for it on a terminal. Without a terminal and without that variable, the launcher refuses. The password goes to a 0600 file on a tmpfs and is removed when the launcher exits.

The Tailscale auth key and the passwords are held in a tmpfs inside the container and removed when the launcher exits. The admin console password reaches Ansible as a SHA-512 crypt hash, to set it, and, with `admin_passwordless_sudo: false`, in clear text as the sudo password of stages 2 and 3, through a 0600 file on the same tmpfs.

### Sudo with a password

By default the admin runs sudo without a password. With `admin_passwordless_sudo: false` the sudo rule becomes `<admin> ALL=(ALL) ALL`, so sudo asks for the admin's password, which is its console password. A stolen SSH key then gives a shell but not root. The cost is that every run of the launcher needs that password too, because stages 2 and 3 use sudo: it takes `HARDEN_SUDO_PASSWORD`, or asks on a terminal. A first run uses the console password typed for it.

Stage 2 writes the sudo rule on every run, so the setting can be changed on a server that is already locked down. Before it requires a password, the run checks that the admin has one; without one, it stops before anything is locked down. A wrong password stops the run at its first sudo, before the rollback timer is armed. To switch back to passwordless sudo, set the variable to `true` and give the password once more in `HARDEN_SUDO_PASSWORD`: the server still asks for it until that run has changed the rule, and with the variable `true` the launcher does not prompt for it. `verify` reports which of the two rules is in place.

## Safety net and break-glass

### The rollback timer

Every run that reaches stage 2 arms a transient systemd timer named `harden-linux-rollback`, set to `rollback_timer_delay` (15 minutes by default), before it changes SSH or the firewall. Stage 3 cancels it once every check has passed. What the rollback does depends on whether the server was already confirmed when the run started.

**A server that was never confirmed** (the first lockdown, or the first run after a rollback) goes back to its stage 1 state, with the public door open. The rollback script:

- runs `ufw --force disable`,
- stops the CrowdSec firewall bouncer,
- removes the SSH hardening drop-in and restarts sshd,
- writes the time to `/var/lib/harden-linux/rolled-back`.

**A server that was already confirmed** (`/var/lib/harden-linux/lockdown-confirmed` exists) is not opened. When the run arms the timer it first saves a snapshot of the lockdown in `/var/lib/harden-linux/rollback-snapshot`: the SSH drop-in (or its absence), `/etc/ufw` and `/etc/default/ufw` (the rules, `after.rules` with the `DOCKER-USER` block, the IPv6 setting), and the `public-ports` and `tailnet-ports` lists. If the timer fires, the rollback script:

- puts the saved SSH drop-in back and restarts sshd,
- puts the saved `/etc/ufw` and `/etc/default/ufw` back, so rules the run added are gone, and runs `ufw reload`. The firewall is never disabled,
- puts the saved `public-ports` and `tailnet-ports` back (or removes either file if the snapshot did not have it). If `/etc/ufw` could not be put back, both lists stay as the run wrote them, so the next run still removes the rules that run added,
- deletes the snapshot and writes the time to `/var/lib/harden-linux/rolled-back`.

`lockdown-confirmed` stays, the public door stays closed, and the tailnet login that the gate proved at the start of the run keeps working. If a run is cut off before it confirms and the next run starts before the timer fires, the next run keeps the original snapshot, the last state that was actually confirmed, instead of saving the half-changed one.

The snapshot covers the SSH drop-in and the firewall. The rest of stage 2 is not reverted in either case: package upgrades, sysctl and journald settings, IPv6 in the kernel, and the fail2ban, CrowdSec and auditd installs and configuration stay. Bans that fail2ban added to the firewall after the snapshot go with the restored rules.

After an automatic rollback, the next run arms a new timer and runs stages 2 and 3 again. A run that confirms removes the `rolled-back` marker and the snapshot. On a confirmed server that changes nothing, the timer is armed and cancelled within the run and leaves nothing behind.

### Checking the server

```bash
sudo /usr/local/sbin/harden-linux-verify
```

It prints an OK or FAIL line for each check, and exits non-zero if any check failed. A `WARN` line reports a pending reboot and does not fail the checks.

| Path on the server | What it is |
| --- | --- |
| `/usr/local/sbin/harden-linux-verify` | The on-host checks. Run with `sudo`. |
| `/usr/local/sbin/harden-linux-verify-alert` | The script of [the daily check](#the-daily-check). There only while an alert channel is on. |
| `/var/lib/harden-linux/lockdown-confirmed` | Timestamp, written once when stage 3 confirms the lockdown. |
| `/var/lib/harden-linux/rolled-back` | Timestamp of the last automatic rollback. Removed when a run confirms. |
| `/var/lib/harden-linux/rollback-snapshot/` | The confirmed SSH drop-in and firewall, saved while a run on a confirmed server is unconfirmed. Used by that run's rollback, removed when it confirms or rolls back. |
| `/var/lib/harden-linux/tailnet-ipv4` | The server's tailnet address. |
| `/var/lib/harden-linux/public-ports` | The public ports the firewall allowed on the last run. |
| `/var/lib/harden-linux/tailnet-ports` | The ports the firewall allowed on `tailscale0` on the last run. |
| `/etc/ssh/sshd_config.d/00-harden-linux-hardening.conf` | The SSH hardening drop-in. |

### The daily check

A run tells you what it found. Between runs, nothing does, unless an alert channel is on: `crowdsec_telegram_enabled` or `crowdsec_discord_enabled`. Then the server checks itself once a day. CrowdSec is not required for that; when `crowdsec_enabled` is also true, CrowdSec posts its bans to the same channels.

A systemd timer, `harden-linux-verify-alert.timer`, runs the checks at midnight, in the server's timezone. When a check fails or a reboot is pending, it posts those `FAIL` and `WARN` lines to the channels that are on. When every check passes it posts nothing. It posts again the next day for as long as the cause is there.

- To run it now: `sudo systemctl start harden-linux-verify-alert.service`. A post that the channel refuses makes the unit fail, and `journalctl -u harden-linux-verify-alert` says why.
- The script is readable by root only. It holds the channel's token or webhook URL, as CrowdSec's notification files do.
- With no channel on, a run removes the timer and the script.

### If you are locked out

Use the provider's web console. Log in as `break_glass_user` (by default the admin account) with its console password. The run checks that this account has a usable password in stage 2 and again in `verify`. Set it on the first run, with `HARDEN_ADMIN_PASSWORD` or the prompt. If the account has none, set one on the server with `sudo passwd <user>`.

To undo the lockdown by hand, run the steps the rollback of a never-confirmed server runs:

```bash
sudo ufw disable
sudo systemctl stop crowdsec-firewall-bouncer
sudo rm /etc/ssh/sshd_config.d/00-harden-linux-hardening.conf
sudo /usr/local/sbin/harden-linux-restart-sshd
```

These commands open the server the same way that rollback does. Every run arms a rollback timer, so nothing else needs resetting. On a server without CrowdSec the second command reports that the unit does not exist, which is harmless. Find the cause, then run the launcher again.

## Updates and reboots

unattended-upgrades installs two kinds of update by itself, once a day. Each run of the launcher also upgrades every package.

- The distribution's security updates.
- New versions from the sources in `os_baseline_auto_update_origins`. The default is the vendor repositories this playbook adds: Tailscale's, and CrowdSec's on a server that has CrowdSec. Without this they would update only when you run the launcher, and `tailscaled` is the one way into the server. A Tailscale update restarts `tailscaled`, which interrupts the tailnet briefly.

Each entry is an unattended-upgrades origin pattern, matched against the `Origin:` field of the repository's `Release` file. An entry whose repository is not on the server does nothing. If you install Docker or cloudflared from their vendors' apt repositories, add them:

```yaml
      os_baseline_auto_update_origins:
        - "origin=Tailscale"
        - "origin=packagecloud.io/crowdsec/crowdsec"
        - "origin=cloudflared"
        - "origin=Docker"
```

A Docker update restarts the Docker daemon and, with it, your containers. A new major version of Docker can also break what talks to it. That is why Docker is not in the default.

A new kernel or system library is not in use until the server reboots. By default unattended-upgrades reboots the server at 04:30, in the server's timezone, on a day when an installed update needs it. Most images run on UTC; `os_baseline_timezone` changes that. For the five minutes before a scheduled reboot the server refuses new SSH logins, because systemd blocks logins ahead of a shutdown. A launcher run started in that window cannot log in.

- To choose another time, set `os_baseline_auto_reboot_time` to a quoted time such as `"03:15"`. Quote the value: YAML reads a bare `12:30` as the number 750.
- To stop automatic reboots, set `os_baseline_auto_reboot_time: ""`. Then nothing reboots the server, and a kernel fix waits on disk until you reboot.
- When an installed update waits for a reboot, the checks print `WARN  a reboot is pending`, with the packages that asked for it when the system names them. You see the line at the end of every run and when you run `harden-linux-verify` yourself.
- To reboot by hand, run `sudo reboot` over the tailnet. Tailscale, the firewall and the hardening services start again at boot.

Do not start a run close to the automatic reboot time. The rollback timer does not survive a reboot.

## Re-running and changing things

- Running the launcher again is idempotent: it converges on the same state. The test harness checks that a second run changes nothing.
- A later run is protected by the rollback timer like the first one. If you change `public_ports`, `tailnet_ports`, `swarm_peers` or the SSH drop-in and the run does not confirm, the server returns to the lockdown it had before the run. See [The rollback timer](#the-rollback-timer).
- Changing `public_ports`, `tailnet_ports` or `swarm_peers` and running again reconciles the firewall. Ports that are added are opened, and ports that are no longer listed are closed. The lists are kept in `/var/lib/harden-linux/public-ports`, `/var/lib/harden-linux/tailnet-ports` and `/var/lib/harden-linux/swarm-ports`.
- Previously the firewall admitted everything arriving on `tailscale0`. Now it admits only SSH (`22/tcp`) and `tailnet_ports`. On a server hardened before this change, list any host service you reach over the tailnet in `tailnet_ports` before the next run, or it stops answering. SSH stays open during the migration. Ports that Docker containers publish are not covered by `tailnet_ports` and stay reachable from the whole tailnet.
- Turning a role off, for example `auditd_enabled: false`, skips it on later runs. It does not uninstall or stop it, and `verify` no longer checks it.
- fail2ban and CrowdSec used to be on by default. A server hardened then still runs both, and later runs leave them alone. To keep them, set `fail2ban_enabled: true` and `crowdsec_enabled: true` for the host. To remove them, run `sudo apt purge fail2ban crowdsec crowdsec-firewall-bouncer-iptables` on the server.
- Join settings such as `tailscale_login_server` take effect only when the node joins. See [Tailscale auth key](#tailscale-auth-key).

## Testing

The repository includes an end-to-end harness in `tests/e2e`. It runs the real launcher and playbook in local Docker containers: a simulated public network, a Headscale tailnet, a client machine, and a fresh Ubuntu 24.04 server with systemd. It covers the launcher's refusals, first contact by password and by key, the gate, the lockdown and rollback, the optional roles, and each supported distribution. It cannot simulate a provider's firewall, console or a real kernel.

GitHub Actions runs the whole suite for every pull request and every push to `main`, one job per scenario (`.github/workflows/e2e.yml`). On your own machine, run only the scenarios your change touches, for example `bash tests/e2e/run.sh 30-lockdown`: the whole suite takes a few hours there. The details are in [tests/e2e/README.md](tests/e2e/README.md).

## Not verified

These have not been tested. Treat them as open until they are.

- A full run against a real VPS with the real Tailscale service.
- Console break-glass login on a real provider.
- The macOS launcher.
- The launcher run from WSL, and from Linux against a real server. From Linux it runs in CI only, against the harness: a GitHub Actions runner with a real checkout, where scenario `10-launcher` checks that the state directory and the checkout still belong to the checkout's owner.
- Interactive prompts on a real terminal, including the guided setup, the login question and the vault password prompt. The harness drives them on a pseudo-terminal. The offer to create an SSH key has been exercised for `harden.sh` only, not for `harden.ps1`.
- `auditd`, the AppArmor check and the time-sync wait on a real kernel. The harness cannot run auditd, and it has no AppArmor.
- A message of the daily check arriving on Telegram or Discord. The harness checks the request the script builds, with the network call replaced. It does not check that either service accepts it.
- A reboot of a real server other than one Ubuntu 26.04 VPS. There, unattended-upgrades rebooted the server at the time set in `os_baseline_auto_reboot_time`, and it answered on the tailnet again 30 seconds later with every check passing. The harness restarts the server's container, which starts systemd and every unit again but boots no kernel.
- Tailscale without its own firewall rules, reached from behind a strict NAT. On one real server, reached from one client network, the path was direct after a reboot, and the firewall dropped every packet sent to `41641/udp` on the public address. A client behind a strict NAT may stay on a relay, and that has not been tried. The harness checks the rules in the kernel, and that a restarted server with nothing open for Tailscale answers on the tailnet again.
- An update of Tailscale or CrowdSec that unattended-upgrades installs by itself. The harness checks in a dry run that an older Tailscale would be upgraded, and that both origin names match what apt reads from the two repositories. The nightly run on a real server lists both origins as allowed, but no new version has come out since, so it has not been seen installing one.
- A full Ansible run through Docker Desktop, when the container reaches the tailnet through the host's Tailscale client. The container's MTU (1500) is larger than the tailnet's (1280), which can stall large transfers.

## License

MIT. See [LICENSE](LICENSE).
