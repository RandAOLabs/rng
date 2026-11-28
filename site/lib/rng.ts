import { bls12_381 as bls } from "@noble/curves/bls12-381.js";
import { env } from "cloudflare:workers";
import { findRound, httpReader } from "../../lib/js/history";
import { DEFAULT_PRICES, DEPLOY } from "./docs-content.generated";
import {
  atoms, fairShardKey, isAddress, openSessions, parseConsumers, parseRandStatus, parseTimelock,
  publishedValue, spentAtoms, tokenBalanceKey, topAccounts,
} from "./balances";
import consumerList from "./consumers.json" with { type: "json" };
export { deriveBytes, fastRequestValue } from "../../lib/js/derive";

const encoder = new TextEncoder();

export type Member = { address: string; index: number; "public-key"?: string };
// `derivation` names the per-request rule (lib/js/derive.ts fastRequestValue); absent: v1.
export type Round = { signature: string; value: string; signers: string[]; derivation?: string };
export type BeaconInfo = {
  committee: Member[];
  groupKey: string;
  pendingCount: number;
  price: { beacon: number; fast?: number }; // `beacon` is the fast tier's internal id
  protocolAccrued: number;
  round: number;
  threshold: number;
  token: string;
  unit: number;
  verification: "attestations" | "device";
};
type BeaconState = { self: string; rounds: Record<string, Round> };
type AccountBeaconState = BeaconState & { balances: Record<string, number> };
type TokenInfo = { Denomination: string; Ticker: string };

export function networkConfig() {
  const node = env.RNG_NODE_URL;
  const beacon = env.RNG_BEACON_ID;
  const token = env.RNG_TOKEN_ID;
  if (!node || !beacon || !token) throw new Error("RNG network configuration is incomplete");
  return { node: node.replace(/\/$/, ""), beacon, token, label: env.RNG_NETWORK_LABEL || "Testnet" };
}

export function extendedNetworkConfig() {
  const cfg = networkConfig();
  // The fair process from deploy/v3-main.json only when this site runs on that token.
  const fair = env.RNG_FAIR_ID || (cfg.token === DEPLOY.token ? DEPLOY.fair : "");
  return { ...cfg, anyHonest: env.RNG_ANYHONEST_ID || "", dao: env.RNG_DAO_ID || "", fair };
}

/**
 * Live prices for rng_request_templates, read from each process; a process
 * that cannot be read falls back to the genesis defaults (deploy/), and the
 * result says which.
 */
export async function getLivePrices() {
  const cfg = extendedNetworkConfig();
  const read = <T,>(pid: string, key: string) => pid
    ? readJson<T>(`${cfg.node}/${pid}~process@1.0/now/${key}`).catch(() => null) : Promise.resolve(null);
  const [fast, anyHonest, fair] = await Promise.all([
    read<{ price?: { fast?: number; beacon?: number }; unit?: number }>(cfg.beacon, "beaconinfo"),
    read<{ priceSchedule?: { request: number; subscription: number; subscriptionRounds: number }; unit?: number }>(cfg.anyHonest, "beaconinfo"),
    read<{ requestPriceAtoms?: number }>(cfg.fair, "fairinfo"),
  ]);
  const unit = Number(anyHonest?.unit ?? fast?.unit ?? DEFAULT_PRICES.unit);
  const fastPrice = fast?.price?.fast ?? fast?.price?.beacon;
  const schedule = anyHonest?.priceSchedule;
  return {
    unit,
    fast: { request: Number(fastPrice ?? DEFAULT_PRICES.fast.request) },
    anyHonest: {
      request: Number(schedule?.request ?? DEFAULT_PRICES.anyHonest.request),
      subscription: Number(schedule?.subscription ?? DEFAULT_PRICES.anyHonest.subscription),
      subscriptionRounds: Number(schedule?.subscriptionRounds ?? DEFAULT_PRICES.anyHonest.subscriptionRounds),
    },
    fairRequestAtoms: Number(fair?.requestPriceAtoms ?? DEFAULT_PRICES.anyHonest.request * unit),
    source: { fast: fastPrice != null ? "live" : "default", anyHonest: schedule ? "live" : "default",
      fair: fair?.requestPriceAtoms != null ? "live" : "default" },
  };
}

async function readJson<T>(url: string, accept = "application/ao"): Promise<T> {
  // HyperBEAM's `application/json` codec wraps process bodies in
  // `{ "ao-result": "body", body: "..." }`. The AO representation returns
  // the process/device JSON itself, which is the stable shape callers need.
  const response = await fetch(url, { cache: "no-store", headers: { accept }, signal: AbortSignal.timeout(8_000) });
  if (!response.ok) throw new Error(`HyperBEAM returned HTTP ${response.status}`);
  return response.json() as Promise<T>;
}

// One read of the beacon serves every viewer for a moment: each open page polls
// on three lanes, and every poll fans out to several node reads and proofs.
let anyHonestCache: { at: number; value: Promise<unknown> } | null = null;
export function getAnyHonestStatus() {
  if (anyHonestCache && Date.now() - anyHonestCache.at < 300) return anyHonestCache.value;
  const value = readAnyHonestStatus();
  anyHonestCache = { at: Date.now(), value };
  value.catch(() => { anyHonestCache = null; });
  return value;
}

async function readAnyHonestStatus() {
  const cfg = extendedNetworkConfig();
  if (!cfg.anyHonest) return { configured: false, status: "not-deployed" };
  const base = `${cfg.node}/${cfg.anyHonest}~process@1.0/now`;
  type Output = { y: string; via: "reveal" | "crack"; alpha?: string; proof?: string };
  // v3 round records list each paid request's value (`requests`); v2 has only a count.
  type Request = { requester: string; requestId: string; value: string };
  type Record = { T: number; h: string; commits: { [address: string]: string };
    outputs: { [address: string]: Output }; value: string; opened?: number; finalizedAt?: number;
    requests?: Request[] | { [key: string]: never } };
  type Info = { round: number; unit: number; validators: Array<{ suspended?: boolean; exiting?: boolean }>;
    foundationReserveAtoms: string; treasuryAtoms: string; activeSubscriptions: number;
    priceSchedule: { round: number; request: number; subscription: number; subscriptionRounds: number; crackBounty: number } };
  type State = { rounds: { [round: string]: Record } };
  type Recent = Array<{ round: number; value: string; opened?: number; finalizedAt?: number }>;
  const info = await readJson<Info>(`${base}/beaconinfo`);
  // A lua-patch@1.0 beacon publishes each finalized round in its own key and
  // checkpoints the full state only now and then; older beacons publish the
  // rounds inside timelockstate on every message.
  // Rounds finalize faster than these reads complete, so the key for
  // `info.round' usually already holds a newer round: read all eight and show
  // the newest. Only a beacon without them falls back to its checkpointed state.
  const [slots, recentKey] = await Promise.all([
    Promise.all(Array.from({ length: 8 }, (_, i) =>
      readJson<Record & { round: number }>(`${base}/beaconround-${i}`).catch(() => null))),
    readJson<Recent>(`${base}/beaconrecent`).catch(() => null),
  ]);
  const own = slots.reduce<(Record & { round: number }) | null>(
    (best, r) => r && typeof r.round === "number" && (!best || r.round > best.round) ? r : best, null);
  const state = own && Array.isArray(recentKey) ? null : await readJson<State>(`${base}/timelockstate`);
  const round = own && !state ? own.round : info.round;
  const record = state ? state.rounds[String(round)] : own ?? undefined;
  let proofValid = Boolean(record);
  if (record) {
    const addresses = Object.keys(record.commits).sort();
    // Each output verifies independently, so check them concurrently.
    const checks = await Promise.all(addresses.map(async (address) => {
      const output = record.outputs[address];
      if (!output) return false;
      const url = new URL(`${cfg.node}/~rng@1.0/${output.via === "reveal" ? "verify-reveal" : "verify-crack"}`);
      if (output.via === "reveal") {
        url.searchParams.set("c", record.commits[address]);
        url.searchParams.set("alpha", output.alpha ?? "");
        url.searchParams.set("h", record.h);
      } else {
        url.searchParams.set("x", record.commits[address]);
        url.searchParams.set("t", String(record.T));
        url.searchParams.set("y", output.y);
        url.searchParams.set("proof", output.proof ?? "");
      }
      const result = await readJson<{ valid?: boolean | string; y?: string }>(url.toString(), "application/json");
      return [true, "true"].includes(result.valid ?? false) && result.y === output.y;
    }));
    proofValid = checks.every(Boolean);
    if (proofValid) {
      const ys = addresses.map((address) => record.outputs[address].y).join("|");
      const expected = await sha256Hex(`hyperbeam/rng/any-honest/v1/round|${cfg.anyHonest}|${round}|${ys}`);
      proofValid = expected === record.value;
    }
  }
  // The process keeps its last few finalized rounds; clients use them to fill
  // in rounds that finalized between polls.
  const recent = (state
    ? Object.entries(state.rounds).map(([round, r]) => ({ round: Number(round), value: r.value,
      opened: r.opened, finalizedAt: r.finalizedAt }))
    : [...(recentKey ?? [])])
    .sort((a, b) => b.round - a.round);
  // Wallet requesters read their value here: the beacon sends RNG-Result to processes only.
  const requestRecords = slots.flatMap((r) => r && typeof r.round === "number" && Array.isArray(r.requests) && r.requests.length > 0
    ? [{ round: r.round, value: r.value, requests: r.requests }] : []);
  return { configured: true, ...info, process: cfg.anyHonest, node: cfg.node, round: Math.max(info.round, round),
    latest: record ? { ...record, round } : undefined, recent, requestRecords,
    proofValid, checkedAt: new Date().toISOString() };
}

/**
 * An Any-Honest round past the eight the beacon keeps (beaconround-<r % 8>):
 * read at the slot that finalized it, through timelockhistory or a binary
 * search over slots. A cracked round can finalize after later ones, hence the scan.
 */
export async function findAnyHonestRound(round: number) {
  const cfg = extendedNetworkConfig();
  if (!cfg.anyHonest) throw new Error("the Any-Honest beacon is not deployed");
  return findRound<{ round: number; value: string; requests?: unknown }>(httpReader(cfg.node, cfg.anyHonest), {
    round, indexKey: "timelockhistory", keys: (r) => [`beaconround-${r % 8}`, "beaconabandoned"], scan: 64 });
}

// The RNG DAO is a YapDAO stake-dao/1 process (docs/PERMISSIONLESS.md). It
// publishes `daoinfo`, `proposals` and `stake-<address>`; voting happens in Yap.
export async function getGovernanceStatus() {
  const cfg = extendedNetworkConfig();
  if (!cfg.dao) return { configured: false, status: "not-deployed", proposals: [] };
  const base = `${cfg.node}/${cfg.dao}~process@1.0/now`;
  const [info, proposals] = await Promise.all([
    readJson<Record<string, unknown>>(`${base}/daoinfo`).catch(() => null),
    readJson<unknown[]>(`${base}/proposals`).catch(() => []),
  ]);
  if (!info || info.Standard !== "stake-dao/1") {
    return { configured: false, status: "not-stake-dao", process: cfg.dao, proposals: [] };
  }
  return { configured: true, status: info.Configured === true ? "configured" : "unconfigured",
    process: cfg.dao, node: cfg.node, beacon: cfg.anyHonest, info, proposals: Array.isArray(proposals) ? proposals : [] };
}

export async function getDaoStake(address: string) {
  if (!/^[A-Za-z0-9_-]{43}$/.test(address)) throw new Error("address must be a 43-character AO address");
  const cfg = extendedNetworkConfig();
  if (!cfg.dao) throw new Error("the DAO is not deployed");
  const stake = await readJson<Record<string, unknown>>(`${cfg.node}/${cfg.dao}~process@1.0/now/stake-${address}`).catch(() => null);
  return { address, stake: stake ?? { active: "0", cooling: "0", releaseAt: 0, lockedUntil: 0, votes: {} } };
}

export async function sha256Hex(bytes: Uint8Array | string) {
  const input = typeof bytes === "string" ? encoder.encode(bytes) : bytes;
  const digest = new Uint8Array(
    await crypto.subtle.digest("SHA-256", input as unknown as BufferSource),
  );
  return Array.from(digest, (value) => value.toString(16).padStart(2, "0")).join("");
}

export function verifySignature(publicKey: string, message: string, signature: string) {
  const sigs = bls.longSignatures;
  return sigs.verify(
    bls.G2.Point.fromHex(signature),
    sigs.hash(encoder.encode(message)),
    bls.G1.Point.fromHex(publicKey),
  );
}

export async function getNetworkStatus(requestedRound?: number) {
  const cfg = networkConfig();
  const processBase = `${cfg.node}/${cfg.beacon}~process@1.0/now`;
  const tokenBase = `${cfg.node}/${cfg.token}~process@1.0/now`;
  const [info, state, tokenInfo] = await Promise.all([
    readJson<BeaconInfo>(`${processBase}/beaconinfo`),
    readJson<BeaconState>(`${processBase}/beaconstate`),
    readJson<TokenInfo>(`${tokenBase}/tokeninfo`),
  ]);
  const roundNumber = requestedRound ?? info.round;
  const denomination = 10 ** Number(tokenInfo.Denomination || 0);
  // The fast tier is on-demand: until its first paid request there is no round.
  if (!(roundNumber >= 1)) {
    return {
      node: cfg.node, network: cfg.label, beacon: cfg.beacon, token: cfg.token, round: 0, latestRound: info.round,
      threshold: info.threshold, committeeSize: info.committee.length, committee: info.committee,
      price: info.price.fast ?? info.price.beacon, unit: info.unit, pending: info.pendingCount,
      verificationMode: info.verification, nativeVerification: info.verification === "device",
      groupKey: info.groupKey, message: null, slot: null, signature: null, value: null, derivation: null, signers: [],
      signatureValid: null, valueValid: null, verified: null,
      tokenInfo: { ticker: tokenInfo.Ticker, denomination }, checkedAt: new Date().toISOString(),
    };
  }
  // The state keeps the last few rounds; older ones are read at the slot that
  // finalized them (beaconhistory, else a binary search over slots).
  let round: Round & { groupKey?: string } | undefined = state.rounds[String(roundNumber)];
  let slot: number | null = null;
  if (!round) {
    const found = await findRound<Round & { groupKey?: string }>(httpReader(cfg.node, cfg.beacon), {
      round: roundNumber, indexKey: "beaconhistory", keys: () => ["beaconround", "beaconabandoned"] });
    if (!found) throw new Error(`round ${roundNumber} was not found in the beacon's history`);
    if (found.abandoned) throw new Error(`round ${roundNumber} was abandoned: its requests were refunded`);
    round = found.record;
    slot = found.slot;
  }
  const message = `hyperbeam/rng/v1|${state.self}|${roundNumber}`;
  const expectedValue = await sha256Hex(`hyperbeam/rng/v1/round|${message}|${round.signature.toLowerCase()}`);
  // A historical round verifies under the group key it was signed with.
  const groupKey = round.groupKey ?? info.groupKey;
  let signatureValid = false;
  try { signatureValid = verifySignature(groupKey, message, round.signature); } catch { signatureValid = false; }
  return {
    node: cfg.node, network: cfg.label,
    beacon: cfg.beacon,
    token: cfg.token,
    round: roundNumber,
    latestRound: info.round,
    threshold: info.threshold,
    committeeSize: info.committee.length,
    committee: info.committee,
    price: info.price.fast ?? info.price.beacon,
    unit: info.unit,
    pending: info.pendingCount,
    verificationMode: info.verification,
    nativeVerification: info.verification === "device",
    groupKey,
    message,
    slot,
    signature: round.signature,
    value: round.value,
    derivation: round.derivation ?? null,
    signers: round.signers,
    signatureValid,
    valueValid: expectedValue === round.value,
    verified: signatureValid && expectedValue === round.value,
    tokenInfo: { ticker: tokenInfo.Ticker, denomination },
    checkedAt: new Date().toISOString(),
  };
}

export async function getAccountStatus(address: string) {
  if (!/^[A-Za-z0-9_-]{43}$/.test(address)) throw new Error("address must be a 43-character AO address");
  const cfg = networkConfig();
  const [balances, beacon] = await Promise.all([
    readJson<Record<string, string>>(`${cfg.node}/${cfg.token}~process@1.0/now/${tokenBalanceKey(address)}`),
    readJson<AccountBeaconState>(`${cfg.node}/${cfg.beacon}~process@1.0/now/beaconstate`),
  ]);
  const info = await readJson<BeaconInfo>(`${cfg.node}/${cfg.beacon}~process@1.0/now/beaconinfo`);
  return {
    address,
    tokenBalance: Number(balances[address] ?? 0) / info.unit,
    beaconBalance: Number(beacon.balances[address] ?? 0),
    price: info.price.fast ?? info.price.beacon,
    unit: info.unit,
  };
}

/** A published key, or null when absent (lib/balances.ts publishedValue). */
async function readPublished<T>(node: string, pid: string, key: string, timeoutMs = 10_000): Promise<T | null> {
  try {
    const response = await fetch(`${node}/${pid}~process@1.0/now/${key}`,
      { cache: "no-store", headers: { accept: "application/ao" }, signal: AbortSignal.timeout(timeoutMs) });
    return publishedValue<T>(response.status, await response.text());
  } catch { return null; }
}

type Purse = Array<{ n: number; price: number; sub: number }>;

/** Everything `address` holds or has prepaid across the RNG processes. Atoms are decimal strings. */
export async function getBalances(address: string) {
  if (!isAddress(address)) throw new Error("address must be a 43-character AO address");
  const cfg = extendedNetworkConfig();
  type Fast = { balances?: Record<string, number>; purses?: Record<string, Purse>; rev?: number };
  type FairAccount = { balance: number; reserved: number; nonce: number };
  type FairSession = { session: string; player: string; status: string; round?: number; committedAt?: number };
  const [prices, bucket, timelock, fast, fairAccounts, fairSessions] = await Promise.all([
    getLivePrices(),
    readPublished<Record<string, string>>(cfg.node, cfg.token, tokenBalanceKey(address)),
    cfg.anyHonest ? readPublished<unknown>(cfg.node, cfg.anyHonest, "timelockstate") : null,
    readPublished<Fast>(cfg.node, cfg.beacon, "beaconstate", 20_000),
    cfg.fair ? readPublished<Record<string, FairAccount>>(cfg.node, cfg.fair, fairShardKey("accounts", address)) : null,
    cfg.fair ? readPublished<Record<string, FairSession[]>>(cfg.node, cfg.fair, fairShardKey("sessions", address)) : null,
  ]);
  const unit = BigInt(prices.unit);
  const t = timelock ? parseTimelock(timelock) : null;
  const account = fairAccounts?.[address];
  const sessions = Array.isArray(fairSessions?.[address]) ? openSessions(fairSessions[address]) : [];
  return {
    address, unit: prices.unit,
    token: { atoms: bucket ? atoms(bucket[address]).toString() : null },
    anyHonest: cfg.anyHonest ? {
      process: cfg.anyHonest,
      atoms: t ? (atoms(t.balances[address] ?? 0) * unit).toString() : null,
      purse: t?.purses[address] ?? [],
      subscriptions: (t?.subscriptions ?? []).filter((s) => s.subscriber === address),
      checkpoint: t ? { rev: t.rev, round: t.round } : null,
      price: prices.anyHonest,
    } : null,
    fast: {
      process: cfg.beacon,
      atoms: fast ? (atoms(fast.balances?.[address] ?? 0) * unit).toString() : null,
      purse: fast?.purses?.[address] ?? [],
      price: prices.fast,
    },
    fair: cfg.fair ? {
      process: cfg.fair,
      account: account ? { balance: atoms(account.balance).toString(), reserved: atoms(account.reserved).toString(), nonce: account.nonce } : null,
      sessions: sessions.map((s) => ({ session: s.session, player: s.player, status: s.status, round: s.round ?? null })),
      requestAtoms: String(prices.fairRequestAtoms),
    } : null,
    checkedAt: new Date().toISOString(),
  };
}

/** The listed consumers' beacon credit and published `randstatus`, and the top accounts by credit. */
export async function getConsumers() {
  const cfg = extendedNetworkConfig();
  const consumers = parseConsumers(consumerList);
  const [prices, timelock, statuses] = await Promise.all([
    getLivePrices(),
    cfg.anyHonest ? readPublished<unknown>(cfg.node, cfg.anyHonest, "timelockstate") : null,
    Promise.all(consumers.map((c) => readPublished<unknown>(c.node, c.process, "randstatus").then(parseRandStatus))),
  ]);
  const unit = BigInt(prices.unit);
  const t = timelock ? parseTimelock(timelock) : null;
  const credit = (who: string) => t ? (atoms(t.balances[who] ?? 0) * unit).toString() : null;
  const labels = new Map<string, string>(consumers.map((c) => [c.process, c.label]));
  if (cfg.fair) labels.set(cfg.fair, "Fair play");
  return {
    unit: prices.unit,
    price: { anyHonest: prices.anyHonest.request, fast: prices.fast.request },
    checkpoint: t ? { rev: t.rev, round: t.round } : null,
    rows: consumers.map((c, i) => {
      const status = statuses[i];
      const price = status?.beacon === cfg.beacon ? prices.fast.request : prices.anyHonest.request;
      return { ...c, atoms: credit(c.process), status,
        spent: status?.source === "randao" ? spentAtoms(status.requests, price, prices.unit).toString() : null };
    }),
    top: t ? topAccounts(t.balances, 20).map((r) => ({ account: r.account, label: labels.get(r.account) ?? null,
      atoms: (BigInt(r.credit) * unit).toString() })) : [],
    checkedAt: new Date().toISOString(),
  };
}
