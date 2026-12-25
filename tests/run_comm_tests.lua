-- Standalone logic tests for CommuniRaid/Comm/Comm.lua.
-- Run from the repo root:  lua5.1 tests/run_comm_tests.lua
--
-- Each simulated client loads its own copy of Comm.lua in a private globals
-- environment (setfenv) with mocked WoW APIs. A fake network routes
-- SendAddonMessage to every client on the same channel (sender included, like
-- the real GUILD echo) through a queue, and a fake clock drives C_Timer.After.

local scriptDir = (arg and arg[0] or ""):match("^(.*)[/\\]") or "."
local COMM_PATH = scriptDir .. "/../CommuniRaid/Comm/Comm.lua"

---------------------------------------------------------------------------
-- Fake world: clock, timers, network
---------------------------------------------------------------------------

local World = {}
World.__index = World

local function newWorld()
    return setmetatable({ now = 0, timers = {}, queue = {}, clients = {}, sent = {} }, World)
end

function World:advance(seconds)
    self.now = self.now + seconds
    local due, keep = {}, {}
    for _, t in ipairs(self.timers) do
        if t.at <= self.now then due[#due + 1] = t else keep[#keep + 1] = t end
    end
    self.timers = keep
    for _, t in ipairs(due) do t.fn() end
end

local function channelMembers(world, sender, channel)
    local out = {}
    for _, c in ipairs(world.clients) do
        local same =
            (channel == "GUILD" and c.guild and c.guild == sender.guild) or
            (channel == "RAID" and c.raid and c.raid == sender.raid) or
            (channel == "PARTY" and c.party and c.party == sender.party)
        if same then out[#out + 1] = c end
    end
    return out
end

-- Deliver queued messages until the network is quiet. Bounded to catch storms.
function World:flush()
    local delivered = 0
    while #self.queue > 0 do
        local msg = table.remove(self.queue, 1)
        for _, c in ipairs(channelMembers(self, msg.from, msg.channel)) do
            c:receive(msg.prefix, msg.text, msg.channel, msg.from.fullName)
        end
        delivered = delivered + 1
        assert(delivered < 10000, "message storm: network never went quiet")
    end
    return delivered
end

---------------------------------------------------------------------------
-- Simulated client
---------------------------------------------------------------------------

local Client = {}
Client.__index = Client

local function newClient(world, name, opts)
    opts = opts or {}
    local c = setmetatable({
        world = world,
        name = name,
        fullName = name .. "-Forever",
        guild = opts.guild,
        party = opts.party,
        raid = opts.raid,
        frames = {},
        sent = {},
        prefixes = {},
        received = {},
    }, Client)

    local env = setmetatable({}, { __index = _G })
    env._G = env
    env.CreateFrame = function()
        local f = { events = {} }
        function f:RegisterEvent(e) self.events[e] = true end
        function f:SetScript(_, fn) self.onEvent = fn end
        c.frames[#c.frames + 1] = f
        return f
    end
    env.C_ChatInfo = {
        RegisterAddonMessagePrefix = function(p) c.prefixes[p] = true; return true end,
        SendAddonMessage = function(prefix, text, channel)
            assert(#text <= 255, "addon message over 255 bytes: " .. #text)
            assert(not text:find("\0", 1, true), "NUL byte in addon message")
            c.sent[#c.sent + 1] = { prefix = prefix, text = text, channel = channel }
            world.queue[#world.queue + 1] = { from = c, prefix = prefix, text = text, channel = channel }
        end,
    }
    env.C_Timer = {
        After = function(sec, fn) world.timers[#world.timers + 1] = { at = world.now + sec, fn = fn } end,
    }
    env.IsInGuild = function() return c.guild ~= nil end
    env.IsInRaid = function() return c.raid ~= nil end
    env.IsInGroup = function() return c.party ~= nil or c.raid ~= nil end
    env.UnitName = function(unit) if unit == "player" then return name end end
    env.time = function() return 1700000000 + world.now end
    env.geterrorhandler = function() return function(err) error(err, 0) end end

    local chunk = assert(loadfile(COMM_PATH))
    setfenv(chunk, env)
    chunk()
    c.env = env
    c.Comm = env.CommuniRaid.Comm
    c.I = c.Comm._internal

    world.clients[#world.clients + 1] = c
    return c
end

function Client:fire(event, ...)
    for _, f in ipairs(self.frames) do
        if f.events[event] and f.onEvent then f.onEvent(f, event, ...) end
    end
end

function Client:receive(prefix, text, channel, sender)
    assert(#text <= 255, "test injected an addon message over 255 bytes")
    self:fire("CHAT_MSG_ADDON", prefix, text, channel, sender, self.fullName)
end

function Client:listen(recordType)
    self.Comm.RegisterHandler(recordType, function(record, sender)
        self.received[#self.received + 1] = { record = record, sender = sender }
    end)
end

function Client:clearSent() self.sent = {} end

-- Build a fully-formed signed record as a remote client would, without sending it.
local function forgeRecord(c, fields)
    local r = {}
    for k, v in pairs(fields) do r[k] = v end
    r.schemaVersion = r.schemaVersion or 1
    r.timestamp = r.timestamp or 1700000000
    r.hopCount = r.hopCount or 0
    r.contentHash = nil
    r.contentHash = c.I.ComputeContentHash(r)
    return r
end

-- Wrap a serialized payload in single or multi-chunk wire messages.
local function wireMessages(payload, id, chunkSize)
    chunkSize = chunkSize or 240
    local parts = {}
    for i = 1, #payload, chunkSize do parts[#parts + 1] = payload:sub(i, i + chunkSize - 1) end
    local out = {}
    for i, p in ipairs(parts) do out[i] = id .. ":" .. i .. ":" .. #parts .. ":" .. p end
    return out
end

-- Deliver a record to client c as if `sender` had sent it, using real chunk framing.
local deliverCounter = 0
local function deliver(c, record, sender, channel)
    deliverCounter = deliverCounter + 1
    for _, m in ipairs(wireMessages(c.I.Serialize(record), string.format("%x", deliverCounter))) do
        c:receive("CRAID", m, channel or "GUILD", sender or "Carol-Forever")
    end
end

-- Reassemble everything a client has sent into a list of records, one per message id.
local function sentRecords(c)
    local byId, order = {}, {}
    for _, m in ipairs(c.sent) do
        local id, idx, data = m.text:match("^(%x+):(%d+):%d+:(.*)$")
        if not byId[id] then byId[id] = {}; order[#order + 1] = id end
        byId[id][tonumber(idx)] = data
    end
    local out = {}
    for _, id in ipairs(order) do out[#out + 1] = c.I.Deserialize(table.concat(byId[id])) end
    return out
end

---------------------------------------------------------------------------
-- Tiny test runner
---------------------------------------------------------------------------

local tests, passed, failed = {}, 0, 0
local function test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end

local function eq(a, b, msg)
    if a ~= b then
        error((msg or "values differ") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2)
    end
end
local function ok(v, msg) if not v then error(msg or "expected truthy", 2) end end

local function sameRecord(a, b)
    for k, v in pairs(a) do if b[k] ~= v then return false, k end end
    for k, v in pairs(b) do if a[k] ~= v then return false, k end end
    return true
end

local function raidEvent(leader, extra)
    local r = {
        recordType = "RaidEvent",
        eventId = leader .. "-1700000000",
        raidName = "Molten Core",
        difficulty = "normal",
        startTime = 1700100000,
        leader = leader,
        tanks = 2, healers = 8, dps = 30,
        recurring = false,
    }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

---------------------------------------------------------------------------
-- Tests
---------------------------------------------------------------------------

test("prefix is registered on ADDON_LOADED (and only for our addon)", function()
    local w = newWorld()
    local a = newClient(w, "Alice", { guild = "G" })
    a:fire("ADDON_LOADED", "SomeOtherAddon")
    ok(not a.prefixes.CRAID, "registered for another addon's ADDON_LOADED")
    a:fire("ADDON_LOADED", "CommuniRaid")
    ok(a.prefixes.CRAID, "CRAID prefix not registered")
end)

test("prefix is registered on PLAYER_LOGIN as a fallback", function()
    local a = newClient(newWorld(), "Alice", { guild = "G" })
    a:fire("PLAYER_LOGIN")
    ok(a.prefixes.CRAID)
end)

test("serializer round-trips strings/numbers/booleans incl. delimiter chars", function()
    local I = newClient(newWorld(), "Alice").I
    local rec = {
        plain = "hello world",
        tricky = "a^b=c~d|e\nf\0g~41\127",
        ["key^with=delims~"] = "v",
        empty = "",
        int = 42, neg = -17, big = 1700000000123, float = 3.14159265358979, tiny = 1e-300,
        yes = true, no = false,
    }
    local s = assert(I.Serialize(rec))
    ok(not s:find("[%z\n|\127]"), "payload contains a raw control/escape char")
    local back = assert(I.Deserialize(s))
    local same, key = sameRecord(rec, back)
    ok(same, "round-trip mismatch at key " .. tostring(key))
end)

test("serializer is deterministic regardless of insertion order", function()
    local I = newClient(newWorld(), "Alice").I
    local a, b = {}, {}
    local keys = { "zeta", "alpha", "mu", "beta", "omega", "kappa" }
    for i, k in ipairs(keys) do a[k] = i end
    for i = #keys, 1, -1 do b[keys[i]] = i end
    eq(I.Serialize(a), I.Serialize(b))
end)

test("serializer rejects nested tables; deserializer rejects malformed input", function()
    local I = newClient(newWorld(), "Alice").I
    ok(not I.Serialize({ nested = {} }), "nested table accepted")
    ok(not I.Serialize({ [1] = "x" }), "non-string key accepted")
    ok(not I.Serialize({ n = 0 / 0 }), "NaN accepted")
    for _, bad in ipairs({ "", "XX1^a=s1", "CR1^noequals", "CR1^a=x1", "CR1^a=nabc",
                           "CR1^a=s~", "CR1^a=s~zz", "CR1^a=s1^a=s2", "CR1^a=Tx", "CR1^" }) do
        ok(I.Deserialize(bad) == nil, "accepted malformed payload: " .. bad)
    end
end)

test("3+ chunk record survives send -> reassembly -> handler", function()
    local w = newWorld()
    local alice = newClient(w, "Alice", { guild = "G" })
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")

    local rec = raidEvent("Alice", { description = string.rep("Bring fire resist gear ^=~| ", 30) })
    local sentOk, hash = alice.Comm.Broadcast(rec)
    ok(sentOk, tostring(hash))
    ok(#alice.sent >= 3, "expected 3+ chunks, got " .. #alice.sent)
    for _, m in ipairs(alice.sent) do
        eq(m.channel, "GUILD"); eq(m.prefix, "CRAID")
    end
    w:flush()

    eq(#bob.received, 1, "Bob handler calls")
    local got = bob.received[1].record
    eq(got.description, rec.description)
    eq(got.authorName, "Alice")
    eq(got.contentHash, hash)
    eq(got.hopCount, 0)
    eq(bob.received[1].sender, "Alice-Forever")
end)

test("chunks arriving out of order are reassembled", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")
    local rec = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol", description = string.rep("x", 600) }))
    local msgs = wireMessages(bob.I.Serialize(rec), "beef")
    ok(#msgs >= 3)
    for i = #msgs, 1, -1 do bob:receive("CRAID", msgs[i], "GUILD", "Carol-Forever") end
    eq(#bob.received, 1)
    eq(bob.received[1].record.description, rec.description)
end)

test("incomplete chunk sets are dropped after the TTL", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")
    local rec = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol", description = string.rep("y", 600) }))
    local msgs = wireMessages(bob.I.Serialize(rec), "cafe")
    for i = 1, #msgs - 1 do bob:receive("CRAID", msgs[i], "GUILD", "Carol-Forever") end
    ok(next(bob.I.pending) ~= nil, "partial set should be pending")

    w:advance(bob.I.REASSEMBLY_TTL - 1)
    ok(next(bob.I.pending) ~= nil, "dropped before TTL")
    w:advance(2)
    ok(next(bob.I.pending) == nil, "partial set not dropped after TTL")

    bob:receive("CRAID", msgs[#msgs], "GUILD", "Carol-Forever")
    eq(#bob.received, 0, "late final chunk must not complete an expired set")
end)

test("chunks from different senders with the same msgId do not mix", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")
    local r1 = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol", description = string.rep("c", 500) }))
    local r2 = forgeRecord(bob, raidEvent("Dave", { authorName = "Dave", description = string.rep("d", 500) }))
    local m1 = wireMessages(bob.I.Serialize(r1), "1")
    local m2 = wireMessages(bob.I.Serialize(r2), "1")
    for i = 1, #m1 do
        bob:receive("CRAID", m1[i], "GUILD", "Carol-Forever")
        bob:receive("CRAID", m2[i], "GUILD", "Dave-Forever")
    end
    eq(#bob.received, 2)
end)

test("messages with a foreign prefix are ignored", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")
    local rec = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol" }))
    for _, m in ipairs(wireMessages(bob.I.Serialize(rec), "1")) do
        bob:receive("OTHER", m, "GUILD", "Carol-Forever")
    end
    eq(#bob.received, 0)
end)

test("dedup by contentHash: same record twice -> one delivery, one relay", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")
    local rec = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol" }))
    deliver(bob, rec, "Carol-Forever")
    deliver(bob, rec, "Erin-Forever") -- arrives again via another relayer
    eq(#bob.received, 1, "handler calls")
    eq(#sentRecords(bob), 1, "relay sends")
end)

test("relay is verbatim apart from hopCount+1 (hash unchanged)", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    local rec = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol" }))
    deliver(bob, rec)
    local out = sentRecords(bob)
    eq(#out, 1)
    local relayed = out[1]
    eq(relayed.hopCount, 1)
    eq(relayed.contentHash, rec.contentHash)
    eq(relayed.authorName, "Carol")
    relayed.hopCount = 0
    ok(sameRecord(relayed, rec), "relayed record differs from original")
end)

test("seen-hash table is bounded: oldest entry evicted past the cap", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("Ping")
    local first
    for i = 1, bob.I.SEEN_CAP + 1 do
        local r = forgeRecord(bob, { recordType = "Ping", authorName = "Carol", n = i })
        if i == 1 then first = r end
        deliver(bob, r)
    end
    eq(#bob.received, bob.I.SEEN_CAP + 1)
    ok(not bob.I.HasSeen(first.contentHash), "oldest hash should have been evicted")
    deliver(bob, first)
    eq(#bob.received, bob.I.SEEN_CAP + 2, "evicted record should be accepted again")
end)

test("hop cap: below cap relays with hop+1, at cap delivers without relay, above cap drops", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")
    local MAX = bob.I.MAX_HOPS
    eq(MAX, 5)

    local below = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol", hopCount = MAX - 1, n = 1 }))
    deliver(bob, below, "X-Forever")
    eq(#bob.received, 1)
    local out = sentRecords(bob)
    eq(#out, 1)
    eq(out[1].hopCount, MAX)

    bob:clearSent()
    local at = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol", hopCount = MAX, n = 2 }))
    deliver(bob, at, "X-Forever")
    eq(#bob.received, 2, "record at cap should still be delivered locally")
    eq(#bob.sent, 0, "record at cap must not be relayed")

    local above = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol", hopCount = MAX + 1, n = 3 }))
    deliver(bob, above, "X-Forever")
    eq(#bob.received, 2, "record above cap must be dropped")
    eq(#bob.sent, 0)
end)

test("leader validation: RaidEvent whose author is not the leader is dropped, not relayed", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidEvent")
    local spoof = forgeRecord(bob, raidEvent("Carol", { authorName = "Mallory" }))
    deliver(bob, spoof, "Mallory-Forever")
    eq(#bob.received, 0, "spoofed RaidEvent delivered")
    eq(#bob.sent, 0, "spoofed RaidEvent relayed")
    ok(not bob.I.HasSeen(spoof.contentHash), "rejected record must not poison the seen set")
end)

test("leader validation also applies to local Broadcast", function()
    local w = newWorld()
    local mallory = newClient(w, "Mallory", { guild = "G" })
    local sentOk, reason = mallory.Comm.Broadcast(raidEvent("Carol"))
    ok(not sentOk); ok(reason:find("leader"), reason)
    eq(#mallory.sent, 0)
end)

test("self-published validation: PlayerProfile whose author is not the player is dropped", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("PlayerProfile")
    local spoof = forgeRecord(bob, { recordType = "PlayerProfile", playerName = "Carol-Forever",
        authorName = "Mallory-Forever", role = "TANK" })
    deliver(bob, spoof, "Mallory-Forever")
    eq(#bob.received, 0, "spoofed PlayerProfile delivered")
    eq(#bob.sent, 0, "spoofed PlayerProfile relayed")
    local genuine = forgeRecord(bob, { recordType = "PlayerProfile", playerName = "Carol-Forever",
        authorName = "Carol-Forever", role = "TANK" })
    deliver(bob, genuine)
    eq(#bob.received, 1, "genuine PlayerProfile dropped")
    local sentOk, reason = bob.Comm.Broadcast({ recordType = "PlayerProfile", playerName = "Carol-Forever" })
    ok(not sentOk, "local Broadcast of someone else's profile allowed"); ok(reason:find("player"), reason)
end)

test("self-reported validation: RaidProgress whose author is not the player is dropped", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("RaidProgress")
    local spoof = forgeRecord(bob, { recordType = "RaidProgress", player = "Carol-Forever",
        authorName = "Mallory-Forever", raidName = "Molten Core", difficulty = "Normal",
        bossesKilled = "Ragnaros@1000", lastUpdated = 1000 })
    deliver(bob, spoof, "Mallory-Forever")
    eq(#bob.received, 0, "spoofed RaidProgress delivered")
    eq(#bob.sent, 0, "spoofed RaidProgress relayed")
    local genuine = forgeRecord(bob, { recordType = "RaidProgress", player = "Carol-Forever",
        authorName = "Carol-Forever", raidName = "Molten Core", difficulty = "Normal",
        bossesKilled = "Ragnaros@1000", lastUpdated = 1000 })
    deliver(bob, genuine)
    eq(#bob.received, 1, "genuine RaidProgress dropped")
    eq(bob.received[1].record.bossesKilled, "Ragnaros@1000", "delimited string field must round-trip")
    local sentOk, reason = bob.Comm.Broadcast({ recordType = "RaidProgress", player = "Carol-Forever" })
    ok(not sentOk, "local Broadcast of someone else's progress allowed"); ok(reason:find("player"), reason)
end)

test("review validation: author != signer and self-reviews are dropped; roster checks are left to Core", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("Review")
    local function review(fields)
        local r = { recordType = "Review", subject = "Dan-Forever", author = "Carol-Forever",
            authorName = "Carol-Forever", raidEventId = "Eve-1-1", rating = 4, tag = "" }
        for k, v in pairs(fields) do r[k] = v end
        return forgeRecord(bob, r)
    end
    deliver(bob, review({ authorName = "Mallory-Forever" }), "Mallory-Forever")
    deliver(bob, review({ subject = "Carol-Forever" }))
    eq(#bob.received, 0, "spoofed/self Review delivered")
    eq(#bob.sent, 0, "spoofed/self Review relayed")
    -- Comm has no roster data, so a well-formed review is delivered and relayed
    -- for Core (and peers) to check.
    deliver(bob, review({}))
    eq(#bob.received, 1, "genuine Review dropped")
    eq(#bob.sent, 1, "genuine Review not relayed")
    local sentOk, reason = bob.Comm.Broadcast({ recordType = "Review", subject = "Dan-Forever",
        author = "Carol-Forever", raidEventId = "Eve-1-1", rating = 4, tag = "" })
    ok(not sentOk, "local Broadcast of someone else's review allowed"); ok(reason:find("signer"), reason)
end)

test("records missing required fields or with a forged contentHash are dropped", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob:listen("Ping")
    local base = { recordType = "Ping", authorName = "Carol" }

    local noAuthor = forgeRecord(bob, { recordType = "Ping" })
    local emptyAuthor = forgeRecord(bob, { recordType = "Ping", authorName = "" })
    local noType = forgeRecord(bob, { authorName = "Carol" })
    local tampered = forgeRecord(bob, base); tampered.extra = "injected"
    local badHash = forgeRecord(bob, base); badHash.contentHash = "0000000000000000"
    for _, r in ipairs({ noAuthor, emptyAuthor, noType, tampered, badHash }) do
        deliver(bob, r)
    end
    eq(#bob.received, 0)
    eq(#bob.sent, 0)
end)

test("channel selection: GUILD > RAID > PARTY > none", function()
    local w = newWorld()
    eq(newClient(w, "A", { guild = "G", raid = "R" }).Comm.SelectChannel(), "GUILD")
    eq(newClient(w, "B", { raid = "R" }).Comm.SelectChannel(), "RAID")
    eq(newClient(w, "C", { party = "P" }).Comm.SelectChannel(), "PARTY")
    eq(newClient(w, "D", {}).Comm.SelectChannel(), nil)
end)

test("with no channel, Broadcast skips sending but the client still receives", function()
    local w = newWorld()
    local loner = newClient(w, "Loner", {})
    loner:listen("RaidEvent")
    local sentOk, reason = loner.Comm.Broadcast(raidEvent("Loner"))
    ok(not sentOk); eq(reason, "no channel")
    eq(#loner.sent, 0)

    local rec = forgeRecord(loner, raidEvent("Carol", { authorName = "Carol" }))
    deliver(loner, rec, "Carol-Forever", "WHISPER")
    eq(#loner.received, 1)
end)

test("gossip across a guild terminates: each client relays a record at most once", function()
    local w = newWorld()
    local clients = {}
    for i = 1, 6 do
        clients[i] = newClient(w, "P" .. i, { guild = "G" })
        clients[i]:listen("RaidEvent")
    end
    assert(clients[1].Comm.Broadcast(raidEvent("P1", { description = string.rep("z", 500) })))
    local originChunks = #clients[1].sent
    w:flush()
    eq(#clients[1].received, 0, "author must drop its own echo")
    eq(#clients[1].sent, originChunks, "author must not relay its own record")
    for i = 2, 6 do
        eq(#clients[i].received, 1, "P" .. i .. " deliveries")
        eq(#clients[i].sent, originChunks, "P" .. i .. " should relay exactly once")
    end
end)

test("a throwing handler does not block other handlers or the relay", function()
    local w = newWorld()
    local bob = newClient(w, "Bob", { guild = "G" })
    bob.env.geterrorhandler = function() return function() end end
    local calls = 0
    bob.Comm.RegisterHandler("RaidEvent", function() error("boom") end)
    bob.Comm.RegisterHandler("RaidEvent", function() calls = calls + 1 end)
    local rec = forgeRecord(bob, raidEvent("Carol", { authorName = "Carol" }))
    deliver(bob, rec)
    eq(calls, 1)
    eq(#sentRecords(bob), 1)
end)

---------------------------------------------------------------------------

for _, t in ipairs(tests) do
    local success, err = pcall(t.fn)
    if success then
        passed = passed + 1
        print("PASS  " .. t.name)
    else
        failed = failed + 1
        print("FAIL  " .. t.name .. "\n      " .. tostring(err))
    end
end
print(string.format("\n%d passed, %d failed, %d total", passed, failed, #tests))
os.exit(failed == 0 and 0 or 1)
