# e2e harness

Simulates "a fresh VPS + a tailnet + your machine" in local Docker, so the real launcher and
playbook can be run end to end without a cloud account or a real Tailscale network.

```
docker network "public" 172.31.250.0/24   (plays the internet)
  headscale  172.31.250.2    tailnet control server (headscale v0.29, sqlite, plain HTTP, embedded DERP)
  tsclient   172.31.250.3    "your machine": tailscale in kernel mode, joined as host "control"
  target     172.31.250.10   the fresh VPS: Ubuntu 24.04, real systemd as PID 1, sshd, root password
```

Commands "from your machine" run as throwaway runner-image containers inside tsclient's network
namespace (`e2e_client`), so they see both the public network and the tailnet.

headscale's relay (DERP) speaks plain HTTP here, and tailscaled dials relays with TLS. Both nodes
therefore run tailscaled with `TS_DEBUG_USE_DERP_HTTP=true`: the client through `docker-compose.yml`,
the target through a systemd drop-in in its image. The relay matters. A hardened server has nothing
open for Tailscale, so after a restart the first packets reach it through the relay. A real server
uses Tailscale's relays over TLS and has no such setting.

## Run

Needs Docker (Linux engine) and bash; works from Git Bash on Windows and from Linux.

```bash
bash tests/e2e/run.sh 30-lockdown            # one scenario
bash tests/e2e/run.sh 10-launcher 20-stage1  # several, one after the other
bash tests/e2e/run.sh                        # every scenarios/NN-*.sh, each in its own bash process
```

On your own machine, run the scenarios your change touches and leave the whole suite to CI. The suite
is serial and takes a few hours (`30-lockdown` alone about 45 minutes on Docker Desktop), and the stack
has fixed container names, so a machine can run only one of them at a time.

### CI

`.github/workflows/e2e.yml` runs the whole suite on GitHub Actions, for every pull request and every
push to `main`: one job per file in `scenarios/`, all at the same time, each on an `ubuntu-latest`
runner of its own. The list of jobs is read from the directory, so a new `scenarios/NN-name.sh` gets its
job without a change to the workflow. A job runs `bash tests/e2e/run.sh <scenario>`, nothing else; when
it fails, a last step prints the containers, the logs of headscale and tsclient, and the failed units
and the end of the journal of the target.

The first run, on 2026-12-12, passed every job and took 44 minutes, the time of its slowest job,
`50-distributions`. `40-hardening` took 31 minutes, `30-lockdown` 29, `35-settings` 10, and the other
five between 1 and 7. About a minute and a half of each job builds the runner image and starts the
stack. The workflow stops a job after 90 minutes, about twice the slowest one.

That run was on the `ubuntu-26.04` image: kernel 7.0.0-1020-azure, Docker 29.4.2, compose 5.1.3,
cgroup v2. A step of each job prints these, so a later run shows what a new runner image changed. Two
things differ from Docker Desktop:

- `chown` is real on the runner's checkout, so `10-launcher` runs its ownership checks. On Docker
  Desktop's Windows mounts it skips them.
- The runner's kernel has AppArmor (`/sys/module/apparmor/parameters/enabled` is `Y`). The harness
  still sets `os_baseline_require_apparmor`, `os_baseline_require_time_sync` and `auditd_enabled` to
  false everywhere, as "What it cannot simulate" explains, so CI exercises none of the three. Nobody has
  tried them on the runner.

| Scenario | Proves |
| --- | --- |
| `00-harness` | the harness itself: systemd, the runner image, a tailnet join, tailnet SSH, a ufw lockdown, a timer rollback |
| `05-key-expiry` | `tests/unit/key_expiry.yml`: the key-expiry decision on fixtures (needs the image only) |
| `10-launcher` | launcher behaviour: refusals, extra `ansible-playbook` arguments passed through, first contact by password and key, missing Python, unsupported distribution, nothing root-owned left in the checkout (only checked where ownership is real: a Linux filesystem, as in CI, not Docker Desktop's Windows mounts) |
| `15-setup` | the first experience: the host is optional (the only host of the inventory is used; several are refused and listed; no inventory and no terminal is refused with a pointer to the guided setup), `--first-run` runs stage 1 on a server that is on the tailnet, and on a pseudo-terminal: the guided setup (validated answers asked again, the summary, the inventory it writes, the first run it goes on into) and the "how do you log in" question of a first run |
| `20-stage1` | stage 1 (admin user, Tailscale joined with its own firewall rules off, state file, expiry check) and the gate, through the launcher |
| `30-lockdown` | stages 2 and 3: rollback timer, ssh hardening, ufw (tailnet ports closed by default except SSH), verify and confirm; second run (timer armed and cancelled, nothing left behind); a server with Tailscale's default firewall rules (its chain first in `INPUT`, `41641/udp` open to every address: verify fails on them and one run removes them); upgrading from the old `Anywhere on tailscale0` rule (verify fails, an unconfirmed migration rolls back cleanly and removes `tailnet-ports`, a confirmed migration removes the old rule without losing SSH and closes unlisted tailnet ports); unconfirmed and cut runs roll back, on a fresh server to the stage 1 state and on a confirmed one to the confirmed lockdown (public door closed, `public-ports`, `tailnet-ports` and `swarm-ports` restored); a rollback that cannot unpack the saved `/etc/ufw` (the three lists stay as the run wrote them, and the next run closes what that run opened); a list of allowed ports that is there and cannot be read (the run stops at the read of that list and reconciles nothing on its side; tested with `tailnet-ports`, the first list read, where no rule has changed yet); expiring key, missing break-glass, key mode, declared public 22 (and removing it again without touching `22/tcp on tailscale0`) |
| `35-settings` | the settings scenario 30 leaves at their defaults: `os_baseline_timezone`, `os_baseline_auto_reboot_time` and `os_baseline_auto_update_origins` (a value that cannot be right is refused before the server is contacted; valid ones are applied, checked by verify or read back from unattended-upgrades, and a second run changes nothing; empty values switch the reboot and the extra origins off), an alert channel switched on without its secrets (refused before the server is contacted), the daily check with Telegram on and CrowdSec off (scheduled, CrowdSec absent, posts a pending reboot), the warning verify prints when a reboot is pending (with the packages that asked for it, or without brackets when nothing names them), `public_ports` and `tailnet_ports` entries with and without a source (bad entries refused before the server is contacted, open on the declared side and to the declared source only, closed to another source and on the other side, the rule removed when changed or removed), `swarm_peers` with `swarm_interface` (peers without a usable interface and peers that are not single addresses refused before the server is contacted, an interface the server does not have refused before the rollback timer is armed, the five rules of a peer in the kernel on the declared interface, `2377/tcp` open to the peer and closed once it is no longer one, the rules gone when the peer or both settings are removed), and `admin_passwordless_sudo: false` (the first run uses the console password for sudo, `sudo -n` is refused, a later run needs `HARDEN_SUDO_PASSWORD`, a wrong one stops before the rollback timer is armed, and switching to passwordless and back on a confirmed server) |
| `40-hardening` | the optional roles (`os_baseline`, `disable_ipv6`, `fail2ban`, `crowdsec`, `docker_lockdown`; `auditd` is off, see below): verify lines, behaviour (a failed-login burst over the tailnet bans nobody, a ban lands in ufw and in the bouncer's set, the tailnet is allowlisted, `DOCKER-USER` holds each rule once), second run `changed=0`, a restart of the server (nothing is open for Tailscale, and the tailnet still comes back, through the relay; the firewall and every check come back), toggles off, an unconfirmed first run with bans in place rolls back, a later unconfirmed run on a confirmed server with every role on rolls back to the confirmed lockdown (`DOCKER-USER` once in `after.rules` and in the kernel, the ban kept, the CrowdSec bouncer still running, `IPV6=no` kept), the vault file for the CrowdSec Telegram secrets, the daily check (scheduled when a channel is on, silent while every check passes, the request it posts for a pending reboot with the network call replaced, removed when the channel goes off), an older tailscale that unattended-upgrades would upgrade by itself (a dry run) and that the run upgrades with the tailnet cut |
| `45-docker` | `docker_lockdown` against a real Docker daemon inside the target (tmpfs storage) and a second network interface attached before the first run: a container publishing 8080 on `docker0` is closed on both the public address and the second interface and open over the tailnet, container egress works from `docker0` and from a user-defined `br-<id>` bridge, a later run reports `changed=0` and the probes hold before and after `systemctl restart docker`, upgrading from the old interface-scoped block in `after.rules` reports a change and closes the gap on the non-default interface, and a one-node Docker Swarm service publishing 8083 is closed on both interfaces, open over the tailnet, and reaches out through `docker_gwbridge` |
| `50-distributions` | the supported distributions, one base image each (`ubuntu:22.04`, `ubuntu:24.04`, `ubuntu:26.04`, `debian:12`, `debian:13`; the target image gets sudo and python3 only on Ubuntu, like the stock images): a first run with every hostable role on (locked, confirmed, an OK line per role, no FAIL, the unattended-upgrades origins parsed: the security archive, Tailscale and CrowdSec; no chain of Tailscale's in the kernel), a second run `changed=0`, an unconfirmed lockdown rolled back. A version is in `preflight_supported_distributions` if and only if its part passes. `E2E_BASES="debian:12"` runs a subset |

Scenarios source `lib.sh`, call `e2e_up` (idempotent) and `e2e_reset_target` (fresh server), then
use the `e2e_*` helpers and `assert_*` checks. `e2e_down` removes the stack, its volumes and
`.work/` (generated keys and state; gitignored). `00-harness` proves the harness itself: systemd,
the runner image, a tailnet join, tailnet SSH, a ufw lockdown and a systemd-timer rollback.

### Driving the real launcher

`e2e_harden <canonical args>` runs `harden.sh` from the repo root against the harness (the launcher
container joins tsclient's network namespace through `HARDEN_DOCKER_ARGS`), so scenarios test the
command a user types. Arguments are harden.sh's: `[target] [--password] [--key P] [--admin-key P]
[--first-run] [--tailnet-address IP] [-- extra]`; the host is optional (it is the first argument unless
that starts with `-`). Output and exit status are the launcher's; secrets such as
`HARDEN_SSH_PASSWORD`, `TS_AUTHKEY` (`TS_AUTHKEY=$(e2e_authkey) e2e_harden ...`) and
`HARDEN_ADMIN_PASSWORD` come from the caller's environment. Unless a test passes `--admin-key`, the
harness's own admin key is used (never the developer's `~/.ssh/id_ed25519`).

- A complete run now locks the server down (stages 2 and 3). Scenarios that test the launcher, stage 1 or
  the gate, and want the public door left open, use `e2e_harden_stage1` (`harden_stage1` for the
  `$out`/`$rc` wrapper): `e2e_harden ... -- --skip-tags stage2,stage3`. Scenarios that test the lockdown
  use `e2e_harden` / `harden` as they are.
- `E2E_HARDEN_DOCKER_ARGS="--name x"` (whitespace-split) adds `docker run` arguments to one `e2e_harden`
  call, e.g. a container name so a run started in the background can be stopped.
- `E2E_LAUNCHER=ps1 bash tests/e2e/run.sh 10-launcher` runs the same scenario through `harden.ps1`
  under `pwsh -File` (arguments are translated to `-Password`, `-Key`, ...; the arguments after `--`
  become one string, `-AnsibleArgs '--skip-tags stage2,stage3'`, because pwsh -File refuses a bare
  `--` as a parameter name and `-e` is ambiguous with `-ErrorAction`).
- `e2e_harden_pty <prompt> <answer> ... -- <entrypoint args>` (`harden_pty` for the `$out`/`$rc` wrapper) is
  for what needs a terminal: the guided setup and the questions of a first run. Git Bash has no pty and the
  wrapper's `docker run -it` needs one, so this makes the wrapper's `docker run` itself (repo at `/work`,
  the harness admin key, secrets from the caller's environment, tsclient's network) and runs
  `harden-entrypoint` on a pseudo-terminal inside the container, driven expect-style by a small Python
  script: it waits for each prompt text, then types the answer (never all answers at once: `read -s`
  changes the terminal and can drop what was typed ahead). The wrapper script is bypassed for these cases
  only. The arguments after `--` are the entrypoint's (`[host] [--password] [--first-run] ...`), not the
  wrapper's. Output is what a user sees (silently typed answers are not echoed); exit 98 = a prompt never
  came (`E2E_PTY_PROMPT_TIMEOUT`, seconds, default 120), 99 = the program ended with answers left over.
  `E2E_SHOW=1` makes `15-setup` print each transcript.
- `E2E_NODE_NAME` (default `target`) names the headscale node the tailnet helpers look for, for a scenario
  whose inventory calls the server something else (the guided setup's default name is `server1`).
- `e2e_write_inventory [key=value ...]` writes `.work/inventory/hosts.yml` with the host `target`
  (public address, `root`, admin `deploy`, the harness admin public key, Headscale login server);
  `key=value` overrides or adds keys (a value starting with `[` is raw YAML, else a string).
  The launcher is pointed at it with `HARDEN_INVENTORY`, and at `.work/state` with `HARDEN_STATE_DIR`.
  By default the optional hardening is off (`os_baseline_upgrade_packages`, the two
  `os_baseline_require_*`, and the five `*_enabled` toggles are all `false`), so scenarios 10 to 30
  stay fast and focused; scenario 40 switches roles on explicitly.
- `e2e_write_secrets_vault <password> key=value ...` writes `.work/secrets.yml` (the launcher is
  pointed at it with `HARDEN_SECRETS`; without the file there are no secrets) encrypted with
  `ansible-vault` inside the runner image. The vault password reaches the launcher as
  `HARDEN_VAULT_PASSWORD` from the caller's environment. Never create a `secrets.yml` in the repo
  root for a test.
- `e2e_run_alert <send|refuse>` runs the installed alert script on the target with the network call
  replaced: `send` prints the request, `refuse` fails the way a refused post does.
- `e2e_reset_target [base_image]` also takes a base image (default `ubuntu:24.04`, one image tag per
  base) and wipes `.work/state`, since a fresh server has no launcher state and new host keys.

### Probing the target from outside

- `e2e_target_listen <port>` starts a TCP listener on the target (it dies with the container), so "is
  this port publicly reachable?" has something to answer.
- `assert_public_port_open <port>` / `assert_public_port_closed <port>`: a connection attempt from the
  client to the target's public address (`172.31.250.10`).
- `assert_tailnet_port_open <port>` / `assert_tailnet_port_closed <port>`: the same to the target's
  tailnet address.
- `assert_public_ssh_password_refused`: root with the password on the public address is turned away
  (the port may be open). `e2e_tailnet_ssh_password <user> <password> [cmd]` tries a password login
  over the tailnet and prints ssh's output.

### Tailnet switches

Three helpers change what the tailnet does, for the cases that need it. Their effect is undone by
`e2e_up`, so a scenario that dies half way cannot poison the next one.

- `e2e_block_control_machine` / `e2e_unblock_control_machine`: the tailnet's access policy. Headscale
  runs with `policy.mode: database`, and `headscale policy set -f` loads one of
  `headscale/policies/*.json` (block-all = no rule accepts anything; allow-all). Unblocking waits
  until the control machine reaches the target on port 22 again. `e2e_up` always loads allow-all.
- `e2e_node_expiry <duration|0>`: nodes registered from now on get a key that expires after the
  duration (`180d`), as untagged nodes do on Tailscale SaaS. Headscale reads `node.expiry` at start
  only, so this recreates the headscale container with `HEADSCALE_NODE_EXPIRY` (volumes kept) and
  waits for the control machine to reconnect. `e2e_up` always recreates it at 0 (never).

Scenarios must not read from stdin: `e2e_target` and `e2e_client` run `docker ... -i`, which would
swallow the caller's stdin (for example inside a `while read` loop).

### The target image's apt cache

`target/Dockerfile` bakes the `.deb` files of what the playbook installs into the target image's
`/var/cache/apt/archives` (stage `apt-seed`, list in `target/apt-seed-packages.txt`: python3 and sudo
for Debian, tailscale, unattended-upgrades, ufw, fail2ban and python3-systemd, crowdsec and its firewall
bouncer; plus what `apt-get dist-upgrade` would bring, and the previous tailscale version that
scenario 40 downgrades to). The seed stage adds the Tailscale and CrowdSec repositories to download from
them; only the `.deb` files are copied to the final image. The server is still fresh to the playbook:
no package installed, no repository or key configured, no package lists (it still runs `apt-get update`),
python3 and sudo absent on Debian. `docker-clean` (a container-image file that empties the archive cache
after every apt run; a real server has none) is removed, so apt finds the files and skips the download.
When a repository has a newer version than the cached one, apt downloads it as before: a stale cache is
slower, never wrong.

- It is built with the image, once per base, and kept by Docker's layer cache; `e2e_reset_target` does not
  rebuild it. Editing the `Dockerfile` or `apt-seed-packages.txt` rebuilds the seed.
- Refresh it (new package versions upstream) with `E2E_TARGET_SEED_REFRESH=$(date +%F) bash tests/e2e/run.sh`.
  Any new value redoes the download for the bases the run uses.
- The target installs the newest tailscale its repository has. Keep tsclient's image
  (`docker-compose.yml`) at that version or newer: headscale v0.29.7 tells each node that every peer
  has the viewer's own capability version, so a newer target turns on handshake features the older
  client lacks and the tailnet carries no traffic (seen with a 1.106 target and a 1.104 client:
  "client cannot open tcp/22" in `00-harness`).
- A package a role installs that is missing from `apt-seed-packages.txt` is simply downloaded at run time.
  Add it when a role gets a new package. See what a run still downloads: `apt-get install` on the target
  prints `Need to get X MB/Y MB of archives` with X the part that is not cached.

### Pipes

Never end a pipe from `e2e_target`/`e2e_client` with an early-exiting reader (`| grep -q`, `| head`,
`awk '...exit'`): under `pipefail` the check can fail intermittently, because the reader leaves while
`docker exec` is still writing. Capture the output first (`conf="$(e2e_target sshd -T)"`), then test the
copy (`grep -qx '...' <<<"$conf"`). Pipes inside `e2e_target sh -c '...'` run in the target's shell and are fine.

## What it cannot simulate

- A real provider network: no provider firewall, no console, no cloud-init, no reboot of a VM (scenario 40 restarts the container, which starts systemd and every unit again but boots no kernel).
  `e2e_reset_target` recreates a container, not a machine.
- A NAT between the nodes, or Tailscale's own relays: the nodes share one network and use headscale's
  relay. Whether a real NAT leaves the path to a locked-down server on a relay is not shown.
- Kernel-level behaviour that differs from a VM: the target shares the Docker host kernel
  (privileged container), so sysctl, modules, AppArmor and auditd results reflect that kernel.
  Found on Docker Desktop (WSL2 kernel), each by trying it on the target:
  - `auditd` cannot run: it exits with "Error sending status request (Operation not permitted)" and
    "Unable to set initial audit startup state to 'enable', exiting" (the audit subsystem is not
    namespaced). Scenario 40 leaves `auditd_enabled` false; that role is not exercised here.
  - AppArmor is absent (`/sys/module/apparmor/parameters/enabled` is `N`), so
    `os_baseline_require_apparmor` is false in the harness.
  - `systemd-timesyncd` is skipped inside containers (`ConditionVirtualization=!container`) and the
    clock is then never reported synchronized (`NTPSynchronized=no`), so
    `os_baseline_require_time_sync` is false in the harness.
  What does work and is tested: the sysctl keys, `iptables`/`ipset` (CrowdSec's bouncer, fail2ban's
  ufw action, `DOCKER-USER`), journald, and IPv6 switched off.
- Tailscale SaaS behaviour. headscale hands out nodes without key expiry by default
  (`Self.KeyExpiry` absent); SaaS sets one for untagged nodes (`e2e_node_expiry` imitates that).
  Device approval, tags and the admin console are not simulated.
- NAT and MTU: all nodes share one flat L2 network, so direct paths always work and the tailnet
  MTU problem (1500 vs 1280) is not exercised across a real internet path.
- DNS: the headscale config pushes no DNS settings (MagicDNS off).
