// /balances pure parts. Run: npm test.
import test from 'node:test';
import assert from 'node:assert/strict';
import * as b from '../lib/balances.ts';

const addr = (s) => s.padEnd(43, '_');

test('token bucket is rng-token.lua balanceBucket', () => {
  // 'D' 68 + 'A' 65 + '9' 57 + 'q' 113 = 303; 303 % 256 = 47 (live: the deployer is in balances-47).
  assert.equal(b.tokenBucket('DA9qhP25ZPz6MHIhO-7aNHDN3LsTAL7yCKYIkqr13Z8'), 47);
  assert.equal(b.tokenBalanceKey('DA9qhP25ZPz6MHIhO-7aNHDN3LsTAL7yCKYIkqr13Z8'), 'balances-47');
  assert.equal(b.tokenBucket('zzzz'), (122 * 4) % 256);
  assert.equal(b.tokenBucket('ab'), 97 + 98, 'a short address sums what it has');
});

test('fair shard is FNV-1a 32-bit mod 256', () => {
  // FNV-1a("a") = 0xe40c292c, the reference vector.
  assert.equal(b.fairShard('a'), 0xe40c292c % 256);
  // FNV-1a("foobar") = 0xbf9cf968.
  assert.equal(b.fairShard('foobar'), 0xbf9cf968 % 256);
  assert.equal(b.fairShardKey('accounts', 'a'), `fairaccounts-${0x2c}`);
});

test('formatRng keeps integers in atoms and shows up to six decimals', () => {
  assert.equal(b.formatRng('649105049000000'), '649,105,049 RNG');
  assert.equal(b.formatRng(1_500_000), '1.5 RNG');
  assert.equal(b.formatRng('1'), '0.000001 RNG');
  assert.equal(b.formatRng(0), '0 RNG');
  assert.equal(b.formatRng('123456789012345678901'), '123,456,789,012,345.678901 RNG', 'past 2^53');
  assert.equal(b.formatRng(25.5), '0 RNG', 'a float is not an amount');
  assert.equal(b.atoms('25.00000000000'), 0n);
});

test('an HTML body at 200, an empty body or a non-2xx status is absent', () => {
  assert.equal(b.publishedValue(200, '<!doctype html><html>HyperBEAM</html>'), null);
  assert.equal(b.publishedValue(200, '  \n<html></html>'), null);
  assert.equal(b.publishedValue(200, ''), null);
  assert.equal(b.publishedValue(404, '{"ao-result":"body","body":"not_found"}'), null);
  assert.equal(b.publishedValue(500, '{}'), null);
  assert.equal(b.publishedValue(200, 'not json'), null);
  assert.deepEqual(b.publishedValue(200, '{"a":1}'), { a: 1 });
});

test('parseTimelock reads balances, purses and subscriptions', () => {
  const who = addr('who'), other = addr('other');
  const t = b.parseTimelock({
    rev: 1519000, round: 493425,
    balances: { [who]: 40, [other]: 4, [addr('zero')]: 0, [addr('float')]: 2.5 },
    purses: { [who]: [{ n: 40, price: 4, sub: 1 }] },
    subscriptions: { [`${who}|daily`]: { id: 'daily', subscriber: who, startRound: 10, endRound: 1009, active: true } },
  });
  assert.equal(t.rev, 1519000);
  assert.equal(t.round, 493425);
  assert.deepEqual(t.balances, { [who]: 40, [other]: 4 });
  assert.deepEqual(t.purses[who], [{ n: 40, price: 4, sub: 1 }]);
  assert.deepEqual(t.subscriptions, [{ key: `${who}|daily`, id: 'daily', subscriber: who, startRound: 10, endRound: 1009, active: true }]);
  // An empty Lua table is published as [].
  const empty = b.parseTimelock({ balances: [], purses: [], subscriptions: [] });
  assert.deepEqual(empty, { rev: null, round: null, balances: {}, purses: {}, subscriptions: [] });
  assert.deepEqual(b.parseTimelock(null).balances, {});
});

test('topAccounts orders by credit then address', () => {
  const rows = b.topAccounts({ c: 4, a: 4, b: 40, d: 1 }, 3);
  assert.deepEqual(rows, [{ account: 'b', credit: 40 }, { account: 'a', credit: 4 }, { account: 'c', credit: 4 }]);
});

test('randstatus parses its shape, anything else is absent', () => {
  const raw = { source: 'randao', beacon: addr('beacon'), requests: 12, settled: 11, pending: 1, lastRound: 99 };
  assert.deepEqual(b.parseRandStatus(raw), raw);
  assert.equal(b.parseRandStatus({ source: 'other' }), null);
  assert.equal(b.parseRandStatus(null), null);
  assert.equal(b.parseRandStatus(b.publishedValue(200, '<html></html>')), null);
});

test('spent = requests x request price, in atoms', () => {
  assert.equal(b.spentAtoms(12, 4), 48_000_000n);
  assert.equal(b.spentAtoms(0, 4), 0n);
  assert.equal(b.spentAtoms(3, 4, 1000), 12_000n);
  assert.equal(b.formatRng(b.spentAtoms(12, 4)), '48 RNG');
});

test('consumers.json rows are validated', () => {
  const ok = { label: 'Game shard s1', process: addr('s1'), node: 'https://hyperbeam.paralithmarkets.com/' };
  assert.deepEqual(b.parseConsumers([ok, { label: 'x', process: 'short', node: 'https://n' }, { process: addr('p'), node: 'https://n' }]),
    [{ ...ok, node: 'https://hyperbeam.paralithmarkets.com' }]);
  assert.deepEqual(b.parseConsumers({}), []);
});

test('the seeded consumers.json parses whole', async () => {
  const { default: list } = await import('../lib/consumers.json', { with: { type: 'json' } });
  assert.equal(b.parseConsumers(list).length, list.length);
  assert.ok(list.length > 0);
});

test('open fair sessions are the unresolved ones', () => {
  const s = (status) => ({ status });
  assert.deepEqual(b.openSessions([s('committed'), s('reveal-due'), s('revealed'), s('forfeit')]).map((x) => x.status),
    ['committed', 'reveal-due']);
});
