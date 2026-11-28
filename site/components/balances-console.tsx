"use client";

import { useEffect, useRef, useState } from "react";
import { useLivePoll } from "../hooks/use-live-poll";
import { formatRng, isAddress } from "../lib/balances";
import { connectWallet, disconnectWallet, followWallet } from "../lib/wallet";
import { Section, Stat, Stats } from "./page-section";
import { SiteFooter, SiteHeader } from "./site-header";

type Purse = Array<{ n: number; price: number; sub: number }>;
type Checkpoint = { rev: number | null; round: number | null } | null;
type Account = {
  address: string; unit: number;
  token: { atoms: string | null };
  anyHonest: { atoms: string | null; purse: Purse; checkpoint: Checkpoint;
    subscriptions: Array<{ id: string; startRound: number; endRound: number; active: boolean }>;
    price: { request: number; subscription: number; subscriptionRounds: number } } | null;
  fast: { atoms: string | null; purse: Purse; price: { request: number } };
  fair: { account: { balance: string; reserved: string; nonce: number } | null; requestAtoms: string;
    sessions: Array<{ session: string; player: string; status: string; round: number | null }> } | null;
};
type RandStatus = { source: "local" | "randao"; beacon: string; requests: number; settled: number; pending: number; lastRound: number };
type Consumers = {
  unit: number; price: { anyHonest: number; fast: number }; checkpoint: Checkpoint;
  rows: Array<{ label: string; process: string; atoms: string | null; status: RandStatus | null; spent: string | null }>;
  top: Array<{ account: string; label: string | null; atoms: string }>;
};

const short = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`;
const rng = (atoms: string | null | undefined, unit: number) => atoms == null ? "—" : formatRng(atoms, unit);
const count = (n: number) => n.toLocaleString("en-US");
const checkpoint = (c: Checkpoint) => c?.round != null ? `round ${count(c.round)}` : "—";
/** Whole requests a credit (atoms) covers at `price` whole RNG each. */
const covers = (atoms: string | null, price: number, unit: number) =>
  atoms == null || !(price > 0) ? "—" : count(Number(BigInt(atoms) / BigInt(price * unit)));

async function readJson<T>(url: string): Promise<T | null> {
  try {
    const response = await fetch(url, { cache: "no-store" });
    return response.ok ? await response.json() as T : null;
  } catch { return null; }
}

function PurseList({ purse, sub }: { purse: Purse; sub?: number }) {
  if (purse.length === 0) return null;
  return <ul>{purse.map((b, i) => (
    <li key={i}>{count(b.n)} RNG at {b.price} RNG / request{sub ? `, ${b.sub} RNG / ${count(sub)} rounds` : ""}</li>
  ))}</ul>;
}

export function BalancesConsole() {
  const [input, setInput] = useState("");
  const [address, setAddress] = useState<string | null>(null);
  const [account, setAccount] = useState<Account | null>(null);
  const [linked, setLinked] = useState<string | null>(null);
  const linkedRef = useRef<string | null>(null);
  const [consumers, setConsumers] = useState<Consumers>();
  const [consumersDown, setConsumersDown] = useState(false);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  async function loadAccount(who: string) {
    const response = await fetch(`/api/balances?address=${encodeURIComponent(who)}`, { cache: "no-store" });
    const body = await response.json() as Account & { error?: string };
    if (!response.ok) throw new Error(body.error || "balances unavailable");
    setAccount(body);
  }

  async function refresh() {
    const next = await readJson<Consumers>("/api/balances");
    if (next) setConsumers(next);
    setConsumersDown(!next);
    if (address) await loadAccount(address).catch(() => undefined);
  }

  useLivePoll(refresh, 30_000);

  async function action(label: string, run: () => Promise<void>) {
    setBusy(label); setError(null);
    try { await run(); }
    catch (problem) { setError(problem instanceof Error ? problem.message : String(problem)); }
    finally { setBusy(null); }
  }

  async function lookUp(who: string) {
    if (!isAddress(who)) throw new Error("Enter a 43-character address.");
    setAddress(who); setAccount(null);
    await loadAccount(who);
  }
  const show = (who: string) => action("Reading", () => lookUp(who));
  /** The wallet's address became `who` (null: gone). A pasted lookup stays put. */
  function link(who: string | null) {
    const before = linkedRef.current;
    linkedRef.current = who;
    setLinked(who);
    if (who) {
      setInput(who); setAddress(who); setAccount(null);
      void loadAccount(who).catch(() => undefined);
    } else if (before) {
      setAddress((shown) => (shown === before ? null : shown));
      setAccount((shown) => (shown && shown.address === before ? null : shown));
    }
  }
  const linkRef = useRef(link);
  useEffect(() => { linkRef.current = link; });
  useEffect(() => followWallet((who) => linkRef.current(who)), []);
  const connect = () => action("Connecting", async () => link(await connectWallet()));
  const disconnect = () => action("Disconnecting", async () => { await disconnectWallet(); link(null); });

  const unit = account?.unit ?? consumers?.unit ?? 1_000_000;
  const ah = account?.anyHonest;
  const fair = account?.fair;
  const fairFree = fair?.account ? (BigInt(fair.account.balance) - BigInt(fair.account.reserved)).toString() : null;

  return (
    <main className="shell">
      <SiteHeader active="balances" />
      <div className="container pb-24">
        <section className="page-intro"><h1>Balances</h1></section>

        <Section title="Account">
          <form className="balances-lookup" onSubmit={(e) => { e.preventDefault(); void show(input.trim()); }}>
            <label className="field"><span>Address</span>
              <input value={input} onChange={(e) => setInput(e.target.value)} spellCheck={false} autoComplete="off" placeholder="43-character address" />
            </label>
            <div className="balances-actions">
              <button className="button" type="submit" disabled={Boolean(busy)}>Look up</button>
              {linked
                ? <button className="button" type="button" onClick={() => void disconnect()} disabled={Boolean(busy)}>Disconnect</button>
                : <button className="button" type="button" onClick={() => void connect()} disabled={Boolean(busy)}>Connect Wander</button>}
            </div>
          </form>
          {address && <p><code>{address}</code></p>}
          {address && (
            <Stats cols={6}>
              <Stat label="RNG token" value={rng(account?.token.atoms, unit)} />
              <Stat label={`Any-Honest credit · ${checkpoint(ah?.checkpoint ?? null)}`} value={ah ? rng(ah.atoms, unit) : "—"} />
              <Stat label="Fast credit" value={account ? rng(account.fast.atoms, unit) : "—"} />
              <Stat label="Fair play balance" value={fair ? rng(fair.account?.balance ?? "0", unit) : "—"} />
              <Stat label="Fair play reserved" value={fair ? rng(fair.account?.reserved ?? "0", unit) : "—"} />
              <Stat label="Open fair sessions" value={fair ? count(fair.sessions.length) : "—"} />
            </Stats>
          )}
        </Section>

        {address && account && (
          <Section title="Approved to spend">
            <div className="cards">
              {ah && (
                <article className="card">
                  <p className="card-title">Any-Honest · {rng(ah.atoms, unit)}</p>
                  <p className="card-meta">{covers(ah.atoms, ah.price.request, unit)} requests at {ah.price.request} RNG · {checkpoint(ah.checkpoint)}</p>
                  <PurseList purse={ah.purse} sub={ah.price.subscriptionRounds} />
                  {ah.subscriptions.length > 0 && <ul>{ah.subscriptions.map((s) => (
                    <li key={s.id}>Subscription <code>{s.id}</code>: rounds {count(s.startRound)}–{count(s.endRound)}{s.active ? "" : " · ended"}</li>
                  ))}</ul>}
                </article>
              )}
              <article className="card">
                <p className="card-title">Fast · {rng(account.fast.atoms, unit)}</p>
                <p className="card-meta">{covers(account.fast.atoms, account.fast.price.request, unit)} requests at {account.fast.price.request} RNG</p>
                <PurseList purse={account.fast.purse} />
              </article>
              {fair && (
                <article className="card">
                  <p className="card-title">Fair play · {rng(fairFree ?? "0", unit)} available</p>
                  <p className="card-meta">{rng(fair.account?.reserved ?? "0", unit)} reserved across {count(fair.sessions.length)} open sessions · {rng(fair.requestAtoms, unit)} per session</p>
                  {fair.sessions.length > 0 && <ul>{fair.sessions.map((s) => (
                    <li key={`${s.session}|${s.player}`}><code>{s.session}</code> · player {short(s.player)} · {s.status}{s.round != null ? ` · round ${count(s.round)}` : ""}</li>
                  ))}</ul>}
                </article>
              )}
            </div>
          </Section>
        )}

        <Section title="Big consumers">
          {consumersDown && <p className="status-line" role="status">Balances unreachable</p>}
          <div className="data-table">
            <table>
              <thead><tr><th>Process</th><th>Any-Honest credit</th><th>Source</th><th>Requests</th><th>Spent</th></tr></thead>
              <tbody>{(consumers?.rows ?? []).map((r) => (
                <tr key={r.process}>
                  <td>{r.label}<br /><code title={r.process}>{short(r.process)}</code></td>
                  <td>{rng(r.atoms, unit)}</td>
                  <td>{r.status ? (r.status.source === "randao" ? "RandAO" : "Local") : "—"}</td>
                  <td>{r.status ? count(r.status.requests) : "—"}</td>
                  <td>{rng(r.spent, unit)}</td>
                </tr>
              ))}</tbody>
            </table>
          </div>
          {consumers && <p className="card-meta">Credit at checkpoint {checkpoint(consumers.checkpoint)} · request price {consumers.price.anyHonest} RNG</p>}
        </Section>

        <Section title="Top 20 by Any-Honest credit">
          <div className="data-table">
            <table>
              <thead><tr><th>#</th><th>Account</th><th>Credit</th></tr></thead>
              <tbody>{(consumers?.top ?? []).map((r, i) => (
                <tr key={r.account}>
                  <td>{i + 1}</td>
                  <td><code title={r.account}>{r.account}</code>{r.label ? ` · ${r.label}` : ""}</td>
                  <td>{rng(r.atoms, unit)}</td>
                </tr>
              ))}</tbody>
            </table>
          </div>
        </Section>
        {busy && <p className="notice" role="status">{busy}…</p>}
        {error && <p className="error" role="alert">{error}</p>}
      </div>
      <SiteFooter />
    </main>
  );
}
