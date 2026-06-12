# SSH reverse-tunnel deployment kit

Machine-agnostic deployment of a reverse SSH tunnel for any Ubuntu-based host
(systemd >= 240, i.e. Ubuntu 20.04+). One hardened systemd unit that is
**byte-identical on every machine**; everything site-specific lives in
`/etc/default/ssh-reverse-tunnel` plus a tiny `User=` drop-in, both written by
`install.sh`.

Plain `ssh` supervised by systemd — no autossh
(see [Why plain ssh, not autossh](#why-plain-ssh-not-autossh)).

## New machine in 3 steps

1. **Claim a gateway port** in your port registry ([PORTS.md](./PORTS.md) is a
   template) — ports are shared across all clients on the gateway and collide
   silently.
2. Copy this directory over and install:

   ```bash
   scp -r ssh-reverse-tunnel-service newbox:
   ssh newbox
   sudo ./ssh-reverse-tunnel-service/install.sh --gateway tunneler@<gw-host> --port <claimed-port>
   # --user defaults to the sudo'ing user; see --help for the rest
   ```

3. **Paste the printed `restrict,port-forwarding,permitlisten="..."` line**
   into `~tunneler/.ssh/authorized_keys` on the gateway. The service is already
   retry-looping (10 s interval) and connects as soon as the key is accepted.

Verify: `systemctl status ssh-reverse-tunnel` locally,
`ss -tlnp | grep :<port>` on the gateway, then `ssh -p <port> <you>@<gw-host>`
from anywhere.

## Gateway one-time setup

- A `tunneler` user exists (normal user with a locked password is fine).
- `GatewayPorts clientspecified` (or `yes`) in the gateway's `sshd_config` —
  **required** because the clients bind `0.0.0.0:<port>`; without it the bind
  silently lands on the gateway's 127.0.0.1.
- `AllowTcpForwarding yes` (the OpenSSH default).
- The printed `authorized_keys` options pin each key to exactly its claimed
  port (`permitlisten`) and disable everything else (`restrict`), so a stolen
  tunnel key can't open shells or grab another machine's port.

## Why plain ssh, not autossh

The one autossh feature systemd cannot replicate is its monitor channel — and
tunnel setups like this one disable it anyway (`-M 0`, plus
`AUTOSSH_GATETIME=0`). What's left of autossh is a fork-and-respawn loop,
which is exactly `Restart=always` + `RestartSec=10`. So the unit runs `ssh`
directly:

- **Failure detection is unchanged.** `ServerAliveInterval=30` /
  `ServerAliveCountMax=3` kills a hung session within ~90 s,
  `ExitOnForwardFailure=yes` kills a session whose remote bind was refused,
  and `ConnectTimeout=30` bounds the connect/key-exchange phases (the only
  ones `ServerAlive*` doesn't cover). ssh always *exits*; systemd always
  restarts it — worst-case dead-gateway retry cycle is ~40 s.
- **Observability improves.** Every attempt is a real service start with an
  exit code: `systemctl status` shows `activating (auto-restart)` while the
  tunnel is down, instead of autossh sitting "active (running)" while ssh
  flaps underneath it, and every failure reason lands in
  `journalctl -u ssh-reverse-tunnel`.
- **Lost:** autossh's SIGUSR1 "restart ssh now" (use `systemctl restart`
  instead), and one extra package + supervisor process per tunnel.

## How it stays portable (architecture notes)

- **`User=` is a systemd drop-in** (`/etc/systemd/system/ssh-reverse-tunnel.service.d/10-user.conf`),
  not part of the unit: systemd resolves `User=` *before* `EnvironmentFile=`,
  so it can't be a variable. The drop-in keeps the unit file identical
  everywhere. The unit carries `User=nobody` as a fail-closed placeholder and
  an `AssertPathExists` on the drop-in so a mis-install fails loudly instead of
  running as root.
- **known_hosts is seeded at install time** (`ssh-keyscan`, deduped with
  `ssh-keygen -F`): the unit uses `StrictHostKeyChecking=yes` and sandboxes
  `/home` read-only, so the service can never learn the host key itself.
- **Config lives in `/etc/default/ssh-reverse-tunnel`** (root:root 0600).
  Re-running `install.sh` never overwrites an existing env file or key — only
  the unit and drop-in are rewritten.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Start fails with assert on `10-user.conf` | `User=` drop-in missing — re-run `install.sh` |
| `Permission denied (publickey)` loop in journal | pubkey not yet in the gateway's `authorized_keys` (step 3) |
| `remote port forwarding failed` | port collision on the gateway — check your [PORTS.md](./PORTS.md) |
| `Host key verification failed` | known_hosts not seeded (e.g. `--skip-keyscan`) — re-run `install.sh` or `ssh-keyscan -H <gw> >> ~/.ssh/known_hosts` |
| Restarts every ~40 s, `Connection timed out` in journal | gateway unreachable — `ConnectTimeout=30` + `RestartSec=10` cycling as designed |
| Tunnel up but unreachable from outside | gateway missing `GatewayPorts clientspecified` |

## Publishing this kit

To put your copy on GitHub later (from the repo root):

```bash
gh repo create ssh-reverse-tunnel-service --public --source . --push
```
