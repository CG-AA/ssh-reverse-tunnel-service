# SSH reverse-tunnel deployment kit

Machine-agnostic deployment of a reverse SSH tunnel for any Ubuntu-based host
(systemd >= 240, i.e. Ubuntu 20.04+). One hardened systemd unit that is
**byte-identical on every machine**; everything site-specific lives in
`/etc/default/ssh-reverse-tunnel` plus a tiny `User=` drop-in, both written by
`install.sh`.

Plain `ssh` supervised by systemd — no autossh
(see [Why plain ssh, not autossh](#why-plain-ssh-not-autossh)). By default the
tunnel lands on the **gateway's loopback** (`127.0.0.1:<port>`): you reach the
machine by jumping through the gateway, and nothing is exposed to the internet
(see [Connecting to a tunneled machine](#connecting-to-a-tunneled-machine)).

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

3. **Paste the printed `restrict,...` line** into
   `~tunneler/.ssh/authorized_keys` on the gateway. The service is already
   retry-looping (10 s interval) and connects as soon as the key is accepted.

Verify: `systemctl status ssh-reverse-tunnel` locally,
`ss -tlnp | grep :<port>` on the gateway, then
`ssh -J <you>@<gw-host> -p <port> <user>@127.0.0.1` from anywhere — or set up
the [config alias](#connecting-to-a-tunneled-machine) and just `ssh <host>`.

## Gateway one-time setup

- A `tunneler` user exists (normal user with a locked password is fine).
- `AllowTcpForwarding yes` (the OpenSSH default). With the default loopback
  bind, that's it — no other sshd_config changes needed.
- Only if a client uses `--bind-addr 0.0.0.0`: `GatewayPorts clientspecified`
  (or `yes`) in the gateway's `sshd_config` — without it the bind silently
  lands on the gateway's 127.0.0.1 anyway.
- The printed `authorized_keys` options make each tunnel key single-purpose:
  `restrict` disables everything, `port-forwarding` re-enables forwarding,
  `permitlisten` pins the key to exactly its claimed port, and `permitopen`
  pins outbound forwards to a dead end — so a stolen tunnel key can't open
  shells, grab another machine's port, or pivot through the gateway.

## Connecting to a tunneled machine

With the default loopback bind, connect by jumping through the gateway with
**your own** gateway account (the tunneler key is listen-only and cannot be
used as the jump). Add to `~/.ssh/config` on the machine you connect *from* —
`install.sh` prints this snippet pre-filled:

```
Host example-host-a
    HostName 127.0.0.1          # loopback ON the gateway, not your machine
    Port 2222                   # the claimed tunnel port
    User alice                  # your account on the tunneled machine
    IdentityFile ~/.ssh/your_key_for_example-host-a
    ProxyJump gateway

Host gateway
    HostName gw.example.com
    User you                    # your own gateway account
```

Then simply `ssh example-host-a`.

**Exposure tradeoff:** the default keeps each tunneled sshd reachable only by
people who can already log into the gateway. `--bind-addr 0.0.0.0` instead
exposes the port to anything that can reach the gateway (direct
`ssh -p <port> <user>@<gw-host>`, no jump) — it requires
`GatewayPorts clientspecified` on the gateway; weigh the exposure before
using it.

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

## Limitations

One tunnel per client host: the unit name, env file, and key path are fixed
(`ssh-reverse-tunnel.service`, `/etc/default/ssh-reverse-tunnel`,
`~/.ssh/tunnel_<hostname>_ed25519`). If you ever need several tunnels from one
machine, a templated `ssh-reverse-tunnel@.service` with per-instance env files
is the natural extension point.

## Uninstall

```bash
sudo ./ssh-reverse-tunnel-service/uninstall.sh              # keeps the key pair
sudo ./ssh-reverse-tunnel-service/uninstall.sh --purge-key  # removes it too
```

Stops and disables the service, then removes the unit, the `User=` drop-in,
and the env file. Gateway-side cleanup is manual (the script prints
reminders): delete this machine's line from `~tunneler/.ssh/authorized_keys`
and free the port in your registry.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Start fails with assert on `10-user.conf` | `User=` drop-in missing — re-run `install.sh` |
| `Permission denied (publickey)` loop in journal | pubkey not yet in the gateway's `authorized_keys` (step 3) |
| Client IP banned by the gateway (fail2ban/sshguard) | the 10 s retry loop fails auth until step 3 is done — paste the key promptly, or whitelist the client IP first |
| `remote port forwarding failed` | port collision on the gateway — check your [PORTS.md](./PORTS.md) |
| `Host key verification failed` | known_hosts not seeded (e.g. `--skip-keyscan`) — re-run `install.sh` or `ssh-keyscan -H <gw> >> ~/.ssh/known_hosts` |
| Restarts every ~40 s, `Connection timed out` in journal | gateway unreachable — `ConnectTimeout=30` + `RestartSec=10` cycling as designed |
| Tunnel up but direct `ssh -p <port> <gw-host>` is refused | expected with the default loopback bind — use the [ProxyJump config](#connecting-to-a-tunneled-machine); direct access needs `--bind-addr 0.0.0.0` + `GatewayPorts clientspecified` |
