// The /balances page's pure parts: where each balance is published, how its
// published shape reads, and the arithmetic the page shows. No network.
export { fairShard, fairShardKey } from "../../lib/js/fair-client";

/** rng-token.lua BALANCE_BUCKETS. */
export const TOKEN_BUCKETS = 256;

/** rng-token.lua balanceBucket: the sum of the address's first four bytes mod 256. */
export function tokenBucket(address: string) {
  let sum = 0;
  for (let i = 0; i < 4 && i < address.length; i++) sum += address.charCodeAt(i);
  return sum % TOKEN_BUCKETS;
}

export const tokenBalanceKey = (address: string) => `balances-${tokenBucket(address)}`;

export const isAddress = (value: string) => /^[A-Za-z0-9_-]{43}$/.test(value);

/** A non-negative integer from a published number or "<integer>" string; anything else is 0. */
export function atoms(value: unknown): bigint {
  if (typeof value === "bigint") return value >= BigInt(0) ? value : BigInt(0);
  if (typeof value === "number") return Number.isSafeInteger(value) && value >= 0 ? BigInt(value) : BigInt(0);
  if (typeof value === "string" && /^\d+$/.test(value)) return BigInt(value);
  return BigInt(0);
}

/** Atoms as RNG with up to six decimals (trailing zeros dropped) and thousands separators. */
export function formatRng(value: bigint | string | number, unit = 1_000_000) {
  const a = atoms(value);
  const u = BigInt(unit);
  const whole = (a / u).toLocaleString("en-US");
  const digits = String(unit).length - 1;
  const frac = (a % u).toString().padStart(digits, "0").replace(/0+$/, "");
  return `${frac ? `${whole}.${frac}` : whole} RNG`;
}

/**
 * A published key's value, or null when the key is absent: a non-2xx status,
 * an empty body, or the node's HTML landing page at 200 (what a node serves
 * for a key a process does not publish).
 */
export function publishedValue<T = unknown>(status: number, text: string): T | null {
  if (status < 200 || status >= 300) return null;
  const body = text.trim();
  if (!body || body.startsWith("<")) return null;
  try { return JSON.parse(body) as T; } catch { return null; }
}

export type Subscription = { key: string; id: string; subscriber: string; startRound: number; endRound: number; active: boolean };
export type PurseBatch = { n: number; price: number; sub: number };
export type Timelock = {
  rev: number | null; round: number | null;
  /** Whole RNG per account. */
  balances: Record<string, number>;
  purses: Record<string, PurseBatch[]>;
  subscriptions: Subscription[];
};

const int = (v: unknown) => typeof v === "number" && Number.isSafeInteger(v) ? v : typeof v === "string" && /^\d+$/.test(v) ? Number(v) : 0;
const obj = (v: unknown): Record<string, unknown> => v && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : {};

/** The Any-Honest beacon's `timelockstate` checkpoint. An empty Lua table arrives as `[]`. */
export function parseTimelock(raw: unknown): Timelock {
  const t = obj(raw);
  const balances: Record<string, number> = {};
  for (const [addr, n] of Object.entries(obj(t.balances))) if (int(n) > 0) balances[addr] = int(n);
  const purses: Record<string, PurseBatch[]> = {};
  for (const [addr, list] of Object.entries(obj(t.purses))) {
    if (Array.isArray(list)) purses[addr] = list.map((b) => ({ n: int(obj(b).n), price: int(obj(b).price), sub: int(obj(b).sub) }));
  }
  const subscriptions = Object.entries(obj(t.subscriptions)).map(([key, s]) => {
    const v = obj(s);
    return { key, id: String(v.id ?? ""), subscriber: String(v.subscriber ?? ""), startRound: int(v.startRound),
      endRound: int(v.endRound), active: v.active === true };
  });
  return { rev: typeof t.rev === "number" ? t.rev : null, round: typeof t.round === "number" ? t.round : null,
    balances, purses, subscriptions };
}

/** The `n` accounts with the most beacon credit, largest first. */
export function topAccounts(balances: Record<string, number>, n = 20) {
  return Object.entries(balances).sort((a, b) => b[1] - a[1] || (a[0] < b[0] ? -1 : 1)).slice(0, n)
    .map(([account, credit]) => ({ account, credit }));
}

export type RandStatus = { source: "local" | "randao"; beacon: string; requests: number; settled: number; pending: number; lastRound: number };

/** A game's published `randstatus`, or null when it is absent or not that shape. */
export function parseRandStatus(raw: unknown): RandStatus | null {
  const v = obj(raw);
  if (v.source !== "local" && v.source !== "randao") return null;
  return { source: v.source, beacon: typeof v.beacon === "string" ? v.beacon : "", requests: int(v.requests),
    settled: int(v.settled), pending: int(v.pending), lastRound: int(v.lastRound) };
}

/** RNG spent on beacon requests, in atoms: requests x the request price (whole RNG). */
export function spentAtoms(requests: number, priceRng: number, unit = 1_000_000) {
  return atoms(requests) * atoms(priceRng) * BigInt(unit);
}

export type Consumer = { label: string; process: string; node: string };

/** consumers.json: rows with a label, a 43-character process id and an http(s) node. */
export function parseConsumers(raw: unknown): Consumer[] {
  if (!Array.isArray(raw)) return [];
  return raw.flatMap((row) => {
    const v = obj(row);
    const label = typeof v.label === "string" ? v.label : "";
    const process = typeof v.process === "string" ? v.process : "";
    const node = typeof v.node === "string" ? v.node.replace(/\/$/, "") : "";
    return label && isAddress(process) && /^https?:\/\//.test(node) ? [{ label, process, node }] : [];
  });
}

/** fair.lua's resolved statuses; any other session still holds its reservation. */
const RESOLVED = new Set(["revealed", "forfeit"]);
export const openSessions = <S extends { status?: string }>(sessions: S[]) => sessions.filter((s) => !RESOLVED.has(String(s.status)));
