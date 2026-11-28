"use client";

type ArweaveWallet = {
  connect(permissions: string[], appInfo?: object): Promise<void>;
  disconnect?(): Promise<void>;
  getPermissions?(): Promise<string[]>;
  getActiveAddress(): Promise<string>;
  signDataItem(item: { data: string; target: string; tags: { name: string; value: string }[] }): Promise<ArrayBuffer>;
};

declare global { interface Window { arweaveWallet?: ArweaveWallet } }

const PERMISSIONS = ["ACCESS_ADDRESS", "ACCESS_PUBLIC_KEY", "SIGN_TRANSACTION"];

export function hasWallet() {
  return typeof window !== "undefined" && Boolean(window.arweaveWallet);
}

export async function connectWallet() {
  const wallet = window.arweaveWallet;
  if (!wallet) throw new Error("Install Wander, then reload this page.");
  await wallet.connect(PERMISSIONS, { name: "RNG Labs Console" });
  remember("wander");
  return wallet.getActiveAddress();
}

/** "wander" once connected here, "off" once disconnected here; null when never chosen. */
const REMEMBER_KEY = "rng-console:wallet";

function remembered(): "wander" | "off" | null {
  try {
    const value = window.localStorage?.getItem(REMEMBER_KEY) ?? null;
    return value === "wander" || value === "off" ? value : null;
  } catch { return null; }
}

function remember(value: "wander" | "off") {
  try { window.localStorage?.setItem(REMEMBER_KEY, value); } catch { /* a full or blocked store must not fail the click */ }
}

/** Forget the wallet here, and keep forgetting it on later loads until Connect. */
export async function disconnectWallet() {
  remember("off");
  await window.arweaveWallet?.disconnect?.().catch(() => undefined);
}

/**
 * The address Wander already grants this site, without ever prompting; null
 * after a disconnect here, with no extension, or with no grant.
 */
export async function restoreWallet(): Promise<string | null> {
  if (typeof window === "undefined" || remembered() === "off") return null;
  const wallet = window.arweaveWallet;
  if (!wallet) return null;
  try {
    const granted = wallet.getPermissions ? await wallet.getPermissions() : [];
    if (!granted.includes("ACCESS_ADDRESS")) return null;
    return await wallet.getActiveAddress();
  } catch { return null; }
}

/** What Wander fires when it arrives late, switches account, or locks and unlocks. */
const WALLET_EVENTS = ["arweaveWalletLoaded", "permawebConnectLoaded", "walletSwitch"];

/**
 * Keep a page level with the wallet: restore it now, silently, and again
 * whenever Wander arrives late, switches account, or locks and unlocks. Only
 * the latest check reports, so a slow older one never puts back an address
 * the wallet has moved away from. Returns the unsubscribe (a useEffect cleanup).
 */
export function followWallet(onChange: (address: string | null) => void): () => void {
  if (typeof window === "undefined") return () => undefined;
  let live = true;
  let latest = 0;
  const check = () => {
    const mine = ++latest;
    void restoreWallet().then((address) => { if (live && mine === latest) onChange(address); });
  };
  for (const event of WALLET_EVENTS) window.addEventListener(event, check);
  check();
  return () => {
    live = false;
    for (const event of WALLET_EVENTS) window.removeEventListener(event, check);
  };
}

export async function sendMessage(node: string, process: string, tags: Record<string, string>, data = "") {
  const wallet = window.arweaveWallet;
  if (!wallet) throw new Error("Connect a wallet first.");
  const signed = await wallet.signDataItem({
    data,
    target: process,
    tags: Object.entries(tags).map(([name, value]) => ({ name, value })),
  });
  const scheduled = await fetch(`${node}/${process}~process@1.0/schedule?codec-device=ans104@1.0`, {
    method: "POST",
    headers: { "content-type": "application/ans104", "accept-bundle": "true" },
    body: new Uint8Array(signed),
  });
  if (!scheduled.ok) throw new Error(`The node refused the message (${scheduled.status}).`);
  const rawSlot = scheduled.headers.get("slot");
  const slot = Number(rawSlot);
  if (!rawSlot || !/^\d+$/.test(rawSlot) || !Number.isSafeInteger(slot)) throw new Error("The node did not return a valid slot.");
  const pushed = await fetch(`${node}/${process}~process@1.0/push&slot=${slot}`);
  if (!pushed.ok) throw new Error(`The node could not deliver the message (${pushed.status}).`);
  const result = await fetch(`${node}/${process}~process@1.0/compute&slot=${slot}/results/output/data`);
  if (!result.ok) throw new Error(`The node could not read the result (${result.status}).`);
  const text = await result.text();
  let reply: unknown = text;
  try { reply = JSON.parse(text); } catch { /* HyperBEAM may return plain text. */ }
  return { slot, reply: reply as Record<string, unknown> };
}
