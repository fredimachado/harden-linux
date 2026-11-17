# harden-linux

An Ansible playbook, run from a Docker container by a small launcher. It takes a fresh Linux server, joins it to your Tailscale tailnet, proves that SSH over the tailnet works with your admin key, and only then closes the public ports. If the run is not confirmed, a rollback timer reopens the public door.

New to this tool? Start with the [beginner's guide](docs/guide.md), a walk-through from a fresh server to a hardened one. This README is the reference.

## What it does

The server has two doors. The public door is SSH on the server's public address, used for first contact. The tailnet door is SSH over Tailscale, used from then on. The run moves access from the first door to the second, and closes the first only after the second has been proven.

1. **Validate.** Checks the inventory values. The server is not contacted.
2. **Stage 1, public door open.** Creates the admin user (sudo group, passwordless sudo, your public key), installs Tailscale and joins the tailnet. Refuses a node key that expires. Public SSH, including password login, is still fully open at the end of this stage.
3. **Gate.** From your machine, opens a new key-only SSH login as the admin over the tailnet. If that fails, the run stops with the public door untouched.
4. **Stage 2, lockdown over the tailnet.** Re-checks the key expiry and the break-glass password. Then upgrades packages, before the timer is armed, because the upgrade can outlast the rollback window and locks nothing. Then arms a rollback timer (15 minutes by default; later runs on a confirmed server arm it too), hardens SSH (keys only, no root, admin only) and sets the firewall: deny incoming by default, allow everything arriving on `tailscale0`, allow `public_ports`. Optional hardening follows.
5. **Stage 3, verify and confirm.** Runs checks on the server, then checks from your machine that public SSH no longer answers and that the tailnet login still works. If everything passes, the rollback timer is cancelled and a `lockdown-confirmed` marker is written. If the run stops before that, the timer rolls the server back: to the stage 1 state on a server that was never confirmed, to the last confirmed lockdown on one that was.

At the end, SSH accepts keys only, over the tailnet. Public traffic reaches only the ports in `public_ports` (and `41641/udp` when `tailscale_direct_connections` is on). The admin account has passwordless sudo and, if you set one, a console password for break-glass.

## Requirements

- **Docker**, running, on the control machine. Docker Desktop on Windows or Docker Engine on Linux.
- **The control machine on the tailnet**, and allowed by the tailnet's access rules to reach the server on TCP port 22. The tailnet probe and the gate both run from the launcher's container, so the container must be able to reach the server's tailnet address too.
- **A Tailscale auth key.** See [Tailscale auth key](#tailscale-auth-key).
- **A supported distribution** on the server: Ubuntu 22.04 or 24.04, Debian 12 or 13. The first step on the server reads `/etc/os-release` and refuses anything else before the server is changed.
- **First contact:** a root account, or a sudo-capable user, that accepts either a password or a key on port 22 at the public address.
- **An admin key pair.** The public half goes in the inventory. The private half stays on your machine (default `~/.ssh/id_ed25519`). The gate logs in with it, so the launcher must be able to use it.
- **A shell for the launcher:** `bash` for `harden.sh` (Linux, macOS or Git Bash on Windows), or PowerShell 7 or Windows PowerShell 5.1 for `harden.ps1`.

## Quick start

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

   `--password` and `--key` cannot be combined. With `--key`, that file is also the admin key unless you give `--admin-key`.

   When a terminal is attached, and the value is not already in the environment, the launcher asks for:
   - **The Tailscale auth key.** Leave it empty if the server is already on the tailnet.
   - **The SSH password** of the bootstrap user (only with `--password`).
   - **The console password of the admin account**, typed twice. This is the break-glass password. Leave it empty to keep the account's existing password. A new account with no password stops the run at the break-glass check in stage 2, before anything is locked down.

   Without a terminal, set `TS_AUTHKEY`, `HARDEN_SSH_PASSWORD` and `HARDEN_ADMIN_PASSWORD` in the environment instead. An SSH password that is neither in the environment nor typed at a prompt stops the run.

5. Later runs need no credentials:

   ```bash
   ./harden.sh web1
   ```

   ```powershell
   .\harden.ps1 web1
   ```

   The launcher treats a run as a later run when it knows the server's tailnet address and that address answers on port 22. It knows the address from `.state/web1.json`, which the first run writes, or from `--tailnet-address`:

   ```bash
   ./harden.sh web1 --tailnet-address 100.x.y.z
   ```

   ```powershell
   .\harden.ps1 web1 -TailnetAddress 100.x.y.z
   ```

   A later run skips stage 1 and runs stages 2 and 3 over the tailnet as the admin. If the address is known but does not answer, the run stops with a message. Adding `--password` or `--key` takes effect only then: stage 1 runs again over the public address. When the known address answers, the run is a later run regardless of those options. To force a first run against a server whose tailnet address answers (for example to install a corrected admin key), delete `.state/<host>.json` and run the first-run command again. Keep `.state/`; without it you must pass `--tailnet-address` each time.

## Tailscale auth key

The join uses `TS_AUTHKEY` (or the prompt) and nothing else. The key is used only for the first join, so later runs do not need it. The node joins with the inventory name as its hostname.

- Use a **single-use, pre-authorized key, tagged** if you can. Tagged nodes do not get a key expiry.
- **Key expiry.** An untagged node's key expires after 180 days by default on Tailscale's service. The playbook refuses a node whose key expires, at the end of stage 1 and again before the lockdown, unless `tailscale_allow_key_expiry: true` is set for the host. The reason: when the node key expires the server drops off the tailnet. With public SSH already closed, the provider's console is then the only way in.
- **Headscale.** Set `tailscale_login_server` for the host in `inventory/hosts.yml` to your control server's URL. Empty means Tailscale's own service.
- Join settings (`tailscale_login_server`, `tailscale_accept_dns`) apply when the node joins. A later run does not run `tailscale up` again.

## Launcher reference

Options. The host name is always the first argument.

| bash | PowerShell | Meaning |
| --- | --- | --- |
| `--password` | `-Password` | First contact with the bootstrap user's password. Taken from `HARDEN_SSH_PASSWORD` or prompted. |
| `--key PATH` | `-Key PATH` | First contact with a private key. Copied to a 0600 file on a tmpfs, loaded into an ssh-agent, then removed. A key with a passphrase needs a terminal so the launcher can ask. |
| `--admin-key PATH` | `-AdminKey PATH` | Private key of the admin account, used by the gate and by later runs. Default: the `--key` file if given, otherwise `~/.ssh/id_ed25519` if that file exists. |
| `--tailnet-address IP` | `-TailnetAddress IP` | The server's tailnet IPv4 address. Used when `.state/<host>.json` is missing. |
| `-- <args>` | `-AnsibleArgs '<args>'` | Extra `ansible-playbook` arguments, for example `-- -vv`. PowerShell takes one string with shell-style quoting, and a literal `--` does not work there. |

Environment variables:

| Variable | Meaning |
| --- | --- |
| `TS_AUTHKEY` | Tailscale auth key for the first join. Empty is fine when the server is already on the tailnet. |
| `HARDEN_SSH_PASSWORD` | SSH password of the bootstrap user, for `--password`. |
| `HARDEN_ADMIN_PASSWORD` | Console (break-glass) password of the admin account. First run only. Empty leaves the account as it is. |
| `HARDEN_VAULT_PASSWORD` | Password of an ansible-vault encrypted `secrets.yml`. |
| `HARDEN_INVENTORY` | Inventory file, relative to the repository root. Default `inventory/hosts.yml`. |
| `HARDEN_STATE_DIR` | Control-machine state directory, relative to the repository root. Default `.state`. |
| `HARDEN_SECRETS` | Secrets file, relative to the repository root. Default `secrets.yml`. |
| `HARDEN_DOCKER_ARGS` | Extra `docker run` arguments, split on whitespace. |

Exit codes: a refusal made inside the container (missing inventory or host, conflicting options, missing password or vault password) exits with **64**, before Ansible connects to anything. A refusal made by the launcher itself (Docker not running, missing key file, bad options) exits with **1**. Otherwise the exit status is that of `ansible-playbook`.

Timing: when the launcher knows a tailnet address, it first tries TCP port 22 on that address, up to three times. This can take up to about 20 seconds before the run starts.

Host keys: the launcher accepts a server's host key on first connection and keeps it in `.state/known_hosts`. Compare the fingerprint with your provider's console if that matters to you.

## Configuration

Set these in the host entry of `inventory/hosts.yml`. Any variable in `group_vars/all/main.yml` can be overridden there.

| Variable | Default | Meaning |
| --- | --- | --- |
| `public_address` | none, required | The server's public IP or DNS name. Used on the first run, and by the check that public SSH is closed. |
| `bootstrap_user` | `root` | Account for first contact. A sudo-capable user such as `ubuntu` also works. |
| `admin_username` | none, required | The admin account. Lowercase letters, digits, `_` and `-`, not `root`. |
| `admin_ssh_public_key` | none, required | The full public key line of the admin key. |
| `public_ports` | `[]` | Ports open to the public internet after the lockdown, for example `["80/tcp", "443/tcp"]`. Empty means nothing is public. |
| `tailscale_direct_connections` | `false` | Also allow `41641/udp` from anywhere, so Tailscale can use direct paths. |
| `tailscale_allow_key_expiry` | `false` | Accept a node key that expires. See [Tailscale auth key](#tailscale-auth-key). |
| `tailscale_login_server` | `""` | Headscale control server URL. Empty means Tailscale's service. |
| `rollback_timer_delay` | `15m` | How long an unconfirmed lockdown stays in place before the rollback runs (systemd time span). |
| `break_glass_user` | the admin account | The account that must have a console password. Set `root` to rely on the provider's root console login instead. |
| `managed_prefix` | `harden-linux` | Prefix of every file, unit and comment the roles write on the server. See the note below. |
| `ssh_allow_tcp_forwarding` | `false` | `true` keeps SSH port forwarding and remote editors working. |
| `tailnet_gate_timeout` | `60` | Seconds the gate waits for port 22 on the tailnet address. |

Do not change `managed_prefix` after the first run. It renames every file the roles write, and the roles do not remove the files written under the old name.

Putting `22/tcp` in `public_ports` keeps public SSH open. `verify` then skips its check that public SSH is closed.

### Optional hardening

The `os_baseline` role always runs. It installs unattended-upgrades and ufw, enables security-only unattended upgrades with no automatic reboot, applies kernel hardening (SYN cookies, no redirects, reverse-path filtering, martian logging), and keeps persistent journald logs capped at 500 MB. The toggles below control the rest.

| Variable | Default | What it does |
| --- | --- | --- |
| `os_baseline_upgrade_packages` | `true` | Runs a full `apt` dist-upgrade and autoremove on each run, before the rollback timer is armed. |
| `os_baseline_require_apparmor` | `true` | Fails unless AppArmor is enabled with enforcing profiles. Set `false` on kernels without AppArmor, such as LXC or OpenVZ. |
| `os_baseline_require_time_sync` | `true` | Waits for the clock to synchronize. Installs systemd-timesyncd unless another time daemon is present. Set `false` where the clock belongs to the host. |
| `disable_ipv6_enabled` | `true` | Turns IPv6 off in sysctl and in ufw. Refuses if the tailnet address is not IPv4. |
| `fail2ban_enabled` | `true` | Bans repeated SSH failures for an hour, through ufw. The tailnet is never banned. |
| `crowdsec_enabled` | `true` | CrowdSec with the iptables firewall bouncer, the sshd collection, and an allowlist that covers the tailnet. |
| `crowdsec_telegram_enabled` | `false` | Telegram alerts. Needs `crowdsec_telegram_bot_token` and `crowdsec_telegram_chat_id` in `secrets.yml`. |
| `crowdsec_discord_enabled` | `false` | Discord alerts. Needs `crowdsec_discord_webhook_url` in `secrets.yml`. |
| `auditd_enabled` | `true` | Audit rules for identity files, sudo, SSH configuration and login records. |
| `docker_lockdown_enabled` | `true` | `DOCKER-USER` rules that drop new connections arriving on the public interface. |
| `tailnet_cidrs` | `["100.64.0.0/10", "fd7a:115c:a1e0::/48"]` | Address ranges that fail2ban and CrowdSec never ban. The firewall does not use these ranges; it trusts the `tailscale0` interface. |

With `docker_lockdown_enabled` (on by default), new connections from the public interface to ports that containers publish are dropped, even when that port is listed in `public_ports`. `public_ports` opens ports for services that run on the host itself. `verify` checks that the rules exist; they have not been tested against live container traffic (see [Not verified](#not-verified)).

## Secrets

The CrowdSec alert channels need values that should not sit in the inventory. They go in `secrets.yml` at the repository root, which is git-ignored.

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

The Tailscale auth key and the passwords are held in a tmpfs inside the container and removed when the launcher exits. The admin console password reaches Ansible only as a SHA-512 crypt hash.

## Safety net and break-glass

### The rollback timer

Every run that reaches stage 2 arms a transient systemd timer named `harden-linux-rollback`, set to `rollback_timer_delay` (15 minutes by default), before it changes SSH or the firewall. Stage 3 cancels it once every check has passed. What the rollback does depends on whether the server was already confirmed when the run started.

**A server that was never confirmed** (the first lockdown, or the first run after a rollback) goes back to its stage 1 state, with the public door open. The rollback script:

- runs `ufw --force disable`,
- stops the CrowdSec firewall bouncer,
- removes the SSH hardening drop-in and restarts sshd,
- writes the time to `/var/lib/harden-linux/rolled-back`.

**A server that was already confirmed** (`/var/lib/harden-linux/lockdown-confirmed` exists) is not opened. When the run arms the timer it first saves a snapshot of the lockdown in `/var/lib/harden-linux/rollback-snapshot`: the SSH drop-in (or its absence), `/etc/ufw` and `/etc/default/ufw` (the rules, `after.rules` with the `DOCKER-USER` block, the IPv6 setting), and the `public-ports` list. If the timer fires, the rollback script:

- puts the saved SSH drop-in back and restarts sshd,
- puts the saved `/etc/ufw` and `/etc/default/ufw` back, so rules the run added are gone, and runs `ufw reload`. The firewall is never disabled,
- puts the saved `public-ports` back,
- deletes the snapshot and writes the time to `/var/lib/harden-linux/rolled-back`.

`lockdown-confirmed` stays, the public door stays closed, and the tailnet login that the gate proved at the start of the run keeps working. If a run is cut off before it confirms and the next run starts before the timer fires, the next run keeps the original snapshot, the last state that was actually confirmed, instead of saving the half-changed one.

The snapshot covers the SSH drop-in and the firewall. The rest of stage 2 is not reverted in either case: package upgrades, sysctl and journald settings, IPv6 in the kernel, and the fail2ban, CrowdSec and auditd installs and configuration stay. Bans that fail2ban added to the firewall after the snapshot go with the restored rules.

After an automatic rollback, the next run arms a new timer and runs stages 2 and 3 again. A run that confirms removes the `rolled-back` marker and the snapshot. On a confirmed server that changes nothing, the timer is armed and cancelled within the run and leaves nothing behind.

### Checking the server

```bash
sudo /usr/local/sbin/harden-linux-verify
```

It prints an OK or FAIL line for each check, and exits non-zero if any check failed.

| Path on the server | What it is |
| --- | --- |
| `/usr/local/sbin/harden-linux-verify` | The on-host checks. Run with `sudo`. |
| `/var/lib/harden-linux/lockdown-confirmed` | Timestamp, written once when stage 3 confirms the lockdown. |
| `/var/lib/harden-linux/rolled-back` | Timestamp of the last automatic rollback. Removed when a run confirms. |
| `/var/lib/harden-linux/rollback-snapshot/` | The confirmed SSH drop-in and firewall, saved while a run on a confirmed server is unconfirmed. Used by that run's rollback, removed when it confirms or rolls back. |
| `/var/lib/harden-linux/tailnet-ipv4` | The server's tailnet address. |
| `/var/lib/harden-linux/public-ports` | The ports the firewall allowed on the last run. |
| `/etc/ssh/sshd_config.d/00-harden-linux-hardening.conf` | The SSH hardening drop-in. |

### If you are locked out

Use the provider's web console. Log in as `break_glass_user` (by default the admin account) with its console password. The run checks that this account has a usable password in stage 2 and again in `verify`. Set it on the first run, with `HARDEN_ADMIN_PASSWORD` or the prompt. If the account has none, set one on the server with `sudo passwd <user>`.

To undo the lockdown by hand, run the steps the rollback of a never-confirmed server runs:

```bash
sudo ufw disable
sudo systemctl stop crowdsec-firewall-bouncer
sudo rm /etc/ssh/sshd_config.d/00-harden-linux-hardening.conf
sudo /usr/local/sbin/harden-linux-restart-sshd
```

These commands open the server the same way that rollback does. Every run arms a rollback timer, so nothing else needs resetting. Find the cause, then run the launcher again.

## Re-running and changing things

- Running the launcher again is idempotent: it converges on the same state. The test harness checks that a second run changes nothing.
- A later run is protected by the rollback timer like the first one. If you change `public_ports` or the SSH drop-in and the run does not confirm, the server returns to the lockdown it had before the run. See [The rollback timer](#the-rollback-timer).
- Changing `public_ports` and running again reconciles the firewall. Ports that are added are opened, and ports that are no longer listed are closed. The list is kept in `/var/lib/harden-linux/public-ports`.
- Turning a role off, for example `fail2ban_enabled: false`, skips it on later runs. It does not uninstall or stop it, and `verify` no longer checks it.
- Join settings such as `tailscale_login_server` take effect only when the node joins. See [Tailscale auth key](#tailscale-auth-key).

## Testing

The repository includes an end-to-end harness in `tests/e2e`. It runs the real launcher and playbook in local Docker containers: a simulated public network, a Headscale tailnet, a client machine, and a fresh Ubuntu 24.04 server with systemd. It covers the launcher's refusals, first contact by password and by key, the gate, the lockdown and rollback, the optional roles, and each supported distribution. It cannot simulate a provider's firewall, console or a real kernel. How to run it is in [tests/e2e/README.md](tests/e2e/README.md).

## Not verified

These have not been tested. Treat them as open until they are.

- A full run against a real VPS with the real Tailscale service.
- Console break-glass login on a real provider.
- The macOS launcher.
- The launcher run from Linux or WSL with a real checkout. The state-directory ownership fix has only been exercised on a Docker volume.
- Interactive prompts on a real terminal, including the vault password prompt.
- `auditd`, the AppArmor check and the time-sync wait on a real kernel. The harness cannot run auditd, and it has no AppArmor.
- `docker_lockdown` against real Docker forwarding traffic. The rules are checked; the traffic is not.
- A full Ansible run through Docker Desktop, when the container reaches the tailnet through the host's Tailscale client. The container's MTU (1500) is larger than the tailnet's (1280), which can stall large transfers.

## License

MIT. See [LICENSE](LICENSE).
