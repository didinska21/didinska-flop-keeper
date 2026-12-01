# FLOP Testnet — VPS headless package

Purpose: run the FLOP Network Testnet agent (wallet
`5EZHiwMhEJc976bainudcyx34fRwA9zJHTBmQKpEoCFFrJ38`) from Bos's VPS, fully
headless, once a day — one short paid inference session, voucher
verification, and automatic recovery of stuck channels.

## Why the VPS (and why it works headless)

On the Muse VM, every on-chain submission pops a runtime approval card;
if nobody taps it, the settle step times out (this is exactly how the
2026-12-02 03:22 WIB session died after its channel had opened).
The approval card comes from the Muse runtime, **not** from the CLI:

- Evidence from the shipped artifact `@flop-labs/cli@0.10.5`
  (`dist/cli.js`, signer resolution): with `--keystore` given, the CLI
  requires `--password-env` and builds the signer purely from that env
  var — no interactive prompt exists in the `session run` signing path.
  (The package's readline use is its interactive chat mode and a progress
  spinner, not session signing.)
- Therefore on the VPS, `flop ... --keystore wallet.json
  --password-env FLOP_PW session run ...` signs and settles
  non-interactively. The earlier VM runs already proved the same command
  opens a channel on-chain; only the runtime card blocked completion.

## Contents

| File | Role |
|---|---|
| `install.sh` | One-time setup: deps, address verification, read-only checks. No secrets copied, no schedule enabled. |
| `flop-daily.sh` | Daily runner (see flow below). |
| `recovery-timeout.mjs` | `--show <id>` prints one channel's state (single storage query); `--timeout <id>` submits `computeChannel.timeout` (non-delivery refund) signed from the **encrypted keystore** — no plaintext mnemonic on the VPS. |

## Daily flow (`flop-daily.sh`)

1. Lock (flock) so runs never overlap.
2. Recover: the previous run's channel id is kept in `last_channel.txt`.
   If it is still `Open` at daily start it is >20 h old while sessions
   last 300 s → past `max_duration` with no settlement = non-delivery →
   `timeout()` refunds the escrow in full (proven on-chain 2026-12-02:
   0.9 FLOP refunded, event `TimedOutRefunded`). Tracking our own channel
   id avoids a full on-chain channel scan, which is far too slow.
3. Balance + vouchers snapshot (flopscan API).
4. ONE session: miner `5Hmtfq6pvbGLQnjmrcTuQX87anHmXKsS464Y7vAUBBJmhj9y`,
   endpoint `https://edge-01.f.tensormesh.app` (**https:// is mandatory** —
   bare host fails with `Invalid URL`), model `qwen/qwen3-8b`,
   `--max-flop 0.5 --max-tokens 200 --max-duration 300 --via force`,
   rotating real micro-question prompts. Skipped if free balance < 1.2 FLOP.
5. Verify: session JSON saved to `logs/`, settle tx extracted, balance +
   vouchers re-read, everything written to `~/flop-agent/status.json`
   (schema `flop-vps-daily/v1`) and one line to `logs/daily.log`.

## Install on the VPS

```bash
# prerequisites: node >= 18, npm, jq, curl
mkdir -p ~/flop-agent && cd ~/flop-agent
# copy this package's files here, then:
bash install.sh
# place the two secret files (transferred over scp from the Muse VM,
# never via chat/git):  ~/flop-agent/wallet.json  (encrypted keystore, 548 B)
#                       ~/flop-agent/wallet.password (44 B)   -- both chmod 600
bash install.sh   # second run performs the address + read-only verification
```

Expected verification: `keys inspect` address equals
`5EZHiwMhEJc976bainudcyx34fRwA9zJHTBmQKpEoCFFrJ38`, balance ≈ 9.95 FLOP,
channel list empty. **If the address differs: stop, do not proceed.**

First run must be supervised (it spends ≤ 0.5 FLOP testnet):

```bash
~/flop-agent/flop-daily.sh && cat ~/flop-agent/status.json
```

Only after a supervised success, scheduling may be added manually
(NOT enabled by this package):

```cron
# 17 9 * * * /root/flop-agent/flop-daily.sh >/dev/null 2>&1
```

## Security

- Only the encrypted keystore + its password live on the VPS (mode 600,
  dir 700). The plaintext mnemonic wallet never leaves the Muse VM /
  Bos's backup.
- Scripts never print secret contents; the password is only ever read
  into the `FLOP_PW` env var and unset at exit.
- Caps are hard-coded: 0.5 FLOP escrow, 1 session/day, ~1 FLOP floor.

## Open blocker (as of 2026-12-02)

This package was prepared locally because SSH from the Muse VM to the
VPS (`157.66.55.188`, user `root`, key `~/.ssh/id_ed25519`) could not be
established: both port 22 and the provider-allocated port 18005 timed
out through the Muse egress gateway, and the outbound-SSH approval was
not answered in time. To deploy from the VM, Bos needs to approve the
SSH-outbound permission prompt (or set SSH outbound to Allow in
muse.ai → Settings → Permissions → Direct network protocols) and
confirm which port SSH listens on — the VPS sits behind NAT and only
provider-allocated ports are forwarded (18005 was the allocated port in
the 2026-11-17 notes). Alternatively Bos can copy this package to the
VPS himself and run `install.sh`; the keystore files still need a
secure transfer (scp once SSH works, or Bos moves them from the backup
ZIP he already holds).
