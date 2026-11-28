import test from "node:test";
import assert from "node:assert/strict";

// A browser with storage and events, and Wander injected late.
const store = new Map();
const target = new EventTarget();
const PERMS = ["ACCESS_ADDRESS", "ACCESS_PUBLIC_KEY", "SIGN_TRANSACTION"];
const wander = {
  granted: false, address: "addr-one", prompts: 0,
  async connect() { this.prompts += 1; this.granted = true; },
  async disconnect() { /* a wallet that does not revoke: the site must still remember */ },
  async getPermissions() { return this.granted ? PERMS : []; },
  async getActiveAddress() { return this.address; },
};
globalThis.window = Object.assign(target, {
  localStorage: { getItem: (k) => store.get(k) ?? null, setItem: (k, v) => store.set(k, String(v)) },
});

const { connectWallet, disconnectWallet, followWallet, restoreWallet } = await import("../lib/wallet.ts");
const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

test("a Wander that arrives after load is followed, never prompted", async () => {
  wander.granted = true;
  const seen = [];
  const stop = followWallet((a) => seen.push(a));
  await tick();
  window.arweaveWallet = wander;
  window.dispatchEvent(new Event("arweaveWalletLoaded"));
  await tick(); await tick();
  stop();
  assert.deepEqual(seen, [null, "addr-one"]);
  assert.equal(wander.prompts, 0);
});

test("an account switch is followed, and only the latest check reports", async () => {
  const seen = [];
  const stop = followWallet((a) => seen.push(a));
  await tick();
  wander.address = "addr-two";
  window.dispatchEvent(new Event("walletSwitch"));
  window.dispatchEvent(new Event("walletSwitch"));
  await tick(); await tick();
  stop();
  assert.deepEqual(seen, ["addr-one", "addr-two"]);
});

test("a disconnect is remembered even while Wander still grants", async () => {
  await disconnectWallet();
  assert.equal(wander.granted, true);
  assert.equal(await restoreWallet(), null);
  const seen = [];
  const stop = followWallet((a) => seen.push(a));
  window.dispatchEvent(new Event("walletSwitch"));
  await tick(); await tick();
  stop();
  assert.ok(seen.length > 0 && seen.every((a) => a === null));
});

test("Connect after a disconnect restores again", async () => {
  assert.equal(await connectWallet(), "addr-two");
  assert.equal(await restoreWallet(), "addr-two");
});
