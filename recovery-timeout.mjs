// recovery-timeout.mjs — FLOP channel recovery for the VPS (keystore-based).
//
// Modes:
//   node recovery-timeout.mjs --show <0x...>      -> print one channel's state as JSON
//                                                    (single storage query; a full
//                                                    entries() scan is far too slow)
//   node recovery-timeout.mjs --timeout <0x...>   -> submit computeChannel.timeout(id),
//                                                    wait finalized, print result JSON
//
// Signs with the ENCRYPTED CLI keystore in $FLOP_HOME (default ~/flop-agent):
// wallet.json + wallet.password. The plaintext mnemonic wallet is never
// needed on the VPS. Secrets are never printed.
import { ApiPromise, WsProvider, Keyring } from '@polkadot/api';
import { cryptoWaitReady } from '@polkadot/util-crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const DIR = process.env.FLOP_HOME || path.join(os.homedir(), 'flop-agent');
const EXPECTED = '5EZHiwMhEJc976bainudcyx34fRwA9zJHTBmQKpEoCFFrJ38';
const RPC = 'wss://testnet.flop.network';

const mode = process.argv[2];
const arg = process.argv[3];
if (!['--show', '--timeout'].includes(mode) || !/^0x[0-9a-fA-F]{64}$/.test(arg || '')) {
  console.error('usage: recovery-timeout.mjs --show <channelId> | --timeout <channelId>');
  process.exit(2);
}

await cryptoWaitReady();
const keyring = new Keyring({ type: 'sr25519', ss58Format: 42 });
const keystore = JSON.parse(fs.readFileSync(path.join(DIR, 'wallet.json'), 'utf8'));
const password = fs.readFileSync(path.join(DIR, 'wallet.password'), 'utf8').trim();
const pair = keyring.addFromJson(keystore);
pair.decodePkcs8(password);
if (pair.address !== EXPECTED) { console.error('KEYSTORE ADDRESS MISMATCH'); process.exit(1); }
pair.lock(); // re-decoded only inside the --timeout path below via a fresh pair

const api = await ApiPromise.create({ provider: new WsProvider(RPC, 1000) });

if (mode === '--show') {
  const val = await api.query.computeChannel.channels(arg);
  if (val.isNone) { console.log(JSON.stringify({ channel: arg, state: 'gone' })); await api.disconnect(); process.exit(0); }
  const j = val.toJSON();
  if (j.agent !== EXPECTED) { console.log(JSON.stringify({ channel: arg, state: 'not-ours' })); await api.disconnect(); process.exit(1); }
  const state = j.state && typeof j.state === 'object' ? Object.keys(j.state)[0] : String(j.state);
  console.log(JSON.stringify({ channel: arg, state, openedAt: j.openedAt, escrow: j.escrow }));
  await api.disconnect();
  process.exit(0);
}

// --timeout: fresh unlocked pair for signing.
const signer = keyring.addFromJson(keystore);
signer.decodePkcs8(password);
const before = await api.query.computeChannel.channels(arg);
if (before.isNone) { console.log(JSON.stringify({ ok: true, note: 'channel already gone' })); await api.disconnect(); process.exit(0); }
const st = before.toJSON().state;
if (!JSON.stringify(st).includes('open')) {
  console.log(JSON.stringify({ ok: false, note: 'channel not Open', state: st }));
  await api.disconnect(); process.exit(1);
}
await new Promise((resolve, reject) => {
  let done = false;
  api.tx.computeChannel.timeout(arg).signAndSend(signer, ({ status, events, dispatchError, txHash }) => {
    if (dispatchError) {
      let msg = dispatchError.toString();
      if (dispatchError.isModule) {
        const m = api.registry.findMetaError(dispatchError.asModule);
        msg = `${m.section}.${m.name}`;
      }
      console.log(JSON.stringify({ ok: false, stage: 'dispatch', error: msg }));
    }
    if (status.isFinalized && !done) {
      done = true;
      const failed = events.some(({ event }) => api.events.system.ExtrinsicFailed.is(event));
      console.log(JSON.stringify({ ok: !failed, tx: txHash.toString(), block: status.asFinalized.toString() }));
      failed ? reject(new Error('extrinsic failed')) : resolve();
    }
  }).catch(reject);
});
const after = await api.query.computeChannel.channels(arg);
console.log(JSON.stringify({ channel_after: after.isNone ? 'gone' : after.toJSON().state }));
await api.disconnect();
