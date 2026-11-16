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

## Run

Needs Docker (Linux engine) and bash; works from Git Bash on Windows and from Linux.

```bash
bash tests/e2e/run.sh                # every scenarios/NN-*.sh, each in its own bash process
bash tests/e2e/run.sh 00-harness     # selected scenarios
```

| Scenario | Proves |
| --- | --- |
| `00-harness` | the harness itself: systemd, the runner image, a tailnet join, tailnet SSH, a ufw lockdown, a timer rollback |
| `05-key-expiry` | `tests/unit/key_expiry.yml`: the key-expiry decision on fixtures (needs the image only) |
| `10-launcher` | launcher behaviour: refusals, first contact by password and key, missing Python, unsupported distribution |
| `20-stage1` | stage 1 (admin user, Tailscale, state file, expiry check) and the gate, through the launcher |

Scenarios source `lib.sh`, call `e2e_up` (idempotent) and `e2e_reset_target` (fresh server), then
use the `e2e_*` helpers and `assert_*` checks. `e2e_down` removes the stack, its volumes and
`.work/` (generated keys and state; gitignored). `00-harness` proves the harness itself: systemd,
the runner image, a tailnet join, tailnet SSH, a ufw lockdown and a systemd-timer rollback.

### Driving the real launcher

`e2e_harden <canonical args>` runs `harden.sh` from the repo root against the harness (the launcher
container joins tsclient's network namespace through `HARDEN_DOCKER_ARGS`), so scenarios test the
command a user types. Arguments are harden.sh's: `target [--password] [--key P] [--admin-key P]
[--tailnet-address IP] [-- extra]`. Output and exit status are the launcher's; secrets such as
`HARDEN_SSH_PASSWORD`, `TS_AUTHKEY` (`TS_AUTHKEY=$(e2e_authkey) e2e_harden ...`) and
`HARDEN_ADMIN_PASSWORD` come from the caller's environment. Unless a test passes `--admin-key`, the
harness's own admin key is used (never the developer's `~/.ssh/id_ed25519`).

- `E2E_LAUNCHER=ps1 bash tests/e2e/run.sh 10-launcher` runs the same scenario through `harden.ps1`
  under `pwsh` (arguments are translated to `-Password`, `-Key`, ...).
- `e2e_write_inventory [key=value ...]` writes `.work/inventory/hosts.yml` with the host `target`
  (public address, `root`, admin `deploy`, the harness admin public key, Headscale login server);
  `key=value` overrides or adds keys (a value starting with `[` is raw YAML, else a string).
  The launcher is pointed at it with `HARDEN_INVENTORY`, and at `.work/state` with `HARDEN_STATE_DIR`.
- `e2e_reset_target [base_image]` also takes a base image (default `ubuntu:24.04`, one image tag per
  base) and wipes `.work/state`, since a fresh server has no launcher state and new host keys.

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

## What it cannot simulate

- A real provider network: no provider firewall, no console, no cloud-init, no reboot of a VM.
  `e2e_reset_target` recreates a container, not a machine.
- Kernel-level behaviour that differs from a VM: the target shares the Docker host kernel
  (privileged container), so sysctl, modules, AppArmor and auditd results reflect that kernel.
- Tailscale SaaS behaviour. headscale hands out nodes without key expiry by default
  (`Self.KeyExpiry` absent); SaaS sets one for untagged nodes (`e2e_node_expiry` imitates that).
  Device approval, tags and the admin console are not simulated.
- NAT and MTU: all nodes share one flat L2 network, so direct paths always work and the tailnet
  MTU problem (1500 vs 1280) is not exercised across a real internet path.
- DNS: the headscale config pushes no DNS settings (MagicDNS off).
