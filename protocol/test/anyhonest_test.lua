-- anyhonest_test.lua: drives beacon/anyhonest.lua's compute() slot by slot.
-- Bundled by run-anyhonest-tests.mjs after fixtures F (addresses, the mocked
-- device's answers, expected values) and P (puzzles: c, alpha, y* by name).

local passed, failed, lines = 0, 0, {}
local function check(name, ok, detail)
  if ok then passed = passed + 1 else
    failed = failed + 1
    lines[#lines + 1] = "FAIL " .. name .. (detail ~= nil and (": " .. tostring(detail)) or "")
  end
end
local function eq(name, got, want) check(name, got == want, "got " .. tostring(got) .. ", want " .. tostring(want)) end

-- rng@1.0, mocked: the answers the harness computed; any other call is a miss.
local misses = {}
RngDeviceResolve = function(m)
  local key = (m.path:gsub("^/~rng@1.0/", ""))
  for _, f in ipairs(DEVICE_FIELDS[key] or {}) do key = key .. "|" .. tostring(m[f]) end
  if not F.dev[key] then misses[#misses + 1] = key; return "ok", { valid = false, reason = "not in the mock" } end
  return "ok", F.dev[key]
end

local base = { ["scheduler-location"] = F.sched, process = { commitments = { p = { type = "rsa-pss-sha512", committer = F.owner } } } }
local clock = 1700000000000
local A, B, C = F.v[1], F.v[2], F.v[3]

-- Every message is signed for this beacon, as the target door requires.
local SELF = string.rep("b", 43)
local function wallet(signer, fields)
  local body = { target = SELF,
    commitments = { c = { type = "rsa-pss-sha256", committer = signer, committed = { "target", "data", "action" } } } }
  for k, v in pairs(fields) do body[k] = v end
  return body
end
local function delivery(pid, fields)
  local body = wallet(F.sched, fields)
  body["from-process"] = pid
  return body
end
local slot = 1
local assigned = {}
local function send(body, advance)
  -- The scheduler (dev_scheduler_server write_assignment) assigns a signed
  -- message at most once per process: a copy (same id) is refused with 409
  -- and never computed.
  if body.id ~= nil and body.commitments ~= nil then
    if assigned[body.id] then return { status = 409, error = "Message already scheduled." }, {} end
    assigned[body.id] = true
  end
  clock = clock + (advance or 100)
  base = compute(base, { body = body, timestamp = clock, process = SELF, slot = slot })
  slot = slot + 1
  local ok, d = pcall(json.decode, base.results.output.data or "")
  return ok and d or {}, base.results.outbox or {}
end
local function info() return json.decode(base.beaconinfo) end
local function state() return json.decode(base.timelockstate) end
local function params() return json.decode(base.beaconparams) end
local function ready(v) return send(wallet(v, { Action = "Ready" })) end
local function configure(d) return send(wallet(F.owner, { Action = "Gov.Configure", Data = type(d) == "string" and d or encode(d) })) end
local function commit(v, r, name) return send(wallet(v, { Action = "Commit", Data = encode({ round = r, c = P[name].c }) })) end
local function reveal(v, r, name, alpha) return send(wallet(v, { Action = "Reveal", Data = encode({ round = r, alpha = alpha or P[name].alpha }) })) end
local function crack(v, r, target, y, proof)
  return send(wallet(v, { Action = "Crack", Data = encode({ round = r, validator = target, y = y, proof = proof }) }))
end
local function request(id) return send(delivery(F.game, { Action = "Request-Random", Tier = "any-honest", ["Request-Id"] = id })) end
local function int0(v) return tonumber(v) or 0 end
-- Time passing on a live network: other traffic reaches the beacon at least
-- every 5 s, so a long tick is not an outage (see outage() for one).
-- (Stands in for that traffic by moving the beacon's last-message time.)
local function tick(ms)
  ms = ms or 100
  if Timelock and int0(Timelock.lastMessageAt) > 0 then Timelock.lastMessageAt = clock + ms - 1 end
  return send(wallet(F.stranger, { Action = "Get-Info" }), ms)
end
-- The node was down for ms: the next message is the first in ms.
local function outage(ms) return send(wallet(F.stranger, { Action = "Get-Info" }), ms) end
-- `seen` is bucketed by forget time: the round an id is bound to, and how many are held.
local function seenOf(id) for _, part in pairs(Timelock.seen) do if part[id] then return part[id] end end return nil end
local function seenCount() local n = 0 for _, part in pairs(Timelock.seen) do for _ in pairs(part) do n = n + 1 end end return n end

function runTimelockTests()
  local U = F.unit
  -- Attack (G13): tokens sent before genesis. No token is known yet, so the
  -- notice is refunded through the process that sent it, on a sequence stream
  -- of its own; genesis carries the real token's stream and references on.
  local r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(5 * U), Reference = "t900" }))
  local rf = ob["rng-refund"]
  check("pre-genesis credit refunded through its token", r.error == "Not-Configured" and rf and rf.target == F.token
    and rf.Action == "Transfer" and rf.Recipient == F.game and rf.Quantity == string.format("%d", 5 * U)
    and rf["X-Transfer-Sequence"] == "1" and next(Timelock.balances) == nil, encode(ob))
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(5 * U), Reference = "t900" }))
  check("pre-genesis duplicate notice refunds once", r.duplicate == true and next(ob) == nil, encode(r))
  r, ob = send(delivery(F.stranger, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(9 * U), Reference = "t1" }))
  check("a fake token's refund goes to the fake token, on its own stream", ob["rng-refund"]
    and ob["rng-refund"].target == F.stranger and ob["rng-refund"]["X-Transfer-Sequence"] == "1", encode(ob))
  r, ob = send(wallet(F.stranger, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(9 * U), Reference = "t2" }))
  check("a wallet is no token: refused, nothing sent", r.error == "Not the configured token" and next(ob) == nil, encode(r))
  r, ob = configure(F.config)
  local ack = ob["rng-successor-ack"]
  check("genesis acks the predecessor", ack and ack.target == F.predecessor and ack.Action == "Successor-Ack")
  r = send(wallet(F.stranger, { Action = "Gov.Configure", Data = F.config }))
  eq("configure owner-only", r.error, "Not authorised")
  eq("g is the device's generator", params().g, F.dev.generator.g)
  eq("N is the device's modulus", params().n, F.dev.generator.n)
  check("beaconinfo leaves out g, n and h", info().g == nil and info().n == nil and info().params.h == nil)
  eq("h set with its proof", params().h, F.h)
  check("genesis continues the token's refund stream", Timelock.transferSeq == 1 and Timelock.credited["900"] == true
    and next(Timelock.strays) == nil, tostring(Timelock.transferSeq))

  -- Configure: floors, h checked as a crack of g, token set once.
  TestHarness = false
  eq("T below 2^27 refused", configure({ T = F.T, h = F.h, hProof = F.hProof }).error, "Bad-Parameter")
  TestHarness = true
  eq("minCommits at least 2", configure({ minCommits = 1 }).error, "Bad-Parameter")
  eq("commit window at least 500", configure({ commitWindowMs = 400 }).error, "Bad-Parameter")
  eq("commit window at most 10000", configure({ commitWindowMs = 10001 }).error, "Bad-Parameter")
  eq("T above 2^32 refused", configure({ T = 4294967297 }).error, "Bad-Parameter")
  eq("new T needs its h", configure({ T = F.T2 }).error, "Bad-H")
  eq("bad h proof refused", configure({ T = F.T2, h = F.h2, hProof = F.badHProof }).error, "Bad-H")
  eq("h of another T refused", configure({ T = F.T, h = F.h2, hProof = F.hProof2 }).error, "Bad-H")
  eq("refused configure changes nothing", Timelock.params.T, F.T)
  eq("token set once", configure({ token = F.stranger }).error, "Token-Locked")
  eq("unit set once", configure({ unit = 1 }).error, "Token-Locked")
  eq("self fixed after genesis", configure({ self = F.stranger }).error, "Token-Locked")
  eq("predecessor fixed after genesis", configure({ predecessor = F.stranger }).error, "Token-Locked")
  eq("predecessor published", info().predecessor, F.predecessor)
  check("same config again accepted", configure(F.config).ok == true)

  -- The target door: only messages signed for this beacon.
  r = send(wallet(F.owner, { Action = "Gov.Configure", Data = encode(F.config), target = string.rep("o", 43) }))
  eq("message for another process refused", r.error, "Refused: not signed for this process")
  local loose = wallet(F.owner, { Action = "Gov.Configure", Data = encode(F.config) })
  loose.commitments.c.committed = { "data", "action" }
  r = send(loose)
  eq("signature not committing target refused", r.error, "Refused: the signature does not commit target")
  r = send({ target = SELF, Action = "Gov.Configure", commitments = { c = { type = "hmac-sha256", committer = F.owner } } })
  eq("unsigned refused", r.error, "Refused: not signed")

  -- The old owner levers are gone: validators join by bond, governance is Gov.*.
  for _, action in ipairs({ "Admin.Add-Validator", "Admin.Reinstate", "Claim-Protocol", "Configure",
                            "Admin.Set-Successor", "Admin.Move-Reserve", "Admin.Remove-Validator" }) do
    eq(action .. " is gone", send(wallet(F.owner, { Action = action, Data = encode({ address = A }) })).error,
      "unknown action '" .. action .. "'")
  end
  r = request("early")
  eq("request needs minCommits active validators", r.error, "Too-Few-Validators")
  -- Joining is permissionless: a first bond below the stake goes back.
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.stranger, Quantity = tostring(24999 * U), ["X-Bond"] = "true", Reference = "t100" }))
  check("bond below stake refunded, not registered", r.error == "Bond-Below-Stake" and ob["rng-refund"]
    and ob["rng-refund"].Recipient == F.stranger and ob["rng-refund"].Quantity == string.format("%d", 24999 * U)
    and Timelock.validators[F.stranger] == nil and Timelock.bonds[F.stranger] == nil, r.error)
  eq("not a validator: ready refused", ready(F.stranger).error, "Not a validator")
  -- Validators bond 25,000 RNG and are registered, not yet ready.
  for i, v in ipairs(F.v) do
    send(delivery(F.token, { Action = "Credit-Notice", Sender = F.owner, Quantity = tostring(25000 * U), ["X-For"] = v, ["X-Bond"] = "true", Reference = "t" .. i }))
  end
  eq("bond credited", Timelock.bonds[A], 25000)
  check("bond registers the validator", Timelock.validators[A] and Timelock.validators[A].joinedAt > 0)
  check("bond is not a request balance", Timelock.balances[A] == nil)
  check("a new validator is not ready", Timelock.validators[A].ready == false and #Timelock.validators[A] == 0)
  for _, v in ipairs(F.v) do ready(v) end
  check("bonded validators say Ready", Timelock.validators[A].ready and Timelock.validators[B].ready and Timelock.validators[C].ready)
  eq("ready again is a no-op", ready(A).ready, true)
  eq("price is 3 validators + 1", info().price, 4)
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(40 * U), Reference = "t4" }))
  check("credit: no RNG-Funded", r.credited == 40 and next(ob) == nil)
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(40 * U), Reference = "t4" }))
  check("credit replay ignored", r.duplicate == true and Timelock.balances[F.game] == 40)
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(40 * U), Reference = "ref" }))
  eq("credit needs the token's reference", r.error, "Missing-Reference")
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.owner,
    Quantity = tostring(100 * U), ["X-For"] = F.owner, ["X-Treasury"] = "true", Reference = "t5" }))
  check("Treasury funded separately", r.funded == "treasury" and Timelock.treasuryAtoms == 100 * U)
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.owner,
    Quantity = tostring(100 * U), ["X-For"] = F.owner, ["X-Foundation"] = "true", Reference = "t6" }))
  check("Foundation reserve funded separately", r.funded == "foundation" and Timelock.foundationReserveAtoms == 100 * U)

  -- Round 1: everyone commits and reveals.
  r = request("req-1")
  eq("request binds to round 1", r.round, 1)
  r = send(wallet(F.stranger, { Action = "Commit", Data = encode({ round = 1, c = P.r1a.c }) }))
  eq("non-validator cannot commit", r.error, "Not an active validator")
  for i, bad in ipairs({ "0" .. P.r1a.c:sub(2), P.r1a.c:upper(), F.N, "f" .. F.N:sub(2), "1", F.N:sub(1, -2) .. "4" }) do
    r = send(wallet(A, { Action = "Commit", Data = encode({ round = 1, c = bad }) }))
    eq("bad commitment refused " .. i, r.error, "Bad-Commitment")
  end
  commit(A, 1, "r1a")
  eq("phase commit after the first commit", info().open.phase, "commit")
  r = request("req-2")
  eq("request during commits binds to the committing round", r.round, 1)
  r = reveal(A, 1, "r1a")
  eq("no reveal while committing", r.error, "Not-Revealing")
  commit(B, 1, "r1b")
  r = commit(C, 1, "r1c")
  eq("all committed: reveals open", r.phase, "reveal")
  r = request("req-2b")
  eq("request once commits close binds to the next round", r.round, 2)
  -- Rounds overlap: round 2 takes commits while round 1 reveals.
  r = commit(A, 2, "r2a")
  eq("next round commits while round 1 reveals", r.round, 2)
  eq("round 2 is the open round", info().open.round, 2)
  eq("round 1 listed as revealing", info().revealing[1].round, 1)
  eq("commitments shown as a 16-digit prefix until late", info().revealing[1].committed[A], P.r1a.c:sub(1, 16))
  r = commit(B, 1, "r1b")
  eq("late commit to a revealing round", r.error, "Commits-Closed")
  r = reveal(A, 1, "r1a", P.r1b.alpha)
  eq("wrong secret refused", r.error, "Bad-Reveal")
  reveal(A, 1, "r1a")
  -- Act: b reveals round 1 and commits to round 2 in one message.
  eq("beacon advertises act", info().features[1], "act")
  r = send(wallet(B, { Action = "Act", Data = encode({ reveals = { { round = 1, alpha = P.r1b.alpha } },
    commit = { round = 2, c = P.r2b.c } }) }))
  check("act: reveal and commit both applied", r.act and r.act[1].result.revealed == 3 - 1
    and r.act[2].result.round == 2 and r.act[2].result.error == nil, encode(r))
  check("act: b's round 1 output recorded", Timelock.opens["1"].outputs[B] ~= nil)
  eq("act: b committed round 2", Timelock.opens["2"].commits[B], P.r2b.c)
  r = send(wallet(B, { Action = "Act", Data = encode({}) }))
  eq("empty act refused", r.error, "Bad-Act")
  r = send(wallet(F.stranger, { Action = "Act", Data = encode({ commit = { round = 2, c = P.r2c.c } }) }))
  eq("act part refused like its own action", r.act[1].result.error, "Not an active validator")
  r, ob = reveal(C, 1, "r1c")
  eq("round 1 finalized", info().round, 1)
  eq("value matches the reference", r.value, F.value1)
  eq("round record in its own key", json.decode(base["beaconround-1"]).value, F.value1)
  eq("recent rounds published", json.decode(base.beaconrecent)[1].value, F.value1)
  local res = ob["rng-result-1"] and json.decode(ob["rng-result-1"].Data)
  check("result goes to the game", ob["rng-result-1"] and ob["rng-result-1"].target == F.game)
  eq("request value hashes requester and id", res and res.results[1].value, F.out1)
  eq("validator a shares the fixed round and request pools", Timelock.accruedAtoms[A], 3 * U)
  eq("request protocol fees fund the Treasury", Timelock.treasuryAtoms, 102 * U)
  eq("overlapping heartbeats each reserve one fixed round price", Timelock.foundationReserveAtoms, 94 * U)
  eq("game balance 40 - 3 x 4", Timelock.balances[F.game], 28)
  send(wallet(F.stranger, { Action = "Balance", Account = F.game }), 0)
  local balRaw = base.results.output.data
  check("Balance answers the request balance as a raw integer", balRaw:find('"balance":28[,}]') ~= nil
    and balRaw:find('"account":"' .. F.game .. '"', 1, true) ~= nil, balRaw)
  local rec = state().rounds["1"]
  check("round record keeps T, commits and outputs", rec and rec.T == F.T and rec.commits[A] == P.r1a.c
    and rec.outputs[B].alpha == P.r1b.alpha and rec.outputs[B].y == P.r1b.y and rec.outputs[B].via == "reveal")

  -- The node goes down for a minute mid-commit: round 2's commit window passes
  -- while nobody can send. Nobody is slashed; the round gets the minute back.
  local faultsBefore = Timelock.validators[A].faults + Timelock.validators[B].faults + Timelock.validators[C].faults
  local bondC = Timelock.bonds[C]
  outage(60000)
  eq("outage: round 2 still taking commits", Timelock.opens["2"].phase, "commit")
  eq("outage: nobody faulted", Timelock.validators[A].faults + Timelock.validators[B].faults
    + Timelock.validators[C].faults, faultsBefore)
  eq("outage: nobody slashed", Timelock.bonds[C], bondC)
  check("outage: recorded", info().lastOutage and info().lastOutage.gapMs >= 60000)

  -- Rounds 2 and 3: c withholds both. (b committed round 2 by Act.)
  commit(C, 2, "r2c")
  reveal(A, 2, "r2a"); reveal(B, 2, "r2b")
  r = crack(F.stranger, 2, C, F.crack2.y, F.crack2.proof)
  eq("crack before the deadline refused", r.error, "Too-Early")
  r = request("req-3")
  eq("request binds to round 3", r.round, 3)
  commit(A, 3, "r3a"); commit(B, 3, "r3b"); commit(C, 3, "r3c")
  reveal(A, 3, "r3a"); reveal(B, 3, "r3b")
  -- An outage while rounds 2 and 3 reveal: their deadlines move by the gap.
  local deadline3 = Timelock.opens["3"].revealDeadline
  outage(45000)
  check("outage in reveal: deadline moved", Timelock.opens["3"].revealDeadline >= deadline3 + 45000)
  check("outage in reveal: not late", not Timelock.opens["2"].late and not Timelock.opens["3"].late)
  eq("outage in reveal: c not slashed", Timelock.bonds[C], 25000)
  tick(10000)
  check("rounds 2 and 3 past their deadlines", Timelock.opens["2"].late == true and Timelock.opens["3"].late == true)
  eq("every missed reveal is its own full slash", Timelock.bonds[C], 23000)
  eq("faults counted", Timelock.validators[C].faults, 2)
  check("missed reveal: no longer ready", Timelock.validators[C].ready == false
    and Timelock.validators[C].lastFault.kind == "reveal")
  tick(2000)
  eq("late round shows commitments whole, for crackers", info().revealing[1].committed[C], P.r2c.c)
  eq("overdue validator does not change the fixed price", info().price, 4)
  check("overdue shown", info().validators[3].overdue == true)
  r = request("req-4")
  check("request price stays fixed without c", r.round == 4 and r.price == 4, r.error)
  r = commit(C, 4, "r4c")
  eq("overdue validator cannot commit", r.error, "Not an active validator")
  -- Anyone may crack; N - y is the same output.
  r = crack(F.stranger, 2, C, F.crack2.y, F.crack2.proof)
  eq("crack with N - y by a non-validator finalizes round 2", r.value, F.value2)
  eq("canonical y stored", state().rounds["2"].outputs[C].y, P.r2c.y)
  check("cracker receives the 10 RNG Treasury bounty and pool shares",
    Timelock.accruedAtoms[F.stranger] >= 10 * U, Timelock.accruedAtoms[F.stranger])
  eq("the crack bounty comes out of c's stake", Timelock.bonds[C], 22990)
  eq("overdue membership never reprices requests", info().price, 4)
  r = crack(A, 3, C, F.crack3.y, F.badCrack)
  eq("bad proof refused", r.error, "Bad-Crack")
  r = crack(A, 3, C, F.crack3.y, F.crack3.proof)
  eq("cracked value matches the reference", r.value, F.value3)
  check("a accrued reveal pools and a crack bounty", Timelock.accruedAtoms[A] > 10 * U)
  eq("c back in good standing", info().validators[3].overdue, false)

  -- A fault suspends (both missed reveals were one incident, from round 2)
  -- and starts no cooldown: nothing in Info says when Ready is allowed.
  Timelock.accruedAtoms[C] = 5000 * U
  local vc = info().validators[3]
  check("suspension published in Info, no cooldown", vc.suspended == true and vc.suspendedAt == 2
    and vc.rejoinAt == nil and vc.strikes == nil and Timelock.validators[C].rejoinAt == nil, encode(vc))
  -- Older rng-validator@1.0 builds back off by these, defaulting to 60 s / 1 h
  -- when absent: Info publishes 0, and no Configure moves it.
  local ip = info().params
  check("Info tells devices not to back off", ip.rejoinBaseMs == 0 and ip.rejoinCapMs == 0, encode(ip))
  check("no Configure sets a rejoin wait", Timelock.params.rejoinBaseMs == nil and Timelock.params.rejoinCapMs == nil)
  tick(10000)
  -- c pays for its mistakes out of what it earned before it gets work again.
  r = ready(C)
  check("ready refills the stake from earnings", r.ready == true and r.refilled == 25000 - 22980
    and Timelock.bonds[C] == 25000, r.error)
  eq("refill taken from earnings", Timelock.accruedAtoms[C], (5000 - 2020) * U)

  -- Every rejoin needs the full stake: a slashed validator with nothing
  -- earned tops its bond up (X-Bond) before Ready is accepted.
  local savedBond, savedEarned = Timelock.bonds[C], Timelock.accruedAtoms[C]
  Timelock.validators[C].ready, Timelock.accrued[C], Timelock.accruedAtoms[C] = false, 0, 0
  Timelock.bonds[C] = 24000
  r = ready(C)
  check("rejoin below the stake refused", r.error == "Stake-Too-Low" and Timelock.bonds[C] == 24000
    and Timelock.validators[C].ready == false, r.error)
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = C, Quantity = tostring(1000 * U), ["X-Bond"] = "true", Reference = "t101" }))
  check("a registered validator tops up any amount", r.bond == 25000, r.error)
  r = ready(C)
  check("topped up to the stake: ready", r.ready == true and r.refilled == 0 and Timelock.bonds[C] == 25000, r.error)
  Timelock.bonds[C], Timelock.accruedAtoms[C] = savedBond, savedEarned

  -- Round 4: served by 3.
  commit(A, 4, "r4a"); commit(B, 4, "r4b")
  r = commit(C, 4, "r4c")
  eq("c joins round 4", r.phase, "reveal")
  reveal(A, 4, "r4a"); reveal(B, 4, "r4b"); reveal(C, 4, "r4c")
  eq("round 4 finalized", info().round, 4)
  check("Treasury received fixed request fees", Timelock.treasuryAtoms >= 105 * U)
  check("fixed pools pay every round contributor", Timelock.accruedAtoms[C] > 0)
  check("b accrued fixed pool shares", Timelock.accruedAtoms[B] > 0)
  eq("game balance reflects five fixed-price requests", Timelock.balances[F.game], 20)

  -- Round 5: c withholds; it is still ready, so round 6 is given to it and it
  -- misses that commit too (slashed); round 7 goes on without it. Nobody
  -- cracks round 5: abandoned.
  r = request("req-5")
  eq("request binds to round 5", r.round, 5)
  commit(A, 5, "r5a"); commit(B, 5, "r5b"); commit(C, 5, "r5c")
  reveal(A, 5, "r5a"); reveal(B, 5, "r5b")
  for _, n in ipairs({ 6, 7 }) do
    commit(A, n, "r" .. n .. "a"); commit(B, n, "r" .. n .. "b")
    tick(3000)
    reveal(A, n, "r" .. n .. "a"); reveal(B, n, "r" .. n .. "b")
  end
  eq("rounds 6 and 7 finalized without c", info().round, 7)
  check("missed commit in a round it was given: slashed",
    Timelock.bonds[C] == 24000 and Timelock.validators[C].lastFault.kind == "commit" and Timelock.validators[C].lastFault.round == 6)
  check("round 7 never given to c", Timelock.rounds["7"] and Timelock.rounds["7"].commits[C] == nil)
  r = send(wallet(F.owner, { Action = "Gov.Remove-Validator", Validator = C }))
  eq("removal refused while c has a commit in flight", r.error, "Validator-Busy")
  local treasuryBefore = Timelock.treasuryAtoms
  tick(3000)
  eq("round 5's missed reveal slashed too", Timelock.bonds[C], 23000)
  eq("slash goes to the DAO Treasury", Timelock.treasuryAtoms - treasuryBefore, 1000 * U)
  r = ready(C)
  eq("ready refused while an output is owed", r.error, "Not-In-Good-Standing")
  -- Selective abort: c saw a's and b's outputs before withholding. Every
  -- validator of round 5 committed and a crack is still paid for, so the round
  -- is not abandoned past abandonAfterMs: it waits for its crack.
  tick(60000)
  check("selective abort: a complete, crackable round is never abandoned", Timelock.opens["5"] ~= nil
    and Timelock.pending["5"] ~= nil and Timelock.balances[F.game] == 16)
  -- Only once a crack can no longer be paid for is it abandoned.
  local fundedTreasury = Timelock.treasuryAtoms
  Timelock.treasuryAtoms = 10 * U - 1
  r, ob = tick(1)
  Timelock.treasuryAtoms = fundedTreasury
  check("round 5 abandoned", Timelock.opens["5"] == nil and Timelock.pending["5"] == nil and state().rounds["5"] == nil)
  eq("abandoned request refunded in full", Timelock.balances[F.game], 20)
  local note = ob["rng-abandoned-5-1"]
  check("requester told Round-Abandoned", note and note.target == F.game and json.decode(note.Data).error == "Round-Abandoned")
  local earned = Timelock.accruedAtoms[C]
  r = ready(C)
  check("after the abandon, ready again, refilled from earnings", r.ready == true and Timelock.bonds[C] == 25000
    and Timelock.accruedAtoms[C] == earned - 2000 * U, r.error)
  eq("price back to 4", info().price, 4)

  -- Pause: no new rounds, no slash; Ready brings it back.
  r = send(wallet(A, { Action = "Pause" }))
  check("pause: not ready, not slashed", r.paused == true and Timelock.validators[A].ready == false and Timelock.bonds[A] == 25000)
  check("paused shown", info().validators[1].paused == true or info().validators[2].paused == true or info().validators[3].paused == true)
  ready(A)
  check("ready after a pause", Timelock.validators[A].ready == true and Timelock.validators[A].paused == false)

  -- One live validator cannot open a round it could only void: on 2026-11-03
  -- a lone validator re-committing into a voiding round grew `used` to 6.2 MB.
  Timelock.validators[B].ready, Timelock.validators[C].ready = false, false
  r = commit(A, 8, "r8a")
  eq("one active validator cannot open a round", r.error, "Too-Few-Validators")
  check("a refused open records no commitment", Timelock.opens["8"] == nil or next(Timelock.opens["8"].used) == nil)
  Timelock.validators[B].ready, Timelock.validators[C].ready = true, true

  -- Round 8: only a commits: void; its commitment can't come back.
  r = request("req-8")
  eq("request binds to round 8", r.round, 8)
  commit(A, 8, "r8a")
  r = send(wallet(F.stranger, { Action = "Close", Data = encode({ round = 8 }) }), 3000)
  eq("too few commits: void, round reopens", r.phase, "collecting")
  eq("void round keeps its number", info().open.round, 8)
  eq("request still pending", info().open.pending, 1)
  check("b and c slashed for the commits they owed", Timelock.bonds[B] == 24000 and Timelock.bonds[C] == 24000
    and not Timelock.validators[B].ready and not Timelock.validators[C].ready)
  Timelock.accruedAtoms[B], Timelock.accruedAtoms[C] = Timelock.accruedAtoms[B] + 1000 * U, Timelock.accruedAtoms[C] + 1000 * U
  tick(40000)
  ready(B); ready(C)
  r = commit(A, 8, "r8a")
  eq("commitment from the void attempt refused", r.error, "Reused-Commitment")
  commit(A, 8, "r8a2")
  r = send(wallet(B, { Action = "Commit", Data = encode({ round = 8, c = P.r8a2.c }) }))
  eq("copied commitment refused", r.error, "Reused-Commitment")
  commit(B, 8, "r8b")
  r = commit(C, 8, "r8c")
  eq("round 8 revealing", r.phase, "reveal")
  -- A new T applies to new rounds; round 8 keeps the T and h it opened with.
  r = configure({ T = F.T2, h = F.h2, hProof = F.hProof2 })
  check("new T accepted with its h", r.ok == true and Timelock.params.h == F.h2, r.error)
  eq("open round keeps its T", Timelock.opens["8"].T, F.T)
  reveal(A, 8, "r8a2"); reveal(B, 8, "r8b"); reveal(C, 8, "r8c")
  eq("round 8 finalized with its own h", info().round, 8)

  local inShard = false
  for k, v in pairs(base) do
    if type(k) == "string" and k:match("^timelockseen%-") and json.decode(v)[F.game .. "|req-1"] == 1 then inShard = true end
  end
  check("guards published apart from the state", state().seen == nil and json.decode(base.timelockguards).seen == nil and inShard)
  -- A VM that lost its globals comes back from the published state.
  Timelock = { rev = 0 }
  tick()
  eq("state restored", info().round, 8)
  check("guards restored", Timelock.credited["4"] == true and seenOf(F.game .. "|req-1") == 1)
  -- A checkpoint written before a parameter existed restores with its default.
  local st = state()
  st.params.fairWindowMs = nil
  base.timelockstate, base.timelockrev = encode(st), string.format("%d", Timelock.rev + 1)
  Timelock = { rev = 0 }
  tick()
  check("a parameter missing from the checkpoint takes its default", info().round == 8
    and Timelock.params.fairWindowMs == 60000 and Timelock.params.commitWindowMs == 3000)
  -- A checkpoint from before empty accounts were dropped: they go on restore,
  -- the ones holding something stay.
  local E = string.rep("e", 43)
  st = state()
  st.balances[E], st.purses[E] = 0, {}
  base.timelockstate, base.timelockrev = encode(st), string.format("%d", Timelock.rev + 1)
  Timelock = { rev = 0 }
  tick()
  check("an empty account in an old checkpoint is dropped on restore", Timelock.balances[E] == nil
    and Timelock.purses[E] == nil and Timelock.balances[F.game] == st.balances[F.game]
    and #Timelock.purses[F.game] == #st.purses[F.game])

  -- Duplicates, stale requests, withdrawals, claims.
  local bal = Timelock.balances[F.game]
  r, ob = request("req-1")
  check("duplicate request: no RNG-Error, not charged", r.duplicate == true and ob["rng-error"] == nil and Timelock.balances[F.game] == bal)
  r = send({ target = SELF, Action = "Request-Random", Tier = "timelock", ["Request-Id"] = "unsigned" })
  check("an unsigned request is refused uncharged", r.error == "Unsigned" and Timelock.balances[F.game] == bal, r.error)
  r = send(wallet(F.stranger, { Action = "Withdraw", Quantity = "1.5" }))
  eq("withdraw needs an integer quantity", r.error, "Bad-Quantity")
  -- The amount is always named: no Quantity is never read as "all" (a blank
  -- field used to withdraw the whole balance). Asserted on the raw reply.
  for _, q in ipairs({ false, "" }) do
    r, ob = send(wallet(F.game, { Action = "Withdraw", Quantity = q or nil }))
    check("a withdraw with " .. (q and "an empty" or "no") .. " Quantity is refused, balance kept",
      base.results.output.data == '{"error":"Missing-Quantity"}' and next(ob) == nil
      and Timelock.balances[F.game] == bal, base.results.output.data)
  end
  local owed = Timelock.accruedAtoms[A]
  r, ob = send(wallet(A, { Action = "Claim" }))
  check("claim pays atomic rewards through the token", ob["rng-claim"] and ob["rng-claim"].Quantity == string.format("%d", owed), owed)
  eq("claimed earnings are dropped, not kept at 0", Timelock.accruedAtoms[A], nil)

  -- Identity: no owner means nobody is the owner; a Tags table can't forge
  -- a signature; a string Tags doesn't crash; bare from-process is nobody.
  local process = base.process
  Owner, base.process = nil, {}
  r = send({ Action = "Gov.Configure", Data = encode({ cadenceMs = 5 }) })
  eq("no owner: unsigned configure refused", r.error, "Not authorised")
  Owner, base.process = F.owner, process
  r = send({ Tags = { Action = "Gov.Configure", Data = encode({ cadenceMs = 5 }),
    commitments = { o = { type = "rsa-pss-sha512", committer = F.owner } } } })
  check("commitments in Tags ignored", r.error == "Not authorised" and Timelock.params.cadenceMs == 0, r.error)
  r = send({ Action = "Get-Info", Tags = "x" })
  check("string Tags handled", r.ok == true, r.error)
  -- The node delivers body keys lowercase. A Tags table naming the same field
  -- in another case adds nothing: it never shadows the verified body.
  local sb0 = Timelock.balances[F.stranger] or 0
  r = send(delivery(F.token, { Action = "Credit-Notice", sender = F.stranger, quantity = tostring(1 * U), reference = "t401",
    Tags = { Quantity = tostring(1000 * U), Sender = F.owner, Reference = "t402" } }))
  check("Tags never shadow a lowercase body field", r.credited == 1 and r.account == F.stranger
    and Timelock.balances[F.stranger] == sb0 + 1 and Timelock.credited["401"] and not Timelock.credited["402"], encode(r))
  -- A handler that throws leaves no half-applied state: on lua@5.3a the state
  -- comes back from the previous message's published copy.
  local realEncode, thrown = encode, false
  encode = function(v) if not thrown then thrown = true; error("boom") end return realEncode(v) end
  local notice = delivery(F.token, { Action = "Credit-Notice", Sender = F.stranger, Quantity = tostring(3 * U), Reference = "t403" })
  r = send(notice)
  encode = realEncode
  check("a throwing handler rolls the state back", tostring(r.error):match("boom") and thrown
    and Timelock.balances[F.stranger] == sb0 + 1 and not Timelock.credited["403"], encode(r))
  r = send(notice)
  check("the same notice then credits once", r.credited == 3 and Timelock.balances[F.stranger] == sb0 + 4, encode(r))
  -- Attack (P12): on lua-patch@1.0 too (no fresh published copy to restore
  -- from), a throwing handler is undone, `seen` included.
  Lua53bPatchMode, thrown = true, false
  local gameBal, seq0 = Timelock.balances[F.game], Timelock.transferSeq
  encode = function(v) if not thrown then thrown = true; error("boom") end return realEncode(v) end
  r = request("rollback-1")
  encode = realEncode
  check("lua-patch@1.0: a throwing request rolls back its charge and its guard", tostring(r.error):match("boom")
    and Timelock.balances[F.game] == gameBal and seenOf(F.game .. "|rollback-1") == nil
    and Timelock.transferSeq == seq0, encode(r))
  -- The accounts are shared with the copy, not copied (a message costs what it
  -- touches, not what every payer ever paid): the purse it spent from comes
  -- back whole, and an account it never opened is the same table.
  Timelock.purses[F.game] = { { n = gameBal, price = price(), sub = 1 } }
  local purse0, other = encode(Timelock.purses[F.game]), Timelock.purses[F.stranger]
  thrown = false
  -- Thrown from the reply, after the charge and the purse were written.
  encode = function(v)
    if type(v) == "table" and v.requestId == "rollback-2" and not thrown then thrown = true; error("boom") end
    return realEncode(v)
  end
  r = request("rollback-2")
  encode = realEncode
  check("lua-patch@1.0: a throwing request gives back the purse it spent from", thrown and tostring(r.error):match("boom")
    and Timelock.balances[F.game] == gameBal and encode(Timelock.purses[F.game]) == purse0
    and Timelock.purses[F.stranger] == other, encode(r))
  thrown = false
  encode = function(v) if not thrown then thrown = true; error("boom") end return realEncode(v) end
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.stranger, Quantity = tostring(3 * U), Reference = "t405" }))
  encode = realEncode
  Lua53bPatchMode = nil
  check("lua-patch@1.0: a throwing credit rolls back", tostring(r.error):match("boom")
    and Timelock.balances[F.stranger] == sb0 + 4 and not Timelock.credited["405"], encode(r))
  Timelock.balances[F.stranger] = sb0
  -- Dust: what is below one whole RNG goes back to the sender.
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.stranger, Quantity = tostring(2 * U + 7), Reference = "t404" }))
  check("credit remainder refunded", r.credited == 2 and ob["rng-dust-refund"] and ob["rng-dust-refund"].Recipient == F.stranger
    and ob["rng-dust-refund"].Quantity == "7", encode(ob))
  Timelock.balances[F.stranger] = sb0
  TestHarness = false
  r = send({ Action = "Request-Random", Tier = "any-honest", ["Request-Id"] = "forged", ["from-process"] = F.game })
  eq("unsigned from-process is nobody on a node", r.error, "Unsigned")
  TestHarness = true

  -- The rejoin spiral (2026-11-06): validators too slow for the commit window
  -- missed a commit, rejoined at once, missed again: 108 slashes each. A
  -- fault costs only the rounds already held and keeps the validator out of
  -- new ones; there is no cooldown, so each rejoin that fails again is one
  -- more slash, never more, and Ready is the device's call (rng-validator@1.0
  -- says it only on a fresh round trip inside the commit window).
  Timelock.foundationReserveAtoms = Timelock.foundationReserveAtoms + 1000 * U
  for _, v in ipairs({ A, B, C }) do Timelock.bonds[v] = 25000 end
  local function has(list, x) for _, y in ipairs(list or {}) do if y == x then return true end end return false end
  tick(40000)
  local s = math.tointeger(info().open.round)
  local fA, fB = Timelock.validators[A].faults, Timelock.validators[B].faults
  -- Each rejoin needs the full stake back: a and b refill from earnings.
  Timelock.accruedAtoms[A], Timelock.accruedAtoms[B] = 10000 * U, 10000 * U
  -- Two of three miss the commit (as on prod): void, quorum lost.
  for k, name in ipairs({ "q1c", "q2c", "q3c", "q4c" }) do
    -- Ready refills the stake from earnings, so losses count per incident.
    local bonds = { [A] = Timelock.bonds[A], [B] = Timelock.bonds[B] }
    r = commit(C, s, name)
    check("spiral " .. k .. ": c opens round " .. s .. " with all three", r.round == s and r.error == nil, r.error)
    tick(3000)
    eq("spiral " .. k .. ": void", info().open.phase, "collecting")
    for _, v in ipairs({ A, B }) do
      local x = Timelock.validators[v]
      check("spiral " .. k .. ": one slash per incident", x.faults == (v == A and fA or fB) + k
        and Timelock.bonds[v] == bonds[v] - 1000 and x.ready == false, x.faults)
      check("spiral " .. k .. ": no cooldown", x.rejoinAt == nil and x.strikes == nil)
    end
    -- While they are out, the beacon refuses new work instead of wedging.
    eq("spiral " .. k .. ": c cannot open a round alone", commit(C, s, "q4c").error, "Too-Few-Validators")
    eq("spiral " .. k .. ": requests refused, not stuck", request("spiral-" .. k).error, "Too-Few-Validators")
    check("spiral " .. k .. ": no further slash while suspended",
      Timelock.bonds[A] == bonds[A] - 1000 and Timelock.bonds[B] == bonds[B] - 1000)
    check("spiral " .. k .. ": ready at once, no cooldown", ready(A).ready == true and ready(B).ready == true)
  end
  -- Overlapping rounds: c holds rounds s and s+1 (committed) and s+2 (in its
  -- set), then goes dark. It is slashed for those three and nothing after.
  for _, v in ipairs({ A, B, C }) do Timelock.bonds[v] = 25000 end
  local fC = Timelock.validators[C].faults
  commit(A, s, "o1a"); commit(B, s, "o1b"); commit(C, s, "o1c")
  commit(A, s + 1, "o2a"); commit(B, s + 1, "o2b"); commit(C, s + 1, "o2c")
  commit(A, s + 2, "o3a"); commit(B, s + 2, "o3b")
  check("c is in round s+2's set", has(Timelock.opens[tostring(s + 2)].active, C))
  tick(3000)
  check("missed commit: c suspended", Timelock.validators[C].ready == false and Timelock.bonds[C] == 24000)
  for _, x in ipairs({ { s, "o1" }, { s + 1, "o2" }, { s + 2, "o3" } }) do
    reveal(A, x[1], x[2] .. "a"); reveal(B, x[1], x[2] .. "b")
  end
  eq("round s+2 finalized without c", info().round, s + 2)
  for k, n in ipairs({ "o4", "o5" }) do
    commit(A, s + 2 + k, n .. "a")
    check("round " .. (s + 2 + k) .. " not given to c", not has(Timelock.opens[tostring(s + 2 + k)].active, C))
    commit(B, s + 2 + k, n .. "b")
    reveal(A, s + 2 + k, n .. "a"); reveal(B, s + 2 + k, n .. "b")
    tick(10000)
  end
  eq("rounds go on without c", info().round, s + 4)
  check("one incident: slashed for the three rounds it held, no more",
    Timelock.bonds[C] == 22000 and Timelock.validators[C].faults == fC + 3, Timelock.bonds[C])
  eq("owed outputs block Ready", ready(C).error, "Not-In-Good-Standing")
  tick(60000)
  check("complete rounds wait for their crack", Timelock.opens[tostring(s)] ~= nil and Timelock.opens[tostring(s + 1)] ~= nil)
  -- Attack (liveness): a stuck round tells crackers how long to keep trying,
  -- does not hold the pipeline, and is abandoned (refunded) after 7 days.
  local held = info().revealing[1]
  check("a stuck round is published not abandonable, until 7 days past its deadline", held.round == s
    and held.abandonable == false and held.abandonAt == held.revealDeadline + 7 * 86400000, encode(held))
  Timelock.params.maxInFlight = 1
  tick(1)
  eq("late rounds do not fill the pipeline", info().nextRoundAt, Timelock.lastOpenAt)
  Timelock.params.maxInFlight = 3
  tick(7 * 86400000)
  check("held rounds abandoned after 7 days, the Treasury still funded", Timelock.treasuryAtoms >= 10 * U
    and Timelock.opens[tostring(s)] == nil and Timelock.opens[tostring(s + 1)] == nil)
  eq("still nothing more slashed", Timelock.bonds[C], 22000)
  eq("rejoin needs the full stake back", ready(C).error, "Stake-Too-Low")
  Timelock.accruedAtoms[C] = 3000 * U
  check("c turns itself on again, refilled from earnings", ready(C).ready == true and Timelock.bonds[C] == 25000)
  for _, v in ipairs({ A, B, C }) do Timelock.bonds[v] = 25000 end

  -- Heartbeat on (the default), rounds run from the Foundation reserve. A
  -- process subscription binds before reveal and receives an authenticated push.
  Timelock.pending = {}
  local open = math.tointeger(info().open.round)
  configure({ heartbeat = 0 })
  r = commit(A, open, "r9a")
  eq("heartbeat off: no round without a request", r.error, "Nothing-Pending")
  configure({ heartbeat = 1 })
  local treasuryBeforeSubscription = Timelock.treasuryAtoms
  r = send(delivery(F.game, { Action = "Subscribe", ["Subscription-Id"] = "game-feed", Rounds = "2" }))
  check("subscription binds to the open pre-reveal round", r.effectiveRound == open and r.endRound == open + 1, r.error)
  eq("fixed subscription price funds Treasury", Timelock.treasuryAtoms - treasuryBeforeSubscription, U)
  r = send(wallet(F.game, { Action = "Subscribe", ["Subscription-Id"] = "wallet-feed", Rounds = "2" }))
  eq("secure push subscriptions require a process", r.error, "Process-Required")
  r = commit(A, open, "r9a")
  check("heartbeat on: a funded round opens with nobody requesting", r.error == nil, r.error)
  eq("new round takes the new T", Timelock.opens[tostring(open)].T, F.T2)
  commit(B, open, "r9b"); commit(C, open, "r9c")
  r = send(wallet(A, { Action = "Exit" }))
  check("validator exits new work immediately but keeps committed obligation",
    r.exiting == true and r.obligations[1] == open, r.error)
  r = send(wallet(A, { Action = "Finalize-Exit" }))
  eq("bond stays locked while committed work is unfinished", r.error, "Validator-Busy")
  reveal(A, open, "r9a"); reveal(B, open, "r9b")
  r, ob = reveal(C, open, "r9c")
  local pushed = ob["rng-subscription-1"] and json.decode(ob["rng-subscription-1"].Data)
  check("subscriber receives a secure per-round push",
    ob["rng-subscription-1"] and ob["rng-subscription-1"].target == F.game
      and pushed.results[1].subscriptionId == "game-feed" and #pushed.results[1].value == 64)
  r, ob = send(wallet(A, { Action = "Finalize-Exit" }))
  check("validator exits as soon as assigned work settles",
    r.exited == true and ob["rng-bond-refund"] and ob["rng-bond-refund"].Recipient == A)
  r = send(delivery(F.game, { Action = "Subscribe", ["Subscription-Id"] = "late-feed", Rounds = "1" }))
  eq("subscription after reveal starts on the next open round", r.effectiveRound, open + 1)
  -- P7: at most MAX_SUBSCRIPTIONS live subscriptions per subscriber.
  Timelock.balances[F.game] = Timelock.balances[F.game] + 100
  local refusedAt = nil
  for k = 1, 20 do
    r = send(delivery(F.game, { Action = "Subscribe", ["Subscription-Id"] = "cap-" .. k, Rounds = "1" }))
    if r.error and not refusedAt then refusedAt = r.error end
  end
  local live = 0
  for _, sub in pairs(Timelock.subscriptions) do if sub.subscriber == F.game then live = live + 1 end end
  check("subscriptions capped per subscriber", refusedAt == "Too-Many-Subscriptions" and live == 16, tostring(refusedAt) .. " " .. live)

  r, ob = send(wallet(F.owner, { Action = "Gov.Remove-Validator", Validator = B }))
  check("removal refunds the full bond", ob["rng-bond-refund"] and ob["rng-bond-refund"].Recipient == B
    and ob["rng-bond-refund"].Quantity == string.format("%d", 25000 * U) and Timelock.validators[B] == nil)
  -- The rhythm: round r is due every targetIntervalMs from the anchor. An early
  -- round waits for its slot; a late one opens as soon as cadenceMs allows.
  -- (The rhythm parameters, like every parameter, apply at once.)
  r = configure({ targetIntervalMs = 500, cadenceMs = 100, maxInFlight = 3, catchUpMs = 30000 })
  check("rhythm changes apply at once", r.ok == true and r.queued == nil and Timelock.params.targetIntervalMs == 500
    and Timelock.params.cadenceMs == 100, encode(r))
  local anchor = clock
  Timelock.rhythmAt, Timelock.rhythmRound, Timelock.lastOpenAt, Timelock.rhythmMs = anchor, Timelock.next - 1, anchor, 500
  tick(1)
  eq("on the rhythm: the next round waits for its slot", info().nextRoundAt, anchor + 500)
  Timelock.rhythmRound, Timelock.lastOpenAt = Timelock.next - 10, anchor + 20000
  tick(1)
  eq("behind the rhythm: the next round opens after cadenceMs only", info().nextRoundAt, anchor + 20100)
  Timelock.rhythmAt = 0
  tick(1)
  eq("no anchor yet: cadenceMs alone", info().nextRoundAt, anchor + 20100)
  eq("rhythm parameters checked", configure({ maxInFlight = 0 }).error, "Bad-Parameter")
  -- A new interval starts a fresh rhythm one interval after the last open; it
  -- never extrapolates from an anchor laid at the old one (2026-11-15: 500 ->
  -- 5000 on an anchor ~1,900 rounds old put nextRoundAt 2.3 h out and stalled).
  Timelock.rhythmAt, Timelock.rhythmRound, Timelock.lastOpenAt = clock - 1000000, Timelock.next - 2000, clock - 1000
  r = configure({ targetIntervalMs = 5000 })
  check("interval 500 -> 5000 applies", r.ok == true and Timelock.params.targetIntervalMs == 5000, encode(r))
  check("a new interval does not push nextRoundAt past now + interval",
    info().nextRoundAt <= info().at + 5000, info().nextRoundAt - info().at)
  -- One rhythm: with the heartbeat on, no live subscription and nothing
  -- pending, a round is still due every targetIntervalMs.
  r = configure({ targetIntervalMs = 500 })
  check("interval back to 500", r.ok == true and Timelock.params.targetIntervalMs == 500, encode(r))
  local subs = Timelock.subscriptions
  Timelock.subscriptions, Timelock.pending[tostring(Timelock.next)] = {}, nil
  local opened = clock
  Timelock.rhythmAt, Timelock.rhythmRound, Timelock.lastOpenAt, Timelock.rhythmMs = opened, Timelock.next - 1, opened, 500
  tick(1)
  eq("nothing pending: the next round is due targetIntervalMs after the last", info().nextRoundAt, opened + 500)
  check("nextRoundAt published as an integer", base.beaconinfo:find('"nextRoundAt":' .. string.format("%d", opened + 500) .. '[,}]') ~= nil)
  Timelock.subscriptions = subs
  Timelock.params.targetIntervalMs, Timelock.params.cadenceMs = 0, 0

  -- v3: permissionless join, the active set, reserve fallback, governance.
  local D, E, X, Y = F.w[1], F.w[2], F.w[3], F.w[4]
  tick(30000) -- past the rhythm test's lastOpenAt
  local DAY = 86400000
  local seqs = {}
  local function seqOf(ob)
    for _, m in pairs(ob or {}) do
      if m.Action == "Transfer" then seqs[#seqs + 1] = tonumber(m["X-Transfer-Sequence"]) end
    end
  end
  local refN = 200
  local function bond(v, rngAmount)
    refN = refN + 1
    local res, out = send(delivery(F.token, { Action = "Credit-Notice", Sender = v, Quantity = tostring(rngAmount * U),
      ["X-Bond"] = "true", Reference = "t" .. refN }))
    seqOf(out)
    return res, out
  end
  local function dao(fields) local res, out = send(delivery(F.dao, fields)); seqOf(out); return res, out end
  local function rank() local out = {} for _, v in ipairs(json.decode(base.beaconvalidators)) do out[v.address] = v end return out end

  -- Join by bond; rank by capped bond, then seniority (D8).
  bond(D, 100000); bond(E, 25000); bond(X, 25000)
  r = bond(X, 975000)
  eq("a registered validator tops up past the cap", Timelock.bonds[X], 1000000)
  for _, v in ipairs({ D, E, X }) do ready(v) end
  eq("ready needs the full stake: all four ready", info().health.eligible, 4)
  configure({ maxActive = 2 })
  local act = rank()
  check("bond capped at 4 x stake: a bigger, newer bond cannot outrank an incumbent at the cap",
    act[D].rank == 1 and act[X].rank == 2 and act[D].active and act[X].active, encode(act[D]))
  check("equal capped bond: the earlier joiner ranks first", act[C].rank == 3 and act[E].rank == 4
    and not act[C].active and not act[E].active)
  eq("maxActive bounds the active set", info().health.active, 2)
  Timelock.bonds[X] = 25000
  tick()
  act = rank()
  check("ranking follows the bond: c (older) ahead of x at equal bond", act[C].rank == 2 and act[C].active and not act[X].active)
  configure({ maxActive = 2, maxValidators = 4 })
  r, ob = bond(Y, 25000)
  check("registry full: a new bond is refunded", r.error == "Registry-Full" and ob["rng-refund"]
    and ob["rng-refund"].Quantity == string.format("%d", 25000 * U) and Timelock.validators[Y] == nil, r.error)
  configure({ maxValidators = 256 })
  r = bond(Y, 25000)
  check("room again: y registered", Timelock.validators[Y] ~= nil and r.bond == 25000, r.error)
  eq("registry published whole in beaconvalidators", #json.decode(base.beaconvalidators), 5)
  check("beaconinfo lists earnedAtoms per validator", info().validators[1].earnedAtoms ~= nil)
  -- Attack (P6): squatting the registry. A full registry evicts (and refunds)
  -- its lowest-ranked entry that never sent Ready; one idle for 7 days anyone evicts.
  local Z = string.rep("z", 43)
  configure({ maxValidators = 5 })
  -- Attack (P6b): a fresh registration is not bumped at once by the next bond.
  r, ob = bond(Z, 25000)
  check("full registry: an entry registered under an hour ago is not evicted", r.error == "Registry-Full"
    and Timelock.validators[Y] ~= nil and Timelock.validators[Z] == nil and ob["rng-evicted-refund"] == nil
    and ob["rng-refund"] and ob["rng-refund"].Recipient == Z, encode(r))
  Timelock.validators[Y].joinedAt = clock - 3600000
  r, ob = bond(Z, 25000)
  check("full registry: a new bond evicts the lowest-ranked never-ready entry", r.bond == 25000 and Timelock.validators[Z]
    and Timelock.validators[Y] == nil and ob["rng-evicted-refund"] and ob["rng-evicted-refund"].Recipient == Y
    and ob["rng-evicted-refund"].Quantity == string.format("%d", 25000 * U), encode(ob))
  eq("a ready validator is never evicted", send(wallet(F.stranger, { Action = "Evict-Idle", Validator = C })).error, "Has-Been-Ready")
  eq("not before 7 days idle", send(wallet(F.stranger, { Action = "Evict-Idle", Validator = Z })).error, "Too-Early")
  Timelock.validators[Z].joinedAt = clock - 7 * DAY
  r, ob = send(wallet(F.stranger, { Action = "Evict-Idle", Validator = Z }))
  check("anyone evicts a validator idle 7 days, its bond refunded", r.evicted == Z and Timelock.validators[Z] == nil
    and ob["rng-evicted-refund"] and ob["rng-evicted-refund"].Recipient == Z, encode(r))
  refN = refN + 1
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = Y, Quantity = tostring(25000 * U + 3),
    ["X-Bond"] = "true", Reference = "t" .. refN }))
  seqOf(ob)
  check("bond remainder refunded", r.bond == 25000 and ob["rng-dust-refund"] and ob["rng-dust-refund"].Quantity == "3", encode(ob))
  configure({ maxValidators = 256 })

  -- Attack (P2): bonding past the incumbents buys rank, not every seat: a
  -- quarter of the seats go to the validators ready the longest.
  ready(Y)
  for _, v in ipairs({ E, X, Y }) do Timelock.bonds[v] = 100000 end
  Timelock.validators[C].readyAt = 1
  configure({ maxActive = 4 })
  act = rank()
  check("seniority seat: the longest-ready incumbent keeps a seat it is outbid for",
    act[C].rank == 5 and act[C].active and act[D].active and act[E].active and act[X].active and not act[Y].active
    and info().health.active == 4, encode(act[C]))
  for _, v in ipairs({ E, X, Y }) do Timelock.bonds[v] = 25000 end
  configure({ maxActive = 2 })
  Timelock.validators[Y].ready = false

  -- An empty reserve: heartbeat rounds stop, request rounds go on.
  Timelock.foundationReserveAtoms = 0
  tick()
  local rd = math.tointeger(info().open.round)
  eq("reserve empty: request-driven", info().mode, "request-driven")
  eq("reserve empty: health degraded", info().health.status, "degraded")
  check("beaconinfo.at is the slot's time", info().at == clock)
  eq("reserve empty, nothing pending: no round", commit(D, rd, "d1d").error, "Nothing-Pending")
  -- A request on a round nobody opens is refunded after abandonAfterMs.
  local bal0 = Timelock.balances[F.game]
  r = request("stuck-1")
  eq("stuck request bound", r.round, rd)
  tick(30000)
  eq("not refunded before abandonAfterMs", Timelock.balances[F.game], bal0 - 4)
  r, ob = tick(30000)
  check("stuck collecting round refunded and the process told", Timelock.balances[F.game] == bal0
    and Timelock.pending[tostring(rd)] == nil and ob["rng-abandoned-" .. rd .. "-1"]
    and json.decode(ob["rng-abandoned-" .. rd .. "-1"].Data).requestId == "stuck-1")
  eq("the round keeps its number", math.tointeger(info().open.round), rd)
  -- Pay and request in one message (a wallet: its value is in the round record).
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.stranger, Quantity = tostring(4 * U),
    ["X-Request-Id"] = "pay-1", Reference = "t300" }))
  check("pay-and-request: credited and bound in one slot", r.credited == 4 and r.round == rd and r.requestId == "pay-1"
    and r.balance == 0 and Timelock.pending[tostring(rd)][1].requester == F.stranger, encode(r))
  r = request("rd-1")
  r = commit(D, rd, "d1d")
  check("reserve empty with a request: the round opens unsponsored", r.error == nil and Timelock.opens[tostring(rd)].sponsorAtoms == nil, r.error)
  commit(C, rd, "d1c")
  reveal(D, rd, "d1d")
  r, ob = reveal(C, rd, "d1c")
  local rec = json.decode(base["beaconround-" .. (rd % 8)])
  local pushed = ob["rng-result-1"] and json.decode(ob["rng-result-1"].Data).results[1].value
  check("round record lists its requests with their values", rec.round == rd and #rec.requests == 2 and rec.served == 2
    and rec.requests[1].requester == F.stranger and rec.requests[1].requestId == "pay-1" and #rec.requests[1].value == 64
    and rec.requests[2].value == pushed, encode(rec.requests))
  eq("expired subscriptions are deleted", next(Timelock.subscriptions), nil)
  -- Every eligible validator paused: halted.
  for _, v in ipairs({ C, D, E, X, Y }) do send(wallet(v, { Action = "Pause" })) end
  eq("no eligible validators: halted", info().health.status, "halted")
  for _, v in ipairs({ C, D, E, X, Y }) do ready(v) end
  Timelock.foundationReserveAtoms = 1000 * U
  tick()
  eq("validators back, reserve funded: ok", info().health.status, "ok")
  eq("health since the last change", info().health.since, clock)

  -- Owners (vendor/gov.lua): the launch wallet bootstraps and renounces; the
  -- DAO's money and code actions wait for Effective-At >= receipt + 24 h and
  -- open the exit hatch while they wait; its harmless actions apply at once.
  -- Replies are asserted as the raw text the node returns.
  local function out() return base.results.output.data end
  local function gov() return info().gov end
  local FLOOR = 86400000
  local function earnedAtomsOf(a)
    return (math.tointeger(tonumber(Timelock.accrued[a]) or 0) or 0) * U + (math.tointeger(tonumber(Timelock.accruedAtoms[a]) or 0) or 0)
  end
  -- The earliest Effective-At the next message may name (send adds 100 ms).
  local function at(extra) return string.format("%d", clock + 100 + FLOOR + (extra or 0)) end
  -- Set-Successor and Move-Reserve wait the reserve floor: 7 days.
  local RESERVE_FLOOR = 7 * DAY
  local function atR(extra) return string.format("%d", clock + 100 + RESERVE_FLOOR + (extra or 0)) end
  local RESERVE_VERB = { ["Gov.Set-Successor"] = true, ["Gov.Move-Reserve"] = true }
  local function apply(id) local res, o = send(wallet(F.stranger, { Action = "Gov.Apply", ["Gov-Id"] = tostring(id) })); seqOf(o); return res, o end
  -- White box: the clock stands still in most of these tests, so a pending
  -- entry is made due by moving its Effective-At (one test below waits the
  -- real 24 h instead).
  local function due(id) Timelock.gov.pending[tostring(id)].effectiveAt = clock end
  -- A money action from `pid` (default the DAO): proposed for the floor, made due, applied by a stranger.
  local function enact(fields, pid)
    fields["Effective-At"] = fields["Effective-At"] or (RESERVE_VERB[fields.Action] and atR() or at())
    local res, o = send(delivery(pid or F.dao, fields))
    seqOf(o)
    if not res.pending then return res, o end
    due(res.pending.id)
    return apply(res.pending.id)
  end
  dao({ Action = "Gov.Pause" })
  eq("no DAO yet: a DAO delivery is nobody", out(), '{"error":"Not authorised"}')
  send(wallet(F.stranger, { Action = "Gov.Set-Dao", Dao = F.dao }))
  eq("a stranger cannot set the DAO", out(), '{"error":"Not authorised","ok":false}')
  send(wallet(F.guardian, { Action = "Gov.Set-Dao", Dao = F.guardian }))
  eq("the would-be guardian is nobody", out(), '{"error":"Not authorised","ok":false}')
  local forgedDao = wallet(F.stranger, { Action = "Gov.Set-Dao", Dao = F.stranger })
  forgedDao["from-process"] = F.dao
  send(forgedDao)
  eq("a wallet forging the DAO's from-process cannot set the DAO", out(), '{"error":"Not authorised","ok":false}')
  send({ target = SELF, Action = "Gov.Set-Dao", Dao = F.stranger, ["from-process"] = F.dao })
  eq("an unsigned delivery is nobody", out(), '{"error":"Not authorised","ok":false}')
  send(wallet(F.owner, { Action = "Gov.Renounce-Wallet" }))
  eq("the wallet cannot renounce before a DAO is set", out(), '{"error":"Set a DAO first","ok":false}')
  send(wallet(F.owner, { Action = "Gov.Set-Dao", Dao = "x" }))
  eq("a DAO must be a process id", out(), '{"error":"Dao must be a 43-character process id","ok":false}')
  send(wallet(F.owner, { Action = "Gov.Set-Dao", Dao = F.dao }))
  eq("the wallet sets the DAO at once (bootstrap)", out(), '{"dao":"' .. F.dao .. '","ok":true}')
  check("beaconinfo publishes the owners", base.beaconinfo:find('"gov":{"approved":"","approvedAt":0,"code":"","dao":"' .. F.dao
    .. '","version":0,"wallet":true}', 1, true) ~= nil, base.beaconinfo:match('"gov":%b{}'))
  check("no governor or guardian; an empty queue and a closed hatch are published", info().governor == nil
    and info().guardian == nil and Timelock.guardian == nil and #info().govPending == 0 and info().hatch == false
    and info().exitFloorMs == FLOOR, encode(info().govPending))
  check("the owner change is checkpointed at once", state().owners and state().owners.dao == F.dao)
  for _, gone in ipairs({ "Gov.Handover", "Gov.Clear-Guardian" }) do
    send(wallet(F.owner, { Action = gone, Governor = F.dao, ["Gov-Id"] = "1" }))
    eq(gone .. " is gone", out(), '{"error":"unknown action \'' .. gone .. '\'"}')
  end
  send(wallet(F.owner, { Action = "GOV.SETDAO", DAO = F.dao }))
  eq("verb and tag names fold case, - and _", out(), '{"dao":"' .. F.dao .. '","ok":true}')

  -- Harmless parameters apply on receipt; money ones wait for Effective-At.
  r = dao({ Action = "Gov.Configure", ["Abandon-After-Ms"] = "70000", catchupms = "1000" })
  check("harmless Configure applies at once, tag names normalized", r.ok == true and r.pending == nil
    and Timelock.params.abandonAfterMs == 70000 and Timelock.params.catchUpMs == 1000, encode(r))
  eq("raw Configure reply", out(), '{"ok":true}')
  r = dao({ Action = "Gov.Configure", commit_window_ms = "4000" })
  eq("a money parameter without Effective-At is refused (raw)", out(), '{"class":"money","earliest":'
    .. string.format("%d", clock + FLOOR) .. ',"error":"Effective-At-Required"}')
  r = dao({ Action = "Gov.Configure", commit_window_ms = "4000", ["Effective-At"] = at(-1) })
  check("Effective-At 1 ms short of the floor is refused", r.error == "Effective-At-Too-Soon"
    and Timelock.params.commitWindowMs == 3000 and #info().govPending == 0, encode(r))
  r = dao({ Action = "Gov.Configure", commit_window_ms = "4000", ["Effective-At"] = "soon" })
  eq("Effective-At must be a number", r.error, "Effective-At must be whole milliseconds")
  r = dao({ Action = "Gov.Configure", commit_window_ms = "4000", ["Effective-At"] = at(91 * DAY) })
  eq("Effective-At at most 90 days ahead", r.error, "Effective-At-Too-Far")
  local eff = at()
  r = dao({ Action = "Gov.Configure", commit_window_ms = "4000", ["Effective-At"] = eff })
  local cw = r.pending and r.pending.id
  eq("at the floor it is pending (raw)", out(), '{"pending":{"class":"money","effectiveAt":' .. eff
    .. ',"id":' .. tostring(cw) .. ',"verb":"Gov.Configure"}}')
  local gp = info().govPending[1]
  check("pending, published, the hatch open; nothing applied yet", Timelock.params.commitWindowMs == 3000
    and gp and gp.id == cw and gp.verb == "Gov.Configure" and gp.class == "money" and gp.effectiveAt == tonumber(eff)
    and gp.expiresAt == tonumber(eff) + 14 * DAY and gp.summary == "Gov.Configure commit_window_ms=4000"
    and info().hatch == true, encode(info().govPending))
  r = apply(cw)
  check("apply before due refused, still pending", r.error == "Too-Early" and Timelock.params.commitWindowMs == 3000
    and #info().govPending == 1, encode(r))
  eq("apply of an unknown id", apply(999).error, "Unknown-Gov-Id")
  due(cw)
  r = apply(cw)
  check("anyone applies it once due; the hatch closes", r.applied == cw and r.verb == "Gov.Configure"
    and Timelock.params.commitWindowMs == 4000 and #info().govPending == 0 and info().hatch == false, encode(r))
  eq("applied once", apply(cw).error, "Unknown-Gov-Id")
  r = dao({ Action = "Gov.Configure", ["Commit-Window-Ms"] = "4000" })
  check("a money parameter set to its current value is harmless", r.ok == true and r.pending == nil, encode(r))
  -- Fewer seats per round or in the registry, or more commits required, are
  -- money; more seats are harmless.
  local ma, mv = Timelock.params.maxActive, Timelock.params.maxValidators
  r = dao({ Action = "Gov.Configure", ["Max-Active"] = tostring(ma + 2) })
  check("more seats per round: harmless, at once", r.ok == true and Timelock.params.maxActive == ma + 2, encode(r))
  eq("more commits required is money", dao({ Action = "Gov.Configure", ["Min-Commits"] = "3" }).error, "Effective-At-Required")
  eq("fewer seats per round is money", dao({ Action = "Gov.Configure", ["Max-Active"] = tostring(ma) }).error, "Effective-At-Required")
  eq("fewer registry seats is money", dao({ Action = "Gov.Configure", ["Max-Validators"] = tostring(mv - 1) }).error,
    "Effective-At-Required")
  check("more registry seats: harmless", dao({ Action = "Gov.Configure", ["Max-Validators"] = tostring(mv + 1) }).ok == true
    and Timelock.params.maxValidators == mv + 1)
  r = enact({ Action = "Gov.Configure", ["Max-Active"] = tostring(ma), ["Max-Validators"] = tostring(mv) })
  check("a decrease applies after the floor", r.applied ~= nil and Timelock.params.maxActive == ma
    and Timelock.params.maxValidators == mv, encode(r))
  TestHarness = false
  eq("maxActive below 8 refused on a node", dao({ Action = "Gov.Configure", ["Max-Active"] = "7", ["Effective-At"] = at() }).error,
    "Bad-Parameter")
  TestHarness = true
  r = dao({ Action = "Gov.Configure", Data = encode({ cadenceMs = 7 }) })
  check("the DAO's Data is not read", r.ok == true and Timelock.params.cadenceMs == 0, r.error)
  r = configure({ cadenceMs = 9 })
  check("the wallet bootstraps at once beside the DAO", r.ok == true and Timelock.params.cadenceMs == 9, r.error)
  configure({ cadenceMs = 0 })
  eq("the DAO's wallet-signed message is not the DAO",
    send(wallet(F.dao, { Action = "Gov.Configure", ["Abandon-After-Ms"] = "90000" })).error, "Not authorised")
  local forged = wallet(F.stranger, { Action = "Gov.Configure", ["Abandon-After-Ms"] = "90000" })
  forged["from-process"] = F.dao
  eq("forged from-process (not our scheduler) refused", send(forged).error, "Not authorised")
  local mixed = delivery(F.dao, { Action = "Gov.Configure", ["Abandon-After-Ms"] = "90000" })
  mixed.commitments.x = { type = "rsa-pss-sha256", committer = F.stranger, committed = { "target", "data", "action" } }
  eq("dual signers refused", send(mixed).error, "Not authorised")
  local ownerPlus = wallet(F.owner, { Action = "Gov.Configure", ["Abandon-After-Ms"] = "90000" })
  ownerPlus.commitments.x = { type = "ed25519", committer = F.stranger, committed = { "target" } }
  eq("the wallet beside another committer is nobody", send(ownerPlus).error, "Not authorised")
  eq("another process is nobody", send(delivery(F.game, { Action = "Gov.Configure", ["Abandon-After-Ms"] = "90000" })).error,
    "Not authorised")
  eq("the scheduler without from-process is nobody", send(wallet(F.sched, { Action = "Withdraw" })).error, "Unsigned")
  TestHarness = false
  eq("T below 2^27 refused on a node", dao({ Action = "Gov.Configure", T = "134217727" }).error, "Bad-Parameter")
  TestHarness = true
  eq("refused messages changed nothing", Timelock.params.abandonAfterMs, 70000)
  r = enact({ Action = "Gov.Configure", ["Abandon-After-Ms"] = "60000", ["Commit-Window-Ms"] = "3000", ["Catch-Up-Ms"] = "30000" })
  check("a mixed Configure waits whole, then applies whole", r.applied ~= nil and Timelock.params.commitWindowMs == 3000
    and Timelock.params.abandonAfterMs == 60000, encode(r))
  for i, bad in ipairs({
    { ["Reveal-Window-Ms"] = "9999" }, { ["Reveal-Window-Ms"] = "600001", ["Abandon-After-Ms"] = "700000" },
    { ["Commit-Window-Ms"] = "499" }, { ["Commit-Window-Ms"] = "10001" }, { ["Abandon-After-Ms"] = "9999" },
    { Slash = "0" }, { Slash = "25001" }, { Slash = "2501" }, { Stake = "10000001" },
    { ["Min-Commits"] = "1" }, { ["Min-Commits"] = "3", ["Max-Active"] = "2" }, { ["Max-Active"] = "129" },
    { ["Max-Validators"] = "1025" }, { ["Max-Active"] = "64", ["Max-Validators"] = "63" },
    { Heartbeat = "2" }, { ["Round-Price"] = "0" }, { ["Request-Price"] = "0" }, { ["Subscription-Price"] = "0" },
    { ["Crack-Bounty"] = "0" }, { T = "4294967297" }, { ["Request-Price"] = "1.5" }, { ["Fair-Window-Ms"] = "0" },
    { ["Request-Price"] = "1000001" }, { ["Round-Price"] = "1000001" }, { ["Subscription-Price"] = "1000001" },
    -- Attack (G1b): a crack takes at most a slash; rounds in flight bounded;
    -- one incident at most half the stake; the rhythm cannot be stretched.
    { ["Crack-Bounty"] = "1001" }, { ["Crack-Bounty"] = "25000" }, { ["Max-In-Flight"] = "9" },
    { Slash = "2500", ["Max-In-Flight"] = "4" }, { ["Cadence-Ms"] = "60001" }, { ["Target-Interval-Ms"] = "600001" },
    { ["Abandon-After-Ms"] = "604800001" } }) do
    bad.Action = "Gov.Configure"
    eq("bound " .. i .. " rejected on proposal", dao(bad).error, "Bad-Parameter")
    bad["Effective-At"] = at()
    eq("bound " .. i .. " rejected with Effective-At too", dao(bad).error, "Bad-Parameter")
  end
  eq("bounds leave nothing pending", #info().govPending, 0)
  eq("token fixed after genesis", dao({ Action = "Gov.Configure", Token = F.stranger }).error, "Token-Locked")
  eq("predecessor fixed after genesis", dao({ Action = "Gov.Configure", Predecessor = F.stranger }).error, "Token-Locked")
  check("bounds rejected whole", Timelock.params.revealWindowMs == 10000 and Timelock.params.slash == 1000)
  -- Attack (G1): an owner tries to take the bonds. The hard bounds hold at
  -- apply: a fault takes at most a tenth of the stake, one incident at
  -- most half, whatever is voted.
  r = enact({ Action = "Gov.Configure", Slash = "2500", ["Commit-Window-Ms"] = "500" })
  check("the largest legal slash applies, after the floor, inside the bounds", r.applied ~= nil and Timelock.params.slash == 2500
    and Timelock.params.commitWindowMs == 500, encode(r))
  eq("past a tenth of the stake is refused", dao({ Action = "Gov.Configure", Slash = "2501", ["Effective-At"] = at() }).error, "Bad-Parameter")
  -- Attack: two pending changes, each legal alone, together past a bound:
  -- the bounds are checked again at apply, so the second is refused there.
  enact({ Action = "Gov.Configure", Slash = "1000" })
  local s2 = dao({ Action = "Gov.Configure", ["Max-In-Flight"] = "4", ["Effective-At"] = at() }).pending.id
  local s3 = dao({ Action = "Gov.Configure", Slash = "2500", ["Effective-At"] = at() }).pending.id
  due(s2); due(s3)
  check("each legal alone: both pending, the first applies", s2 and s3 and apply(s2).applied == s2 and Timelock.params.maxInFlight == 4)
  r = apply(s3)
  check("checked again at apply: past the bound is refused and stays pending", r.error == "Bad-Parameter" and r.govId == s3
    and Timelock.params.slash == 1000 and #info().govPending == 1, encode(r))
  check("an entry refused at apply no longer holds the hatch open", info().hatch == false)
  r = dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(s3) })
  check("the DAO cancels it at once; the hatch closes", r.cancelled == s3 and #info().govPending == 0 and info().hatch == false, encode(r))
  eq("cancel of an unknown id", dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(s3) }).error, "Unknown-Gov-Id")
  eq("a stranger cannot cancel", send(wallet(F.stranger, { Action = "Gov.Cancel", ["Gov-Id"] = "1" })).error, "Not authorised")
  enact({ Action = "Gov.Configure", ["Max-In-Flight"] = "3", ["Commit-Window-Ms"] = "3000" })

  -- G10: the DAO executes a proposal once; a redelivery does nothing.
  check("proposal executes", dao({ Action = "Gov.Pause", ["X-Dao-Proposal"] = "41" }).paused == true)
  dao({ Action = "Gov.Resume", ["X-Dao-Proposal"] = "42" })
  r = dao({ Action = "Gov.Pause", ["X-Dao-Proposal"] = "41" })
  check("the same proposal again is a no-op", r.duplicate == true and not Timelock.paused, encode(r))
  eq("raw duplicate reply", out(), '{"duplicate":true,"proposal":"41"}')
  r = dao({ Action = "Gov.Configure", Slash = "1500", ["Effective-At"] = at(), ["X-Dao-Proposal"] = "43" })
  local p43 = r.pending.id
  r = dao({ Action = "Gov.Configure", Slash = "1500", ["Effective-At"] = at(), ["X-Dao-Proposal"] = "43" })
  check("a redelivered money proposal is queued once", r.duplicate == true and #info().govPending == 1, encode(r))
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(p43) })
  -- Pause and Resume are harmless: on receipt. Only an owner may: no guardian.
  eq("the would-be guardian cannot pause", send(wallet(F.guardian, { Action = "Gov.Pause" })).error, "Not authorised")
  r = dao({ Action = "Gov.Pause" })
  check("the DAO pauses at once: heartbeat off", r.paused == true and Timelock.params.heartbeat == 0 and info().mode == "paused", r.error)
  eq("paused: no new requests", request("paused-1").error, "Paused")
  local sb = int(Timelock.balances[F.stranger], 0)
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = F.stranger, Quantity = tostring(4 * U),
    ["X-Request-Id"] = "pay-2", Reference = "t301" }))
  check("pay-and-request refused: the credit stays", r.error == "Paused" and Timelock.balances[F.stranger] == sb + 4, r.error)
  r, ob = send(wallet(F.stranger, { Action = "Withdraw", Quantity = "4" }))
  check("paused: a payer still withdraws", r.withdrawn == 4 and ob["rng-withdraw"] and ob["rng-withdraw"].Recipient == F.stranger, encode(r))
  seqOf(ob)
  eq("the would-be guardian cannot resume", send(wallet(F.guardian, { Action = "Gov.Resume" })).error, "Not authorised")
  eq("a stranger cannot pause", send(wallet(F.stranger, { Action = "Gov.Pause" })).error, "Not authorised")
  r = dao({ Action = "Gov.Resume" })
  check("the DAO resumes at once, heartbeat restored", r.paused == false and Timelock.params.heartbeat == 1 and not Timelock.paused, r.error)
  -- A harmless action may name a later Effective-At: it waits, but opens no hatch.
  r = dao({ Action = "Gov.Pause", ["Effective-At"] = string.format("%d", clock + 1000) })
  check("a later harmless action is pending, the hatch stays shut", r.pending and r.pending.class == "harmless"
    and not Timelock.paused and info().hatch == false, encode(r))
  eq("Exit-Now while only harmless actions wait", send(wallet(D, { Action = "Exit-Now" })).error, "Hatch-Closed")
  tick(1000)
  check("then it applies", apply(r.pending.id).paused == true and Timelock.paused)
  dao({ Action = "Gov.Resume" })

  -- Successor and reserve: money. The reserve moves only to the named
  -- successor, after an ack it sent since it was named (applied).
  eq("successor set only by an owner", send(wallet(F.stranger, { Action = "Gov.Set-Successor", Successor = F.successor })).error, "Not authorised")
  eq("bad successor refused", dao({ Action = "Gov.Set-Successor", Successor = "nope" }).error, "Bad-Successor")
  eq("not itself", dao({ Action = "Gov.Set-Successor", Successor = F.beacon }).error, "Bad-Successor")
  eq("move reserve must name the successor", dao({ Action = "Gov.Move-Reserve", Successor = F.successor }).error, "Bad-Successor")
  -- The successor's genesis ack arrives before it is named here: refused, resent later.
  eq("ack from an unknown process refused", send(delivery(F.stranger, { Action = "Successor-Ack" })).error, "Not-A-Successor")
  eq("ack before it is named refused", send(delivery(F.successor, { Action = "Successor-Ack" })).error, "Not-A-Successor")
  eq("ack must be attested", send(wallet(F.successor, { Action = "Successor-Ack" })).error, "Process-Required")
  r = dao({ Action = "Gov.Set-Successor", Successor = F.successor, ["Effective-At"] = at() })
  eq("the reserve floor: Set-Successor 24 h ahead is too soon", r.error, "Effective-At-Too-Soon")
  eq("... and the earliest named is 7 days on", r.earliest, clock + RESERVE_FLOOR)
  r = dao({ Action = "Gov.Set-Successor", Successor = F.successor, ["Effective-At"] = atR(-1) })
  eq("7 days less 1 ms is too soon", r.error, "Effective-At-Too-Soon")
  r = dao({ Action = "Gov.Set-Successor", Successor = F.successor, ["Effective-At"] = atR() })
  check("a pending successor is not yet the successor", r.pending and info().successor == "", encode(r))
  eq("so it cannot ack yet", send(delivery(F.successor, { Action = "Successor-Ack" })).error, "Not-A-Successor")
  due(r.pending.id)
  apply(r.pending.id)
  eq("set successor applied (raw)", out(), '{"applied":' .. r.pending.id .. ',"successor":"' .. F.successor
    .. '","verb":"Gov.Set-Successor"}')
  check("successor published, not yet acked", info().successor == F.successor and info().successorAck == false)
  eq("move reserve needs the successor's ack", dao({ Action = "Gov.Move-Reserve", Successor = F.successor }).error, "Successor-Not-Acked")
  r = send(delivery(F.successor, { Action = "Successor-Ack" }))
  check("successor ack recorded", r.acked == F.successor and info().successorAck == true, r.error)
  -- Attack: every MONEY/CODE verb from the DAO is refused short of the floor.
  local moneyVerbs = {
    { Action = "Gov.Configure", Slash = "1200" }, { Action = "Gov.Configure", ["Reveal-Window-Ms"] = "15000" },
    { Action = "Gov.Configure", Stake = "26000" }, { Action = "Gov.Configure", ["Crack-Bounty"] = "11" },
    { Action = "Gov.Configure", ["Max-In-Flight"] = "2" }, { Action = "Gov.Configure", ["Cadence-Ms"] = "200" },
    { Action = "Gov.Configure", ["Target-Interval-Ms"] = "900" }, { Action = "Gov.Configure", ["Round-Price"] = "2" },
    { Action = "Gov.Configure", ["Commit-Window-Ms"] = "2000" },
    { Action = "Gov.Set-Successor", Successor = F.stranger }, { Action = "Gov.Move-Reserve", Successor = F.successor },
    { Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1" }, { Action = "Gov.Fund-Reserve", Quantity = "1" },
    { Action = "Gov.Remove-Validator", Validator = Y }, { Action = "Gov.Set-Dao", Dao = F.stranger },
    { Action = "Gov.Approve-Code", ["Code-Root"] = string.rep("a", 64) } }
  for i, f in ipairs(moneyVerbs) do
    local name = f.Action .. " #" .. i
    local r1 = dao(f)
    f["Effective-At"] = at(-1)
    local r2 = dao(f)
    f["Effective-At"] = string.format("%d", clock - 1)
    local r3 = dao(f)
    check(name .. ": refused without Effective-At, 1 ms short, or in the past", r1.error == "Effective-At-Required"
      and r2.error == "Effective-At-Too-Soon" and r3.error == "Effective-At-Too-Soon", encode({ r1, r2, r3 }))
  end
  check("nothing short of the floor is pending or approved", #info().govPending == 0 and gov().approved == ""
    and info().hatch == false and gov().dao == F.dao and info().successor == F.successor and Timelock.params.slash == 1000)
  local reserve = Timelock.foundationReserveAtoms
  eq("Move-Reserve 24 h ahead is too soon (7-day floor)",
    dao({ Action = "Gov.Move-Reserve", Successor = F.successor, ["Effective-At"] = at() }).error, "Effective-At-Too-Soon")
  local mvId = dao({ Action = "Gov.Move-Reserve", Successor = F.successor, ["Effective-At"] = atR() }).pending.id
  due(mvId)
  r, ob = apply(mvId)
  local mv = ob["rng-reserve-move"]
  check("reserve sent to the successor as its reserve", mv and mv.target == F.token and mv.Recipient == F.successor
    and mv.Quantity == string.format("%d", reserve) and mv["X-Foundation"] == "true" and reserve > 0)
  eq("raw move reply", out(), '{"applied":' .. mvId .. ',"movedAtoms":"' .. string.format("%d", reserve) .. '","to":"'
    .. F.successor .. '","verb":"Gov.Move-Reserve"}')
  eq("reserve emptied", Timelock.foundationReserveAtoms, 0)
  eq("moved once", dao({ Action = "Gov.Move-Reserve", Successor = F.successor }).error, "Nothing-To-Move")
  r, ob = send(wallet(F.stranger, { Action = "Resend-Successor-Ack" }))
  check("anyone resends our ack to the predecessor", ob["rng-successor-ack"] and ob["rng-successor-ack"].target == F.predecessor)

  -- Attack (G3/G9): an ack does not outlive the Set-Successor it answered,
  -- and the reserve never goes to a successor that is not the named one.
  Timelock.foundationReserveAtoms = 50 * U
  local EVIL = string.rep("e", 43)
  enact({ Action = "Gov.Set-Successor", Successor = EVIL })
  eq("a named successor may ack", send(delivery(EVIL, { Action = "Successor-Ack" })).acked, EVIL)
  eq("the old successor is no longer one", send(delivery(F.successor, { Action = "Successor-Ack" })).error, "Not-A-Successor")
  eq("the reserve goes only to the named successor", dao({ Action = "Gov.Move-Reserve", Successor = F.successor }).error, "Bad-Successor")
  -- A Move-Reserve proposed while EVIL is named cannot land after EVIL is replaced.
  local evilMove = dao({ Action = "Gov.Move-Reserve", Successor = EVIL, ["Effective-At"] = atR() }).pending.id
  enact({ Action = "Gov.Set-Successor", Successor = F.successor })
  eq("renaming clears the replaced successor's ack", Timelock.successorAcks[EVIL], nil)
  due(evilMove)
  eq("EVIL's pending move fails at apply", apply(evilMove).error, "Bad-Successor")
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(evilMove) })
  eq("EVIL is paid nothing", dao({ Action = "Gov.Move-Reserve", Successor = EVIL }).error, "Bad-Successor")
  check("an ack from before the successor was named again does not count", info().successorAck == false)
  eq("so the reserve stays", dao({ Action = "Gov.Move-Reserve", Successor = F.successor }).error, "Successor-Not-Acked")
  send(delivery(F.successor, { Action = "Successor-Ack" }))
  eq("a fresh ack counts", info().successorAck, true)
  enact({ Action = "Gov.Set-Successor", Successor = "" })
  check("the successor can be cleared", info().successor == "" and info().successorAck == false)

  -- Treasury (G3/G4/G11): spends and reserve funding wait the floor and stay
  -- within a tenth of the treasury per 30-day window, never to the DAO, this
  -- beacon or the token.
  local t0 = Timelock.treasuryAtoms
  for _, to in ipairs({ F.dao, F.beacon, F.token }) do
    eq("no treasury spend to " .. to, dao({ Action = "Gov.Treasury-Spend", Recipient = to, Quantity = "1" }).error, "Bad-Recipient")
  end
  eq("a stranger cannot spend", send(wallet(F.stranger, { Action = "Gov.Treasury-Spend", Recipient = F.stranger,
    Quantity = "1" })).error, "Not authorised")
  eq("whole atoms only", dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1.5" }).error, "Bad-Quantity")
  eq("not zero", dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "0" }).error, "Bad-Quantity")
  eq("not past the treasury", dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger,
    Quantity = string.format("%d", t0 + 1) }).error, "Insufficient-Treasury")
  eq("not past a tenth of it", dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger,
    Quantity = string.format("%d", t0 // 10 + 1), ["Effective-At"] = at() }).error, "Over-Treasury-Cap")
  local tenth = t0 // 10
  local sp1 = dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = string.format("%d", tenth - 1000),
    ["Effective-At"] = at() }).pending.id
  local sp2 = dao({ Action = "Gov.Fund-Reserve", Quantity = "1000", ["Effective-At"] = at() }).pending.id
  local sp3 = dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1", ["Effective-At"] = at() }).pending.id
  check("each within the cap alone: all three pending", #info().govPending == 3 and info().hatch == true)
  due(sp1); due(sp2); due(sp3)
  r, ob = apply(sp1)
  check("treasury spend paid once applied", ob["rng-treasury-spend"] and ob["rng-treasury-spend"].Recipient == F.stranger
    and ob["rng-treasury-spend"].Quantity == string.format("%d", tenth - 1000) and Timelock.treasuryAtoms == t0 - tenth + 1000, r.error)
  eq("raw spend reply", out(), '{"applied":' .. sp1 .. ',"recipient":"' .. F.stranger .. '","spentAtoms":"'
    .. string.format("%d", tenth - 1000) .. '","treasuryAtoms":"' .. string.format("%d", t0 - tenth + 1000)
    .. '","verb":"Gov.Treasury-Spend"}')
  r = apply(sp2)
  check("reserve funding counts against the same cap: exactly a tenth", r.applied == sp2
    and Timelock.foundationReserveAtoms == 50 * U + 1000 and Timelock.treasuryAtoms == t0 - tenth, encode(r))
  r = apply(sp3)
  check("attack: the cap is checked again at apply, across spends and funding", r.error == "Over-Treasury-Cap"
    and Timelock.treasuryAtoms == t0 - tenth, encode(r))
  local tw = info().treasuryWindow
  local firstAt = Timelock.gov.outflows[1].at
  check("the rolling window is published", tw and tw.base == string.format("%d", t0) and tw.used == string.format("%d", tenth)
    and tw.remaining == "0" and tw.outflows == 2 and tw.windowMs == 30 * DAY and tw.nextDropAt == firstAt + 30 * DAY, encode(tw))
  r, ob = send(wallet(F.owner, { Action = "Gov.Treasury-Spend", Recipient = F.owner, Quantity = "1" }))
  eq("the wallet (bootstrap) is held to the same cap", r.error, "Over-Treasury-Cap")
  -- Attack: the boundary double-dip. A fixed window let a tenth go out at its
  -- end and another tenth just after, in the next one. A rolling window counts
  -- every outflow of the last 30 days: 1 ms before both drop out, still refused.
  for _, o in ipairs(Timelock.gov.outflows) do o.at = clock + 100 - 30 * DAY + 1 end
  r = apply(sp3)
  check("attack: 1 ms short of 30 days after the outflows, still over the cap", r.error == "Over-Treasury-Cap"
    and Timelock.treasuryAtoms == t0 - tenth, encode(r))
  -- Exactly 30 days after them (white box) they no longer count.
  for _, o in ipairs(Timelock.gov.outflows) do o.at = clock + 100 - 30 * DAY end
  r = apply(sp3)
  check("30 days after the outflows: the spend applies", r.applied == sp3 and #Timelock.gov.outflows == 1
    and info().treasuryWindow.used == "1", encode(r))
  -- The cap is a tenth of the treasury before the window's outflows: a
  -- second spend in the same window may take only what is left of it.
  local tw2 = info().treasuryWindow
  check("remaining = (treasury + used) / 10 - used", tw2.remaining
    == string.format("%d", (Timelock.treasuryAtoms + 1) // 10 - 1), encode(tw2))
  r, ob = send(wallet(F.owner, { Action = "Gov.Treasury-Spend", Recipient = F.owner, Quantity = "1" }))
  check("the wallet spends at once while it is an owner, within the cap", ob["rng-treasury-spend"]
    and ob["rng-treasury-spend"].Recipient == F.owner, r.error)
  seqOf(ob)
  eq("cannot fund past the treasury", dao({ Action = "Gov.Fund-Reserve", Quantity = string.format("%d", t0) }).error, "Insufficient-Treasury")

  -- Removal by the DAO waits the floor and always refunds the whole bond.
  r, ob = enact({ Action = "Gov.Remove-Validator", Validator = E })
  check("DAO removal refunds the full bond", ob["rng-bond-refund"] and ob["rng-bond-refund"].Recipient == E
    and ob["rng-bond-refund"].Quantity == string.format("%d", 25000 * U) and Timelock.validators[E] == nil, encode(r))

  -- The exit hatch. Only a passed money or code action opens it.
  local trBefore = Timelock.treasuryAtoms
  for _, f in ipairs({ { Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1", ["Effective-At"] = at() },
                       { Action = "Gov.Configure", Slash = "1200", ["Effective-At"] = at() } }) do
    send(wallet(F.stranger, f)); send(delivery(F.game, f))
  end
  check("attack: no one but the DAO can open the hatch", info().hatch == false and #info().govPending == 0)
  eq("Exit-Now with the hatch shut", send(wallet(D, { Action = "Exit-Now" })).error, "Hatch-Closed")
  eq("Exit-Now by a non-validator", send(wallet(F.stranger, { Action = "Exit-Now" })).error, "Not a validator")
  -- Two rounds D owes: one it and C committed to (D will still reveal, unpaid),
  -- one only D committed to (D withholds). Built by hand for the test.
  local rq, rw = Timelock.round + 1000, Timelock.round + 1001
  local roundBefore0, recentN, histN = Timelock.round, #Timelock.recent, #Timelock.history
  local function fake(r, commits, active)
    Timelock.opens[tostring(r)] = { round = r, phase = "reveal", firstCommitAt = clock, commitClose = clock,
      revealDeadline = clock + 60000, active = active, commits = commits, outputs = {}, used = {},
      T = F.T2, h = F.h2, sponsorAtoms = 2 * U }
  end
  fake(rq, { [C] = P.x1c.c, [D] = P.x1d.c }, { C, D })
  fake(rw, { [D] = P.x2d.c }, { D })
  r = dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1", ["Effective-At"] = at() })
  local hatchId = r.pending.id
  check("a passed money action opens the hatch", info().hatch == true)
  local dBond = Timelock.bonds[D]
  local bounty = Timelock.params.crackBounty
  r, ob = send(wallet(D, { Action = "Exit-Now" }))
  seqOf(ob)
  check("hatch exit: the bond back at once less a crack bounty per owed round, owed rounds listed", r.exited == true
    and r.refunded == dBond - 2 * bounty and r.held == 2 * bounty
    and ob["rng-bond-refund"] and ob["rng-bond-refund"].Recipient == D
    and ob["rng-bond-refund"].Quantity == string.format("%d", (dBond - 2 * bounty) * U)
    and Timelock.validators[D] == nil and Timelock.bonds[D] == nil
    and r.forfeited and r.forfeited[1] == rq and r.forfeited[2] == rw, encode(r))
  local hv = info().exitHolds and info().exitHolds[D]
  check("the hold is published", hv and hv.held == 2 * bounty and hv.rounds[1] == rq and hv.rounds[2] == rw, encode(info().exitHolds))
  r, ob = bond(D, 100000)
  check("attack: no new bond while the rounds it owed are unsettled", r.error == "Exit-Settling"
    and ob["rng-refund"] and ob["rng-refund"].Recipient == D and Timelock.validators[D] == nil, encode(r))
  local cEarned, dEarned, sEarned = earnedAtomsOf(C), earnedAtomsOf(D), earnedAtomsOf(F.stranger)
  reveal(D, rq, "x1d")
  r, ob = reveal(C, rq, "x1c")
  check("liveness: the round still finalizes with the exited validator's output", r.round == rq and r.value ~= nil, encode(r))
  check("the exited validator is paid nothing for the round it owed; the rest is shared",
    earnedAtomsOf(D) == dEarned and earnedAtomsOf(C) == cEarned + 2 * U, earnedAtomsOf(C) - cEarned)
  check("its own reveal releases that round's hold, paid once every owed round settles",
    ob["rng-exit-release-" .. D] == nil and Timelock.exitHolds[D].release == bounty and Timelock.exitHolds[D].rounds[tostring(rw)] == bounty)
  tick(60000)
  check("attack: a withheld round after a hatch exit slashes nothing (no bond to take)",
    Timelock.treasuryAtoms == trBefore and Timelock.bonds[D] == nil and Timelock.opens[tostring(rw)].late == true)
  -- Attack (crack farming): D's own other wallet cracks the round D withheld.
  -- The treasury fronts the bounty and the hold repays it; the forfeited seat
  -- earns nothing, whoever filled it.
  r, ob = crack(F.stranger, rw, D, F.crackX2.y, F.crackX2.proof)
  seqOf(ob)
  local release = ob["rng-exit-release-" .. D]
  check("the cracked round finalizes; the last settled round pays out the rest of the hold", r.round == rw
    and release and release.Recipient == D and release.Quantity == string.format("%d", bounty * U)
    and Timelock.exitHolds[D] == nil and info().exitHolds == nil, encode(ob))
  check("the treasury is made whole by the hold", Timelock.treasuryAtoms == trBefore, Timelock.treasuryAtoms - trBefore)
  local gained = (dBond - 2 * bounty) * U + bounty * U + (earnedAtomsOf(D) - dEarned) + (earnedAtomsOf(F.stranger) - sEarned)
  check("attack: exit, withhold, crack yourself nets nothing (bond back + bounty + shares <= bond)",
    gained <= dBond * U and earnedAtomsOf(F.stranger) - sEarned == bounty * U, gained - dBond * U)
  r, ob = bond(D, 100000)
  seqOf(ob)
  check("once every owed round settled it may bond again", r.bonded == 100000 and Timelock.validators[D] ~= nil, encode(r))
  -- An honest hatch exit: Y owes one round, reveals it, and gets everything back.
  local ry = Timelock.round + 1002
  fake(ry, { [C] = P.x3c.c, [Y] = P.x3y.c }, { C, Y })
  local yBond = Timelock.bonds[Y]
  r, ob = send(wallet(Y, { Action = "Exit-Now" }))
  seqOf(ob)
  check("honest exit: all but the owed round's bounty back at once", r.refunded == yBond - bounty and r.held == bounty, encode(r))
  reveal(Y, ry, "x3y")
  r, ob = reveal(C, ry, "x3c")
  seqOf(ob)
  local yr = ob["rng-exit-release-" .. Y]
  check("honest exit: once its round settles the rest comes back, the whole bond in all", r.round == ry and yr
    and math.tointeger(tonumber(yr.Quantity)) + (yBond - bounty) * U == yBond * U and Timelock.exitHolds[Y] == nil, encode(ob))
  r, ob = bond(Y, 25000)
  seqOf(ob)
  check("honest exit: bonds again at once", r.bonded == 25000, encode(r))
  -- An owed round that is abandoned (nobody cracks it) releases its hold too.
  local ra = Timelock.round + 1003
  fake(ra, { [Y] = P.x4y.c }, { Y })
  r, ob = send(wallet(Y, { Action = "Exit-Now" }))
  seqOf(ob)
  Timelock.opens[tostring(ra)].revealDeadline = clock - 7 * DAY
  r, ob = tick()
  seqOf(ob)
  check("an abandoned owed round releases its hold", Timelock.opens[tostring(ra)] == nil and Timelock.exitHolds[Y] == nil
    and ob["rng-exit-release-" .. Y] and ob["rng-exit-release-" .. Y].Quantity == string.format("%d", bounty * U), encode(ob))
  r, ob = bond(Y, 25000)
  seqOf(ob)
  -- Clean up the hand-built rounds.
  for _, k in ipairs({ rq, rw, ry }) do Timelock.rounds[tostring(k)] = nil end
  Timelock.round = roundBefore0
  while #Timelock.recent > recentN do table.remove(Timelock.recent) end
  while #Timelock.history > histN do table.remove(Timelock.history) end
  -- A payer withdraws during the hatch as at any time.
  local gb = Timelock.balances[F.game]
  r, ob = send(delivery(F.game, { Action = "Withdraw", Quantity = "1" }))
  seqOf(ob)
  check("payer withdraw during the hatch", r.withdrawn == 1 and Timelock.balances[F.game] == gb - 1
    and ob["rng-withdraw"] and ob["rng-withdraw"].Recipient == F.game, encode(r))
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(hatchId) })
  check("cancelled: the hatch closes", info().hatch == false)
  eq("Exit-Now after it closes", send(wallet(X, { Action = "Exit-Now" })).error, "Hatch-Closed")
  -- The hatch is open from receipt until Effective-At + 1 h, not until the
  -- action lapses: a 1-atom spend left unapplied cannot hold it open.
  local GRACE = 3600000
  r = dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1", ["Effective-At"] = at() })
  local holdId = r.pending.id
  Timelock.gov.pending[tostring(holdId)].effectiveAt = clock + 100 - GRACE
  tick()
  check("open up to Effective-At + 1 h", info().hatch == true)
  tick()
  check("attack: an unapplied 1-atom spend holds the hatch no longer", info().hatch == false and #info().govPending == 1)
  eq("Exit-Now once the grace has passed", send(wallet(X, { Action = "Exit-Now" })).error, "Hatch-Closed")
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(holdId) })
  -- Pending entries lapse 14 days after they were due.
  r = dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1", ["Effective-At"] = at() })
  Timelock.gov.pending[tostring(r.pending.id)].effectiveAt = clock - 14 * DAY - 1
  tick()
  check("a lapsed entry is dropped and the hatch closes", #info().govPending == 0 and info().hatch == false)
  eq("a lapsed entry cannot be applied", apply(r.pending.id).error, "Unknown-Gov-Id")
  ready(D)

  -- Code: the wallet installs directly (bootstrap); the DAO approves a root
  -- with Effective-At past the floor, and anyone uploads it, but it installs
  -- only from then on. Installed code keeps the state.
  local roundBefore = Timelock.round
  local code1 = "local prev = compute\nAhUpgrade = 1\nfunction compute(b, r, o) return prev(b, r, o) end"
  send(wallet(F.stranger, { Action = "Gov.Upgrade", Data = code1 }))
  eq("a stranger cannot install unapproved code", out(), '{"error":"No approved code","ok":false}')
  send(wallet(F.owner, { Action = "Gov.Upgrade", Data = code1 }))
  eq("the wallet installs code", out(), '{"installed":"' .. Gov.rootOf(code1) .. '","ok":true,"version":1}')
  check("installed code runs on the same state", AhUpgrade == 1 and Timelock.round == roundBefore
    and gov().code == Gov.rootOf(code1) and gov().version == 1)
  check("the install is checkpointed", state().owners.code.sha == Gov.rootOf(code1))

  -- Every Gov.* needs the scheduler's time, and time never goes back.
  local function sendAt(body, ts)
    base = compute(base, { body = body, timestamp = ts, process = SELF, slot = slot })
    slot = slot + 1
    return json.decode(base.results.output.data)
  end
  eq("a Gov.* with no time is refused", sendAt(delivery(F.dao, { Action = "Gov.Pause" }), nil).error, "No-Time")
  eq("a Gov.* at time 0 is refused", sendAt(wallet(F.owner, { Action = "Gov.Set-Dao", Dao = F.dao }), 0).error, "No-Time")
  eq("Gov.Apply needs the time too", sendAt(wallet(F.stranger, { Action = "Gov.Apply", ["Gov-Id"] = "1" }), nil).error, "No-Time")
  eq("Exit-Now with no time is refused", sendAt(wallet(D, { Action = "Exit-Now" }), nil).error, "No-Time")
  eq("a Gov.* older than the last one is refused", sendAt(delivery(F.dao, { Action = "Gov.Pause" }), clock - 1000).error,
    "Time-Went-Back")
  check("so nothing changed", not Timelock.paused and Timelock.validators[D] ~= nil)
  -- Nothing the wallet set going may outlive it (no approval, no queue).
  local pq = dao({ Action = "Gov.Treasury-Spend", Recipient = F.stranger, Quantity = "1", ["Effective-At"] = at() }).pending.id
  send(wallet(F.owner, { Action = "Gov.Renounce-Wallet" }))
  eq("attack: no renounce while an action (a puppet DAO's) is queued", out(), '{"error":"Gov-Queue-Not-Empty","ok":false}')
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(pq) })
  dao({ Action = "Gov.Approve-Code", ["Code-Root"] = string.rep("d", 64), ["Effective-At"] = at() })
  send(wallet(F.owner, { Action = "Gov.Renounce-Wallet" }))
  eq("attack: no renounce while a DAO code approval is pending", out(), '{"error":"Gov-Queue-Not-Empty","ok":false}')
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = "code" })
  -- The wallet's own approval (timeless, bootstrap) does not outlive it.
  local wroot = string.rep("e", 64)
  send(wallet(F.owner, { Action = "Gov.Approve-Code", ["Code-Root"] = wroot }))
  check("the wallet approves at once", gov().approved == wroot and gov().approvedAt == 0)

  -- Renounce: one way; the wallet's alone; then only the DAO governs.
  dao({ Action = "Gov.Renounce-Wallet" })
  eq("the DAO cannot renounce the wallet", out(), '{"error":"Not authorised","ok":false}')
  send(wallet(F.owner, { Action = "Gov.Renounce-Wallet" }))
  eq("the wallet renounces", out(), '{"ok":true,"wallet":false}')
  check("renouncing clears the wallet's code approval", gov().approved == "" and gov().approvedAt == 0, encode(gov()))
  eq("so its root cannot install", send(wallet(F.stranger, { Action = "Gov.Upgrade", Data = "x" })).error, "No approved code")
  -- Attack: the renounced wallet tries every lever.
  eq("the wallet is out of Configure", configure({ cadenceMs = 9 }).error, "Not authorised")
  for _, f in ipairs({ { Action = "Gov.Configure", ["Request-Price"] = "5" }, { Action = "Gov.Pause" }, { Action = "Gov.Resume" },
      { Action = "Gov.Treasury-Spend", Recipient = F.owner, Quantity = "1" }, { Action = "Gov.Fund-Reserve", Quantity = "1" },
      { Action = "Gov.Set-Successor", Successor = F.owner }, { Action = "Gov.Remove-Validator", Validator = C },
      { Action = "Gov.Cancel", ["Gov-Id"] = "code" }, { Action = "Gov.Treasury-Spend", Recipient = F.owner, Quantity = "1",
        ["Effective-At"] = at() } }) do
    eq("the renounced wallet: " .. f.Action, send(wallet(F.owner, f)).error, "Not authorised")
  end
  send(wallet(F.owner, { Action = "Gov.Set-Dao", Dao = F.owner }))
  eq("the wallet cannot take the DAO seat", out(), '{"error":"Not authorised","ok":false}')
  send(wallet(F.owner, { Action = "Gov.Approve-Code", ["Code-Root"] = string.rep("b", 64) }))
  eq("the wallet cannot approve code", out(), '{"error":"Not authorised","ok":false}')
  local code2 = "local prev = compute\nAhUpgrade = 2\nfunction compute(b, r, o) return prev(b, r, o) end"
  send(wallet(F.owner, { Action = "Gov.Upgrade", Data = code2 }))
  eq("the renounced wallet cannot install code", out(), '{"error":"No approved code","ok":false}')
  check("the renounced wallet changed nothing", #info().govPending == 0 and gov().approved == "" and gov().dao == F.dao
    and gov().wallet == false and Timelock.params.requestPrice == 4 and not Timelock.paused)
  local root2 = Gov.rootOf(code2)
  dao({ Action = "Gov.Approve-Code", ["Code-Root"] = root2 })
  eq("the DAO's approval needs Effective-At", out(), '{"error":"Effective-At-Required","ok":false}')
  dao({ Action = "Gov.Approve-Code", ["Code-Root"] = root2, ["Effective-At"] = at(-1) })
  eq("an approval short of the floor is refused", out(), '{"error":"Effective-At-Too-Soon","ok":false}')
  local codeAt = at()
  dao({ Action = "Gov.Approve-Code", ["Code-Root"] = root2, ["Effective-At"] = codeAt })
  eq("the DAO approves a root for its Effective-At", out(), '{"approved":"' .. root2 .. '","effectiveAt":' .. codeAt .. ',"ok":true}')
  local gpc = info().govPending[1]
  check("the pending code approval is published and opens the hatch", gpc and gpc.id == "code"
    and gpc.effectiveAt == tonumber(codeAt) and gpc.summary == "Code-Root=" .. root2 and info().hatch == true
    and gov().approvedAt == tonumber(codeAt), encode(info().govPending))
  send(wallet(F.stranger, { Action = "Gov.Upgrade", Data = code2 }))
  eq("attack: activation before Effective-At refused", out(), '{"effectiveAt":' .. codeAt .. ',"error":"Not-Yet-Effective","ok":false}')
  check("so the old code still runs", AhUpgrade == 1 and gov().code == Gov.rootOf(code1))
  -- Chunked: the parts are taken early, kept, and installed once due.
  local manifest = Sha256.hex(code2)
  send(wallet(F.stranger, { Action = "Gov.Upgrade", Part = "0", Data = manifest }))
  eq("the manifest uploads early", out(), '{"have":0,"ok":true,"part":0,"parts":1,"root":"' .. root2 .. '"}')
  send(wallet(F.stranger, { Action = "Gov.Upgrade", Part = "1", Data = code2 }))
  eq("the last part early: kept, not installed", out(), '{"effectiveAt":' .. codeAt .. ',"error":"Not-Yet-Effective","have":1,"ok":false,"parts":1}')
  check("still the old code", AhUpgrade == 1)
  GovState.approvedAt = clock -- white box: now due
  send(wallet(F.stranger, { Action = "Gov.Upgrade", Part = "1", Data = code2 }))
  eq("once due, a part sent again installs the kept upload", out(), '{"installed":"' .. root2 .. '","ok":true,"version":2}')
  check("the approval is spent and the hatch closes", AhUpgrade == 2 and gov().approved == "" and gov().approvedAt == 0
    and info().hatch == false)
  -- Cancel and lapse of a code approval.
  dao({ Action = "Gov.Approve-Code", ["Code-Root"] = string.rep("c", 64), ["Effective-At"] = at() })
  check("a second approval pending", info().hatch == true and gov().approved == string.rep("c", 64))
  eq("the DAO cancels the code approval", dao({ Action = "Gov.Cancel", ["Gov-Id"] = "code" }).cancelled, "code")
  check("cancelled: nothing approved, hatch shut", gov().approved == "" and info().hatch == false)
  dao({ Action = "Gov.Approve-Code", ["Code-Root"] = string.rep("c", 64), ["Effective-At"] = at() })
  GovState.approvedAt = clock - 14 * DAY - 1
  tick()
  check("a code approval lapses 14 days after it was due", gov().approved == "" and info().hatch == false, encode(gov()))

  -- A VM rebuilt from the checkpoint: the renounced wallet stays renounced
  -- even on lua-patch@1.0, whose checkpoint is written every 1000 messages.
  Lua53bPatchMode = true
  tick()
  local cp = base.timelockstate
  dao({ Action = "Gov.Configure", ["Abandon-After-Ms"] = "60000" })
  check("an ordinary message on lua-patch writes no checkpoint", base.timelockstate == cp)
  local dao2 = string.rep("d", 43)
  r = dao({ Action = "Gov.Set-Dao", Dao = dao2, ["Effective-At"] = at() })
  check("a pending action on lua-patch is checkpointed at once", base.timelockstate ~= cp
    and state().gov.pending[tostring(r.pending.id)] ~= nil, encode(r))
  check("the DAO's Set-Dao waits: still the old DAO", gov().dao == F.dao)
  due(r.pending.id)
  apply(r.pending.id)
  eq("the DAO names its successor DAO, once due", out(), '{"applied":' .. r.pending.id .. ',"dao":"' .. dao2 .. '","ok":true,"verb":"Gov.Set-Dao"}')
  check("an owner change on lua-patch is checkpointed at once", state().owners.dao == dao2)
  eq("the old DAO is nobody", dao({ Action = "Gov.Pause" }).error, "Not authorised")
  enact({ Action = "Gov.Set-Dao", Dao = F.dao }, dao2)
  eq("the new DAO acts", out(), '{"applied":' .. (r.pending.id + 1) .. ',"dao":"' .. F.dao .. '","ok":true,"verb":"Gov.Set-Dao"}')
  local keptId = dao({ Action = "Gov.Configure", Slash = "1100", ["Effective-At"] = at() }).pending.id
  Lua53bPatchMode = nil
  Timelock = { rev = 0 }
  tick()
  check("a rebuilt VM keeps the renounced wallet and the DAO", gov().wallet == false and gov().dao == F.dao, encode(gov()))
  check("installed code comes back approved, not running", gov().code == "" and gov().approved == root2
    and gov().approvedAt == 0 and gov().version == 2, encode(gov()))
  check("a rebuilt VM keeps the pending actions (and the hatch)", info().govPending[1] and info().govPending[1].id == keptId
    and info().hatch == true, encode(info().govPending))
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(keptId) })
  eq("the wallet stays out after a rebuild", configure({ cadenceMs = 9 }).error, "Not authorised")
  local st = state()
  st.owners = nil
  base.timelockstate, base.timelockrev = encode(st), string.format("%d", Timelock.rev + 1)
  Timelock = { rev = 0 }
  send(wallet(F.owner, { Action = "Gov.Set-Dao", Dao = F.owner }))
  eq("a checkpoint with no owners re-arms nobody", out(), '{"error":"Not authorised","ok":false}')
  Timelock.owners = { dao = F.dao, wallet = false, approved = "", approvedAt = 0, code = { sha = "", version = 2 } }
  GovState = Timelock.owners
  tick()
  -- Every Transfer carries a strictly increasing X-Transfer-Sequence.
  local increasing = #seqs >= 4
  for k = 2, #seqs do if not (seqs[k] > seqs[k - 1]) then increasing = false end end
  check("X-Transfer-Sequence strictly increasing", increasing and seqs[#seqs] == Timelock.transferSeq, table.concat(seqs, ","))

  -- State bounds (docs/PERMISSIONLESS.md). Request ids live GUARD_MS of
  -- scheduler time, whether or not rounds run; a copy of a signed request is
  -- the scheduler's to refuse.
  local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
  local function int(v, d) return math.tointeger(tonumber(v) or d) or d end
  dao({ Action = "Gov.Configure", ["Abandon-After-Ms"] = "60000" })
  local function fund(rng, ref) return send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game,
    Quantity = tostring(rng * U), Reference = ref })) end
  fund(5000, "t900")
  local copy = delivery(F.game, { Action = "Request-Random", Tier = "any-honest", ["Request-Id"] = "nt-1", id = "msg-nt-1" })
  r = send(copy)
  check("a request needs no time of its own", r.round ~= nil, r.error)
  local charged = Timelock.balances[F.game]
  r = send(copy)
  check("its replayed signed message is refused by the scheduler", r.status == 409 and Timelock.balances[F.game] == charged)
  r = send(delivery(F.game, { Action = "Request-Random", Tier = "any-honest", ["Request-Id"] = "nt-1" }))
  check("the same id in a new message within the window is a duplicate", r.duplicate == true
    and Timelock.balances[F.game] == charged, r.error)
  -- Pay at deposit: a balance buys at the prices in force when it was
  -- credited; a price change binds only later deposits.
  local Q = string.rep("q", 43)
  local function fundQ(rngAmt, ref) return send(delivery(F.token, { Action = "Credit-Notice", Sender = Q,
    Quantity = tostring(rngAmt * U), Reference = ref })) end
  local function reqQ(id) return send(wallet(Q, { Action = "Request-Random", Tier = "any-honest", ["Request-Id"] = id })) end
  fundQ(8, "t970")
  r = dao({ Action = "Gov.Configure", ["Request-Price"] = "6" })
  check("a price change is harmless: on receipt", r.ok == true and Timelock.params.requestPrice == 6, encode(r))
  r = reqQ("q-1")
  check("raise: credits bought before it still pay the old price", r.price == 4 and Timelock.balances[Q] == 4, encode(r))
  fundQ(12, "t971")
  check("a deposit after it buys at the new price: a second batch", #Timelock.purses[Q] == 2
    and Timelock.purses[Q][2].price == 6, encode(Timelock.purses[Q]))
  r = reqQ("q-2")
  eq("the oldest batch pays first, at its price", r.price, 4)
  r = reqQ("q-3")
  check("then the newer one, at its price", r.price == 6 and Timelock.balances[Q] == 6, encode(r))
  r = send(delivery(F.token, { Action = "Credit-Notice", Sender = Q, Quantity = tostring(6 * U),
    ["X-Request-Id"] = "q-pay", Reference = "t972" }))
  check("pay-and-request pays the price in force now", r.price == 6 and r.round ~= nil, encode(r))
  dao({ Action = "Gov.Configure", ["Request-Price"] = "2" })
  r = reqQ("q-4")
  check("lower: credits bought at 6 still pay 6; the emptied account is dropped", r.price == 6
    and Timelock.balances[Q] == nil and Timelock.purses[Q] == nil, encode(r))
  fundQ(3, "t973")
  r, ob = send(wallet(Q, { Action = "Withdraw", Quantity = "3" }))
  seqOf(ob)
  check("withdraw returns the unused balance at face", r.withdrawn == 3 and Timelock.purses[Q] == nil, encode(r))
  -- Attack: no drain. Credits never pay less than they were bought at, and
  -- every RNG charged is what the payer's batch held.
  for i = 1, 8 do
    dao({ Action = "Gov.Configure", ["Request-Price"] = tostring(10 + i) })
    fundQ(10 + i, "t" .. (973 + i))
  end
  dao({ Action = "Gov.Configure", ["Request-Price"] = "19" })
  r, ob = fundQ(50, "t990")
  check("at most 8 price batches: a deposit at a ninth price goes back", r.error == "Too-Many-Price-Batches"
    and ob["rng-refund"] and ob["rng-refund"].Quantity == string.format("%d", 50 * U) and Timelock.balances[Q] == 116, encode(r))
  seqOf(ob)
  local sum = 0
  for _, b in ipairs(Timelock.purses[Q]) do sum = sum + b.n end
  eq("the purse always sums to the balance", sum, Timelock.balances[Q])
  r, ob = send(wallet(Q, { Action = "Withdraw", Quantity = tostring(Timelock.balances[Q]) }))
  seqOf(ob)
  dao({ Action = "Gov.Configure", ["Request-Price"] = "4" })

  local maxSeen, accepted = 0, 0
  for i = 1, 100 do
    r = send(delivery(F.game, { Action = "Request-Random", Tier = "any-honest", ["Request-Id"] = "g-" .. i }), 30000)
    if r.round then accepted = accepted + 1 end
    maxSeen = math.max(maxSeen, seenCount())
  end
  check("requests accepted while bounding", accepted == 100, accepted)
  check("seen stays within the guard window", maxSeen <= 30, maxSeen)
  check("a forgotten id is gone", seenOf(F.game .. "|g-1") == nil)
  check("forgotten by scheduler time, not by slot count", seenOf(F.game .. "|g-90") ~= nil and seenOf(F.game .. "|g-70") == nil)
  local nShards = 0
  for k in pairs(base) do if type(k) == "string" and k:match("^timelockseen%-") then nShards = nShards + 1 end end
  check("published seen buckets stay bounded (GUARD / bucket + 2)", nShards <= 12, nShards)

  -- Abandoned rounds are listed with their slot and published in it.
  local hist = json.decode(base.timelockhistory).rounds
  local ab = base.beaconabandoned and json.decode(base.beaconabandoned)[1]
  check("abandons are published in their slot", ab and ab.refunded[1] and ab.slot ~= nil, base.beaconabandoned)
  local listed = false
  for _, e in ipairs(hist) do if e[1] == ab.round and e[2] == ab.slot and e[3] == "abandoned" then listed = true end end
  check("history maps the abandoned round to its slot", listed)
  check("history bounded", #hist <= 1024 and #hist > 0, #hist)

  -- Token references fold into creditFloor past CREDIT_KEEP: the same
  -- pattern beacon_test.lua drives past its bound.
  Timelock.creditFloor = math.max(int(Timelock.creditFloor, 0), 950)
  before = Timelock.balances[F.game]
  check("a reference at or below the floor is a duplicate", fund(1, "t950").duplicate == true and Timelock.balances[F.game] == before)

  -- Executed DAO proposals: the newest 256, older numeric ids below a floor.
  for i = 1, 300 do dao({ Action = "Gov.Resume", ["X-Dao-Proposal"] = tostring(5000 + i) }) end
  check("executed stays within EXECUTED_KEEP", count(Timelock.gov.executed) <= 256, count(Timelock.gov.executed))
  r = dao({ Action = "Gov.Pause", ["X-Dao-Proposal"] = "5001" })
  check("a pruned proposal is still a duplicate", r.duplicate == true and not Timelock.paused, encode(r))
  r = dao({ Action = "Gov.Pause", ["X-Dao-Proposal"] = "5300" })
  check("a kept proposal is a duplicate", r.duplicate == true and not Timelock.paused)

  -- History survives a cold VM (restored from its own key, not the state).
  local n = #Timelock.history
  check("history kept out of timelockstate", state().history == nil)
  Timelock = { rev = 0 }
  tick()
  eq("history restored", #Timelock.history, n)

  -- The reserve floor on the real clock (last: 7 days pass here).
  local floorAt = clock + 100 + 7 * 86400000
  r = send(delivery(F.dao, { Action = "Gov.Set-Successor", Successor = F.successor, ["Effective-At"] = string.format("%d", floorAt) }))
  local fid = r.pending and r.pending.id
  eq("real clock: Too-Early at once", send(wallet(F.stranger, { Action = "Gov.Apply", ["Gov-Id"] = tostring(fid) })).error, "Too-Early")
  tick(floorAt - clock - 200)
  eq("real clock: Too-Early 100 ms before", send(wallet(F.stranger, { Action = "Gov.Apply", ["Gov-Id"] = tostring(fid) })).error, "Too-Early")
  r = send(wallet(F.stranger, { Action = "Gov.Apply", ["Gov-Id"] = tostring(fid) }))
  check("real clock: applied at its Effective-At", clock == floorAt and r.applied == fid
    and json.decode(base.beaconinfo).successor == F.successor, encode(r))

  check("mock knew every device call", #misses == 0, table.concat(misses, ", "))

  lines[#lines + 1] = passed .. " passed, " .. failed .. " failed"
  return table.concat(lines, "\n")
end
-- Refusals, on a second, fresh process: each one leaves every balance, bond,
-- validator, round and pending action exactly as it found it.
function runRefusalTests()
  local U = F.unit
  local D = F.w[1]
  base = { ["scheduler-location"] = F.sched, process = base.process, timelockrev = "1",
    timelockstate = encode({ owners = { dao = "", wallet = true, approved = "", approvedAt = 0, code = { sha = "", version = 0 } } }) }
  Timelock = { rev = 0 }
  send(wallet(F.stranger, { Action = "Get-Info" }))
  check("refusals: a fresh process", Timelock.token == "" and next(Timelock.validators) == nil and info().round == 0)
  local function snap()
    return encode({ b = Timelock.balances, bo = Timelock.bonds, v = Timelock.validators, t = Timelock.treasuryAtoms,
      f = Timelock.foundationReserveAtoms, s = Timelock.subscriptions, p = Timelock.pending, a = Timelock.accrued,
      aa = Timelock.accruedAtoms, seq = Timelock.transferSeq, g = Timelock.gov.pending, n = Timelock.gov.nextId,
      o = Timelock.gov.outflows, dao = GovState.dao, paused = Timelock.paused, token = Timelock.token,
      h = Timelock.params.h, pre = Timelock.predecessor or "" })
  end
  local function refused(name, res, outbox, want, before)
    check(name, res.error == want and next(outbox or {}) == nil and snap() == before,
      "got " .. tostring(res.error) .. ", want " .. want .. (snap() == before and "" or " (state changed)"))
  end
  local function req(pid, fields)
    fields.Action = "Request-Random"
    return send(delivery(pid, fields))
  end
  local function sub(pid, fields)
    fields.Action = "Subscribe"
    return send(delivery(pid, fields))
  end

  -- Before genesis.
  local s0 = snap()
  local r, ob = req(F.game, { Tier = "fast", ["Request-Id"] = "x" })
  check("tier other than any-honest refused, the process told", r.error == "Tier-Unavailable"
    and ob["rng-error"] and ob["rng-error"].target == F.game and snap() == s0, r.error)
  r, ob = req(F.game, {})
  check("no Request-Id refused", r.error == "Missing-Request-Id" and snap() == s0, r.error)
  r, ob = req(F.game, { ["Request-Id"] = string.rep("i", 129) })
  check("a Request-Id over 128 bytes refused", r.error == "Missing-Request-Id" and snap() == s0, r.error)
  r, ob = req(F.game, { ["Request-Id"] = "pre" })
  check("a request before genesis refused, nothing bound", r.error == "Not-Configured" and snap() == s0
    and seenOf(F.game .. "|pre") == nil, r.error)
  r, ob = send({ target = SELF, Action = "Subscribe", ["Subscription-Id"] = "u" })
  refused("an unsigned subscription refused", r, ob, "Unsigned", s0)
  r, ob = sub(F.game, {})
  check("no Subscription-Id refused", r.error == "Missing-Subscription-Id" and snap() == s0, r.error)
  r, ob = sub(F.game, { ["Subscription-Id"] = "pre" })
  check("a subscription before genesis refused", r.error == "Not-Configured" and snap() == s0, r.error)
  -- A stray token's refund stream remembers STRAY_REFS references; past that it refuses.
  send(delivery(F.stranger, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(U), Reference = "t1" }))
  local stray = Timelock.strays[F.stranger]
  for i = 2, 256 do stray.refs[tostring(i)] = true end
  local straySeq = stray.seq
  r, ob = send(delivery(F.stranger, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(U), Reference = "t999" }))
  check("a stray token past STRAY_REFS references is refused, nothing refunded", r.error == "Not the configured token"
    and next(ob) == nil and stray.seq == straySeq and stray.refs["999"] == nil, encode(r))

  -- Genesis is checked whole.
  local cfg = json.decode(F.config)
  cfg.T, cfg.h, cfg.hProof, cfg.predecessor = nil, nil, nil, nil
  local function with(k, v) local c = {} for x, y in pairs(cfg) do c[x] = y end c[k] = v return c end
  s0 = snap()
  for _, bad in ipairs({ { "predecessor", "short" }, { "token", "short" }, { "unit", 0 } }) do
    r, ob = configure(with(bad[1], bad[2]))
    refused("genesis with a bad " .. bad[1] .. " configures nothing", r, ob, "Bad-Parameter", s0)
  end
  r = configure(cfg)
  check("genesis without h or a predecessor", r.ok == true and Timelock.token == F.token and Timelock.params.h == "", r.error)
  s0 = snap()
  r, ob = send(wallet(F.stranger, { Action = "Resend-Successor-Ack" }))
  refused("no predecessor: no ack to resend", r, ob, "No-Predecessor", s0)
  r, ob = send(delivery(F.stranger, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(5 * U), Reference = "t50" }))
  refused("after genesis another process is no token", r, ob, "Not the configured token", s0)

  -- Validators register by bond; with no h a registered one cannot commit.
  for i, v in ipairs({ A, B, C, D }) do
    send(delivery(F.token, { Action = "Credit-Notice", Sender = F.owner, Quantity = tostring(25000 * U), ["X-For"] = v,
      ["X-Bond"] = "true", Reference = "t" .. (10 + i) }))
  end
  check("four registered", Timelock.validators[D] ~= nil and Timelock.bonds[D] == 25000)
  s0 = snap()
  r, ob = commit(A, info().open.round, "r1a")
  refused("no h: a commit is refused", r, ob, "Not-Configured", s0)
  r = configure({ T = F.T, h = F.h, hProof = F.hProof })
  check("h set", r.ok == true and Timelock.params.h == F.h, r.error)
  send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(40 * U), Reference = "t20" }))
  eq("game funded", Timelock.balances[F.game], 40)
  s0 = snap()
  r, ob = sub(F.game, { ["Subscription-Id"] = "s1" })
  check("nobody ready: a subscription refused", r.error == "Too-Few-Validators" and snap() == s0, r.error)
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = "not-an-address", Quantity = tostring(4 * U),
    ["X-For"] = F.game, ["X-Request-Id"] = "bs", Reference = "t21" }))
  check("pay-and-request from a Sender that is no address: refused, nothing credited or bound",
    r.error == "Bad-Sender" and next(ob) == nil and Timelock.balances[F.game] == 40 and seenOf("not-an-address|bs") == nil, encode(r))
  check("its reference is not spent: nothing was accepted", Timelock.credited["21"] == nil)
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = "not-an-address", Quantity = tostring(4 * U),
    ["X-For"] = F.game, Reference = "t22" }))
  check("a plain credit from a Sender that is no address: refused, nothing credited",
    r.error == "Bad-Sender" and next(ob) == nil and Timelock.balances[F.game] == 40 and Timelock.credited["22"] == nil, encode(r))
  r, ob = send(delivery(F.token, { Action = "Credit-Notice", Sender = "not-an-address", Quantity = tostring(25000 * U),
    ["X-For"] = F.game, ["X-Bond"] = "true", Reference = "t23" }))
  check("a bond from a Sender that is no address: refused, nothing bonded",
    r.error == "Bad-Sender" and next(ob) == nil and Timelock.bonds[F.game] == nil and Timelock.credited["23"] == nil, encode(r))
  for _, v in ipairs({ A, B, C }) do ready(v) end

  -- Payers and subscribers.
  s0 = snap()
  send(wallet(F.owner, { Action = "Gov.Pause" }))
  local paused = snap()
  r, ob = sub(F.game, { ["Subscription-Id"] = "s1" })
  check("paused: a subscription refused", r.error == "Paused" and snap() == paused, r.error)
  send(wallet(F.owner, { Action = "Gov.Resume" }))
  check("resumed", snap() == s0)
  for _, rounds in ipairs({ "0", "31536001" }) do
    r, ob = sub(F.game, { ["Subscription-Id"] = "s1", Rounds = rounds })
    check("a subscription of " .. rounds .. " rounds refused", r.error == "Bad-Rounds" and snap() == s0, r.error)
  end
  r, ob = sub(F.stranger, { ["Subscription-Id"] = "s1", Rounds = "1" })
  check("an unfunded subscription refused", r.error == "Insufficient-Balance" and snap() == s0, r.error)
  r, ob = req(F.stranger, { ["Request-Id"] = "broke" })
  check("an unfunded request refused, nothing bound", r.error == "Insufficient-Balance" and snap() == s0
    and seenOf(F.stranger .. "|broke") == nil, r.error)
  r, ob = send(wallet(F.stranger, { Action = "Withdraw", Quantity = "1" }))
  refused("withdrawing an empty balance refused", r, ob, "Insufficient-Balance", s0)
  r, ob = send(wallet(F.game, { Action = "Withdraw", Quantity = "41" }))
  refused("withdrawing more than the balance refused", r, ob, "Insufficient-Balance", s0)
  r, ob = send(wallet(F.stranger, { Action = "Claim" }))
  refused("nothing earned: nothing to claim", r, ob, "Nothing-To-Claim", s0)

  -- Validator verbs from someone who is not one.
  for _, verb in ipairs({ "Exit", "Finalize-Exit", "Pause" }) do
    r, ob = send(wallet(F.stranger, { Action = verb }))
    refused(verb .. " from a non-validator refused", r, ob, "Not a validator", s0)
  end
  r, ob = send(wallet(A, { Action = "Finalize-Exit" }))
  refused("Finalize-Exit before Exit refused", r, ob, "Exit-Not-Requested", s0)
  r, ob = send(wallet(F.stranger, { Action = "Evict-Idle", Validator = F.stranger }))
  refused("evicting an unknown validator refused", r, ob, "Unknown validator", s0)

  -- Round 1: a, b and c open it; d registered but not in its set.
  r = req(F.game, { ["Request-Id"] = "q1" })
  local rn = r.round
  check("q1 bound", rn ~= nil, r.error)
  commit(A, rn, "r1a")
  local function roundState() local o = Timelock.opens[tostring(rn)] return encode({ o.commits, o.outputs, o.active }) end
  s0, ob = snap(), nil
  local o0 = roundState()
  r, ob = commit(A, rn, "r1b")
  check("a second commit refused", r.error == "Already-Committed" and snap() == s0 and roundState() == o0, r.error)
  r, ob = commit(D, rn, "r1b")
  check("a validator outside the round's set cannot commit", r.error == "Joined-After-Round-Opened"
    and snap() == s0 and roundState() == o0, r.error)
  commit(B, rn, "r1b")
  r = commit(C, rn, "r3c")
  eq("round 1 reveals", r.phase, "reveal")
  s0, o0 = snap(), roundState()
  r, ob = reveal(F.stranger, rn, "r1a")
  check("a reveal from a non-committer refused", r.error == "Not-Committed" and snap() == s0 and roundState() == o0, r.error)
  r, ob = reveal(A, rn, "r1a", "zz")
  check("a reveal that is no hex refused", r.error == "Bad-Reveal" and snap() == s0 and roundState() == o0, r.error)
  reveal(A, rn, "r1a")
  s0, o0 = snap(), roundState()
  r, ob = reveal(A, rn, "r1a")
  check("a second reveal refused", r.error == "Already-Revealed" and snap() == s0 and roundState() == o0, r.error)
  reveal(B, rn, "r1b")
  -- c withholds: past the deadline it is slashed (into the treasury), then cracked.
  tick(11000)
  check("c faulted", Timelock.opens[tostring(rn)].late == true and Timelock.bonds[C] == 24000)
  s0, o0 = snap(), roundState()
  r, ob = send({ target = SELF, Action = "Crack", Data = encode({ round = rn, validator = C, y = F.crack3.y, proof = F.crack3.proof }) })
  check("an unsigned crack refused", r.error == "Unsigned" and snap() == s0 and roundState() == o0, r.error)
  r, ob = crack(F.stranger, rn + 50, C, F.crack3.y, F.crack3.proof)
  check("a crack of a round not revealing refused", r.error == "Not-Revealing" and snap() == s0 and roundState() == o0, r.error)
  r, ob = crack(F.stranger, rn, A, F.crack3.y, F.crack3.proof)
  check("cracking a revealed output refused", r.error == "Nothing-To-Crack" and snap() == s0 and roundState() == o0, r.error)
  r, ob = crack(F.stranger, rn, C, "zz", F.crack3.proof)
  check("a crack that is no number below N refused", r.error == "Bad-Crack" and snap() == s0 and roundState() == o0, r.error)
  local funded = Timelock.treasuryAtoms
  Timelock.treasuryAtoms = 10 * U - 1 -- white box: the treasury cannot front the bounty
  s0, o0 = snap(), roundState()
  r, ob = crack(F.stranger, rn, C, F.crack3.y, F.crack3.proof)
  check("a valid crack the treasury cannot pay for refused", r.error == "Treasury-Bounty-Unfunded"
    and snap() == s0 and roundState() == o0 and Timelock.accruedAtoms[F.stranger] == nil, r.error)
  Timelock.treasuryAtoms = funded
  r = crack(F.stranger, rn, C, F.crack3.y, F.crack3.proof)
  check("funded again: the crack finalizes", r.value ~= nil and info().round == rn, encode(r))

  -- Ready while exiting; Finalize-Exit is the way out.
  send(wallet(D, { Action = "Exit" }))
  s0 = snap()
  r, ob = ready(D)
  check("an exiting validator cannot say Ready", r.error == "Validator-Exiting" and snap() == s0
    and Timelock.validators[D].ready == false, r.error)

  -- Governance refusals, from the wallet.
  s0 = snap()
  r, ob = send(wallet(F.stranger, { Action = "Gov.Move-Reserve", Successor = F.successor }))
  refused("a stranger cannot move the reserve", r, ob, "Not authorised", s0)
  for _, q in ipairs({ "x", "0", "-5" }) do
    r, ob = send(wallet(F.owner, { Action = "Gov.Fund-Reserve", Quantity = q }))
    refused("funding the reserve with " .. q .. " refused", r, ob, "Bad-Quantity", s0)
  end
  r, ob = send(wallet(F.owner, { Action = "Gov.Fund-Reserve", Quantity = string.format("%d", Timelock.treasuryAtoms) }))
  refused("funding past a tenth of the treasury refused", r, ob, "Over-Treasury-Cap", s0)
  local savedOutflows = Timelock.gov.outflows
  local full = {}
  for i = 1, 64 do full[i] = { at = clock, atoms = 0 } end
  Timelock.gov.outflows = full -- white box: MAX_OUTFLOWS passed actions in the window
  s0 = snap()
  r, ob = send(wallet(F.owner, { Action = "Gov.Fund-Reserve", Quantity = "1" }))
  refused("a full outflow window refuses another", r, ob, "Too-Many-Outflows", s0)
  Timelock.gov.outflows = savedOutflows
  s0 = snap()
  r, ob = send(wallet(F.owner, { Action = "Gov.Remove-Validator", Validator = F.stranger }))
  refused("removing an unknown validator refused", r, ob, "Unknown validator", s0)
  r, ob = send(wallet(F.owner, { Action = "Gov.Cancel", ["Gov-Id"] = "999" }))
  refused("cancelling an unknown id refused", r, ob, "Unknown-Gov-Id", s0)
  r, ob = send(wallet(F.owner, { Action = "Gov.Cancel", ["Gov-Id"] = "code" }))
  check("cancelling a code approval that is not there refused", r.error == "Unknown-Gov-Id" and next(ob) == nil
    and snap() == s0 and GovState.approved == "", r.error)

  -- Governance refusals, from the DAO's queue.
  send(wallet(F.owner, { Action = "Gov.Set-Dao", Dao = F.dao }))
  eq("the DAO is set", GovState.dao, F.dao)
  local function dao(fields) return send(delivery(F.dao, fields)) end
  local function at(extra) return string.format("%d", clock + 100 + 86400000 + (extra or 0)) end
  s0 = snap()
  r, ob = dao({ Action = "Gov.Set-Dao", Dao = "short", ["Effective-At"] = at() })
  refused("the DAO naming a bad successor DAO is refused on proposal", r, ob, "Dao must be a 43-character process id", s0)
  r, ob = dao({ Action = "Gov.Pause", ["Effective-At"] = at(), Note = string.rep("n", 4100) })
  refused("a proposal over MAX_ARGS_BYTES refused", r, ob, "Too-Large", s0)
  local held = {}
  for i = 1, Gov.MAX_PENDING do held[i] = dao({ Action = "Gov.Pause", ["Effective-At"] = at(i) }).pending.id end
  s0 = snap()
  r, ob = dao({ Action = "Gov.Pause", ["Effective-At"] = at() })
  refused("a full queue refuses another proposal", r, ob, "Too-Many-Pending", s0)
  for _, id in ipairs(held) do dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(id) }) end
  eq("the queue is empty again", next(Timelock.gov.pending), nil)
  -- A handler that throws on proposal (its dry run) or on apply rolls the message back.
  local realEncode = encode
  local function throwOnFund(v)
    if type(v) == "table" and v.reserveAtoms ~= nil then error("boom") end
    return realEncode(v)
  end
  s0 = snap()
  encode = throwOnFund
  r, ob = dao({ Action = "Gov.Fund-Reserve", Quantity = "1", ["Effective-At"] = at() })
  encode = realEncode
  check("a proposal whose dry run throws is refused, nothing queued", tostring(r.error):match("boom")
    and next(ob) == nil and snap() == s0, encode(r))
  local pid = dao({ Action = "Gov.Fund-Reserve", Quantity = "1", ["Effective-At"] = at() }).pending.id
  Timelock.gov.pending[tostring(pid)].effectiveAt = clock -- white box: due now
  s0 = snap()
  encode = throwOnFund
  r, ob = send(wallet(F.stranger, { Action = "Gov.Apply", ["Gov-Id"] = tostring(pid) }))
  encode = realEncode
  check("an apply that throws moves nothing and keeps the action pending", tostring(r.error):match("boom")
    and next(ob) == nil and snap() == s0 and Timelock.gov.pending[tostring(pid)] ~= nil, encode(r))
  dao({ Action = "Gov.Cancel", ["Gov-Id"] = tostring(pid) })

  check("refusals: mock knew every device call", #misses == 0, table.concat(misses, ", "))
  lines[#lines + 1] = passed .. " passed, " .. failed .. " failed"
  return table.concat(lines, "\n")
end

--- Deliver-To: a wallet (a crank) pays for a request whose result is pushed
--- to a process it names, each entry carrying the requester and the arrival
--- time. Refusals and abandonment push nothing to that process.
function runDeliverToTests()
  local U = F.unit
  local function a43(s) return (s .. string.rep("_", 43)):sub(1, 43) end
  local CRANK, POOR, CASINO = a43("crank"), a43("poor"), a43("casino")
  base = { ["scheduler-location"] = F.sched, process = base.process, timelockrev = "1",
    timelockstate = encode({ owners = { dao = "", wallet = true, approved = "", approvedAt = 0, code = { sha = "", version = 0 } } }) }
  Timelock = { rev = 0 }
  local r, ob = configure(F.config)
  check("deliver-to: genesis", r.ok == true and Timelock.params.h == F.h, r.error)
  check("deliver-to: advertised", info().features[#info().features] == "deliver-to")
  for i, v in ipairs(F.v) do
    send(delivery(F.token, { Action = "Credit-Notice", Sender = F.owner, Quantity = tostring(25000 * U), ["X-For"] = v,
      ["X-Bond"] = "true", Reference = "t" .. i }))
    ready(v)
  end
  send(delivery(F.token, { Action = "Credit-Notice", Sender = F.owner, Quantity = tostring(40 * U), ["X-For"] = CRANK, Reference = "t4" }))
  send(delivery(F.token, { Action = "Credit-Notice", Sender = F.game, Quantity = tostring(40 * U), Reference = "t5" }))
  check("deliver-to: funded", Timelock.balances[CRANK] == 40 and Timelock.balances[F.game] == 40)
  local function crank(id, to, signer)
    return send(wallet(signer or CRANK, { Action = "Request-Random", Tier = "any-honest", ["Request-Id"] = id, ["Deliver-To"] = to }))
  end

  -- Refused: nothing charged, nothing bound, nothing pushed anywhere.
  for _, bad in ipairs({ "short", F.beacon, F.token }) do
    r, ob = crank("bad-1", bad)
    check("deliver-to: " .. bad .. " refused", r.error == "Bad-Deliver-To" and next(ob) == nil
      and Timelock.balances[CRANK] == 40 and seenOf(CRANK .. "|bad-1") == nil, encode(r))
  end
  r, ob = crank("poor-1", CASINO, POOR)
  check("deliver-to: an unfunded sender is refused, nothing pushed to Deliver-To", r.error == "Insufficient-Balance"
    and next(ob) == nil, encode(ob))
  r, ob = send(delivery(F.game, { Action = "Request-Random", Tier = "fast", ["Request-Id"] = "g-bad", ["Deliver-To"] = CASINO }))
  check("deliver-to: a process's refusal goes to the process, never to Deliver-To", r.error == "Tier-Unavailable"
    and ob["rng-error"] and ob["rng-error"].target == F.game and Timelock.balances[F.game] == 40, encode(ob))
  r, ob = send(delivery(F.game, { Action = "Request-Random", ["Request-Id"] = "g-bad2", ["Deliver-To"] = "short" }))
  check("deliver-to: a process's bad Deliver-To told to the process", r.error == "Bad-Deliver-To"
    and ob["rng-error"] and ob["rng-error"].target == F.game, encode(ob))

  -- Accepted: the crank pays; a redelivery of the same id is not charged again.
  r = crank("jackpot-1/1", CASINO)
  local rd, atCasino = r.round, clock
  check("deliver-to: bound and charged to the sender", r.round == Timelock.next and r.deliverTo == CASINO
    and Timelock.balances[CRANK] == 36 and Timelock.pending[tostring(rd)][1].deliverTo == CASINO, encode(r))
  r, ob = crank("jackpot-1/1", CASINO)
  check("deliver-to: the same id again is a duplicate, never a second value", r.duplicate == true and next(ob) == nil
    and Timelock.balances[CRANK] == 36 and #Timelock.pending[tostring(rd)] == 1, encode(r))
  r = request("g-1")
  eq("deliver-to: the process's own request in the same round", r.round, rd)
  r = crank("jackpot-9/1", F.game)
  local atGame = clock
  r = send(wallet(CRANK, { Action = "Request-Random", ["Request-Id"] = "w-1" }))
  check("deliver-to: four requests in the round", r.round == rd and #Timelock.pending[tostring(rd)] == 4
    and Timelock.balances[CRANK] == 28, encode(r))
  commit(A, rd, "dt1a"); commit(B, rd, "dt1b"); commit(C, rd, "dt1c")
  reveal(A, rd, "dt1a"); reveal(B, rd, "dt1b")
  r, ob = reveal(C, rd, "dt1c")
  check("deliver-to: round finalized", type(r.value) == "string" and #r.value == 64, encode(r))
  local function want(requester, id)
    return rng.hex(rng.sha256("hyperbeam/rng/any-honest/v1/request|" .. r.value .. "|" .. requester .. "|" .. id))
  end
  local toCasino = ob["rng-result-1"] and ob["rng-result-1"].target == CASINO and json.decode(ob["rng-result-1"].Data)
  local e = toCasino and toCasino.results[1]
  check("deliver-to: RNG-Result pushed to Deliver-To with requester and arrival time", toCasino
    and ob["rng-result-1"].Action == "RNG-Result" and #toCasino.results == 1 and e.requestId == "jackpot-1/1"
    and e.requester == CRANK and e.at == atCasino and e.round == rd and e.value == want(CRANK, "jackpot-1/1")
    and toCasino.round == rd and toCasino.value == r.value, encode(ob))
  local toGame = ob["rng-result-2"] and ob["rng-result-2"].target == F.game and json.decode(ob["rng-result-2"].Data)
  check("deliver-to: a process's own entry keeps its shape; the delivered one names its requester", toGame
    and #toGame.results == 2 and toGame.results[1].requestId == "g-1" and toGame.results[1].requester == nil
    and toGame.results[1].at == nil and toGame.results[1].value == want(F.game, "g-1")
    and toGame.results[2].requestId == "jackpot-9/1" and toGame.results[2].requester == CRANK
    and toGame.results[2].at == atGame, encode(ob))
  local pushes = 0
  for _, m in pairs(ob) do if m.Action == "RNG-Result" then pushes = pushes + 1 end end
  eq("deliver-to: nothing pushed to the wallet itself", pushes, 2)
  local rec = json.decode(base["beaconround-" .. (rd % 8)])
  check("deliver-to: the round record names where each value went", rec.round == rd and #rec.requests == 4
    and rec.requests[1].deliverTo == CASINO and rec.requests[2].deliverTo == nil
    and rec.requests[4].value == want(CRANK, "w-1"), encode(rec.requests))

  -- Abandoned: refunded to the sender, nothing pushed to Deliver-To.
  r = crank("jackpot-2/1", CASINO)
  local stuck = r.round
  check("deliver-to: a second request bound", stuck == rd + 1 and Timelock.balances[CRANK] == 24, encode(r))
  tick(30000)
  r, ob = tick(30000)
  local told = false
  for _, m in pairs(ob) do if m.target == CASINO then told = true end end
  check("deliver-to: an abandoned request is refunded and Deliver-To is told nothing", Timelock.balances[CRANK] == 28
    and Timelock.pending[tostring(stuck)] == nil and not told, encode(ob))
  r, ob = crank("jackpot-2/1", CASINO)
  check("deliver-to: an abandoned id stays spent for the guard window", r.duplicate == true
    and Timelock.balances[CRANK] == 28, encode(r))
  lines[#lines + 1] = passed .. " passed, " .. failed .. " failed"
  return table.concat(lines, "\n")
end

--- The beacon may cost a little more as it is used, never in proportion to
--- use. The same messages (credit a fresh payer, withdraw it all, Get-Info)
--- are timed and their published bytes summed with 100, 4,000 and 20,000
--- addresses on the books, each both funded and left empty, in every
--- address map. Before 2026-11-21 every message copied all of them.
function runCostTests()
  local U = F.unit
  Lua53bPatchMode = true
  local ref = 900000
  local function addr43(s) return (s .. string.rep("_", 43)):sub(1, 43) end
  local function cycle(payer)
    ref = ref + 1
    local credit = send(delivery(F.token, { Action = "Credit-Notice", Sender = payer, Quantity = tostring(2 * U),
      Reference = "t" .. ref }))
    local out = send(wallet(payer, { Action = "Withdraw", Quantity = "2" }))
    local get = send(wallet(F.stranger, { Action = "Get-Info" }))
    return credit.credited == 2 and out.withdrawn == 2 and get.ok == true
  end
  -- Work is counted in Lua VM instructions where the VM can hook them (AOS):
  -- exact, and the same on a busy machine. Elsewhere (a node's Luerl), CPU time.
  local hook = type(debug) == "table" and type(debug.sethook) == "function"
  local function work(fn)
    if not hook then local t0 = os.clock(); local r = fn(); return os.clock() - t0, r end
    local ticks = 0
    debug.sethook(function() ticks = ticks + 1 end, "", 1000)
    local r = fn()
    debug.sethook()
    return ticks, r
  end
  -- 20 cycles, best of 3. Past `cap` it stops early (the old code would run
  -- the harness out of gas) and reports what it reached.
  local function measure(n, cap)
    local added = {}
    for i = 1, n do
      local funded, empty = addr43("cost-f-" .. i), addr43("cost-e-" .. i)
      Timelock.balances[funded], Timelock.purses[funded] = 1, { { n = 1, price = 4, sub = 1 } }
      Timelock.accruedAtoms[funded] = 1
      Timelock.balances[empty], Timelock.purses[empty], Timelock.accruedAtoms[empty] = 0, {}, 0
      added[#added + 1] = funded
      added[#added + 1] = empty
    end
    local best, bytes, worked = math.huge, 0, true
    for rep = 1, 3 do
      -- Clear of a checkpoint slot (every 1000 messages): that one writes the state.
      Timelock.rev = (int0(Timelock.rev) // 1000 + 1) * 1000 + 1
      local spent, b = 0, 0
      for k = 1, 20 do
        local before = {}
        for key, v in pairs(base) do if type(v) == "string" then before[key] = v end end
        local payer = addr43("cost-p-" .. n .. "-" .. rep .. "-" .. k)
        local w, ok = work(function() return cycle(payer) end)
        spent, worked = spent + w, ok and worked
        for key, v in pairs(base) do if type(v) == "string" and before[key] ~= v then b = b + #v end end
        if cap and spent > cap then break end
      end
      best, bytes = math.min(best, spent), b
      if cap and spent > cap then break end
    end
    for _, a in ipairs(added) do
      Timelock.balances[a], Timelock.purses[a], Timelock.accruedAtoms[a] = nil, nil, nil
    end
    return best, bytes, worked
  end
  -- Credit references the same width throughout, so `timelockguards` (the
  -- last 1000) holds still while we measure.
  Timelock.credited = {}
  for i = 1, 1000 do Timelock.credited[tostring(899000 + i)] = true end
  Timelock.creditFloor = 899000
  local function books() local n = 0 for _ in pairs(Timelock.balances) do n = n + 1 end return n end
  local before = books()
  local t1, b1, ok1 = measure(100)
  local t2, b2, ok2 = measure(4000, 10 * t1)
  local t3, b3, ok3 = measure(20000, 10 * t1)
  local after = books()
  Lua53bPatchMode = nil
  local unit = hook and "x100 instr" or "s"
  local detail = string.format("100: %.3f %s %d B, 4000: %.3f %s %d B, 20000: %.3f %s %d B",
    t1, unit, b1, t2, unit, b2, t3, unit, b3)
  check("cost: the measured messages ran", ok1 and ok2 and ok3, detail)
  check("cost: a payer funded then emptied leaves nothing behind", after == before,
    string.format("%d -> %d", before, after))
  check("cost: Lua time does not grow with the addresses on the books",
    t2 <= 2 * t1 and t3 <= 2 * t1, detail)
  check("cost: published bytes do not grow with the addresses on the books",
    b2 <= b1 * 1.1 and b3 <= b1 * 1.1, detail)
  lines[#lines + 1] = passed .. " passed, " .. failed .. " failed"
  return table.concat(lines, "\n")
end

function rngtest()
  local ok, out = pcall(function()
    runTimelockTests()
    lines[#lines] = nil
    runRefusalTests()
    lines[#lines] = nil
    runDeliverToTests()
    lines[#lines] = nil
    return runCostTests()
  end)
  if ok then return out end
  return "ERROR " .. tostring(out) .. "\n" .. table.concat(lines, "\n")
end
