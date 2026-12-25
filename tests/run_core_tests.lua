-- Standalone logic tests for CommuniRaid/Core/Core.lua and CommuniRaid/UI/UILogic.lua.
-- Run from the repo root:  lua5.1 tests/run_core_tests.lua
--
-- Most tests load Core.lua + UILogic.lua into a private globals environment
-- (setfenv) with a mock Comm that records Broadcast calls and lets a test push
-- fake incoming records straight into the registered handlers. The last tests
-- load the real Comm.lua on two clients joined by a fake GUILD network to check
-- Core and Comm together.
-- UI.lua itself (CreateFrame widgets) is not loaded: it needs a WoW client.

local scriptDir = (arg and arg[0] or ""):match("^(.*)[/\\]") or "."
local ROOT = scriptDir .. "/../CommuniRaid"
local CORE_PATH = ROOT .. "/Core/Core.lua"
local COMM_PATH = ROOT .. "/Comm/Comm.lua"
local LOGIC_PATH = ROOT .. "/UI/UILogic.lua"

-- Fixed "now": noon local time, 2026-12-24. Expectations are built with
-- os.time tables too, so results do not depend on the machine's timezone.
local NOW = os.time({ year = 2026, month = 12, day = 24, hour = 12, min = 0, sec = 0 })
local function at(day, hour, min)
    return os.time({ year = 2026, month = 12, day = day, hour = hour, min = min or 0, sec = 0 })
end

---------------------------------------------------------------------------
-- Client environment
---------------------------------------------------------------------------

local function newEnv(name, clock)
    local c = { name = name, frames = {}, log = {}, clock = clock or { now = NOW } }
    local env = setmetatable({}, { __index = _G })
    env._G = env
    env.CreateFrame = function()
        local f = { events = {} }
        function f:RegisterEvent(e) self.events[e] = true end
        function f:SetScript(_, fn) self.onEvent = fn end
        c.frames[#c.frames + 1] = f
        return f
    end
    env.UnitName = function(unit) if unit == "player" then return name end end
    env.GetRealmName = function() return c.realm end
    c.realm = "Forever"
    env.time = function(t)
        if t then return os.time(t) end
        return c.clock.now
    end
    env.date = os.date
    env.DEFAULT_CHAT_FRAME = { AddMessage = function(_, msg) c.log[#c.log + 1] = msg end }
    env.geterrorhandler = function() return function(err) error(err, 0) end end
    c.env = env

    function c:fire(event, ...)
        for _, f in ipairs(self.frames) do
            if f.events[event] and f.onEvent then f.onEvent(f, event, ...) end
        end
    end
    function c:load(path)
        local chunk = assert(loadfile(path))
        setfenv(chunk, env)
        chunk()
    end
    return c
end

-- Mock Comm: Broadcast records a copy and returns a fake hash (or fails with
-- c.commFail); push() delivers a record to the registered handlers.
local function newMockClient(name)
    local c = newEnv(name)
    c.broadcasts = {}
    c.handlers = {}
    local hashCounter = 0
    c.env.CommuniRaid = {
        Comm = {
            Broadcast = function(record)
                local copy = {}
                for k, v in pairs(record) do copy[k] = v end
                c.broadcasts[#c.broadcasts + 1] = copy
                if c.commFail then return false, c.commFail end
                hashCounter = hashCounter + 1
                return true, string.format("hash%04d", hashCounter)
            end,
            RegisterHandler = function(recordType, fn)
                c.handlers[recordType] = c.handlers[recordType] or {}
                table.insert(c.handlers[recordType], fn)
            end,
        },
    }
    c:load(CORE_PATH)
    c:load(LOGIC_PATH)
    c:fire("ADDON_LOADED", "CommuniRaid")
    c.Core = c.env.CommuniRaid.Core
    c.Logic = c.env.CommuniRaid.UILogic

    function c:push(recordType, fields)
        local r = { recordType = recordType, schemaVersion = 1, hopCount = 1 }
        for k, v in pairs(fields) do r[k] = v end
        for _, fn in ipairs(self.handlers[recordType] or {}) do
            local copy = {}
            for k, v in pairs(r) do copy[k] = v end
            fn(copy, (r.authorName or "?") .. "-Forever")
        end
    end
    function c:db() return self.env.CommuniRaidDB end
    function c:watch()
        local calls = {}
        self.Core:OnChange(function(kind, record) calls[#calls + 1] = { kind = kind, record = record } end)
        return calls
    end
    return c
end

local function remoteEvent(leader, extra)
    local r = {
        authorName = leader,
        eventId = leader .. "-1767000000-1234",
        raidName = "Molten Core",
        difficulty = "Normal",
        startTime = at(26, 20),
        leader = leader,
        tankSlots = 2, healSlots = 8, dpsSlots = 30,
        description = "",
        recurring = false,
        timestamp = NOW - 100,
        contentHash = "remote" .. leader,
    }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

local function remoteSignup(player, eventId, extra)
    local r = {
        authorName = player,
        eventId = eventId,
        player = player,
        role = "DPS",
        status = "SIGNED_UP",
        timestamp = NOW - 50,
        contentHash = "sig" .. player,
    }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

local function remoteProfile(name, extra)
    local r = {
        authorName = name,
        playerName = name,
        class = "Warrior",
        spec = "Protection",
        itemLevel = 60,
        role = "TANK",
        isMain = true,
        availabilityNote = "Tue/Thu evenings",
        lastSeen = NOW - 100,
        timestamp = NOW - 100,
        contentHash = "prof" .. name,
    }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

-- kills = { [boss] = killedAt } -> wire bossesKilled string, built by hand so
-- the tests pin the encoding rather than reuse Core's encoder.
local function remoteProgress(name, kills, extra)
    local names = {}
    for boss in pairs(kills) do names[#names + 1] = boss end
    table.sort(names)
    local parts, last = {}, 0
    for i, boss in ipairs(names) do
        parts[i] = boss .. "@" .. kills[boss]
        last = math.max(last, kills[boss])
    end
    local r = {
        authorName = name,
        player = name,
        raidName = "Molten Core",
        difficulty = "Normal",
        bossesKilled = table.concat(parts, ";"),
        lastUpdated = last,
        timestamp = last,
        contentHash = "prog" .. name,
    }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

local function eventFields(extra)
    local f = {
        raidName = "Onyxia's Lair", difficulty = "Normal", startTime = at(25, 20),
        tankSlots = 2, healSlots = 8, dpsSlots = 30, description = "bring fire resist",
    }
    for k, v in pairs(extra or {}) do f[k] = v end
    return f
end

---------------------------------------------------------------------------
-- Tiny test runner (same style as run_comm_tests.lua)
---------------------------------------------------------------------------

local tests, passed, failed = {}, 0, 0
local function test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end

local function eq(a, b, msg)
    if a ~= b then
        error((msg or "values differ") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2)
    end
end
local function ok(v, msg) if not v then error(msg or "expected truthy", 2) end end

---------------------------------------------------------------------------
-- Core: local authoring
---------------------------------------------------------------------------

test("handlers are registered on our ADDON_LOADED only, exactly once", function()
    local c = newEnv("Alice")
    local registered = {}
    c.env.CommuniRaid = { Comm = { RegisterHandler = function(t) registered[#registered + 1] = t end } }
    c:load(CORE_PATH)
    eq(#registered, 0, "registered before ADDON_LOADED")
    c:fire("ADDON_LOADED", "SomeOtherAddon")
    eq(#registered, 0, "registered on another addon's ADDON_LOADED")
    c:fire("ADDON_LOADED", "CommuniRaid")
    c:fire("ADDON_LOADED", "CommuniRaid")
    eq(#registered, 5)
    eq(registered[3], "PlayerProfile")
    eq(registered[4], "RaidProgress")
    eq(registered[5], "Review")
    ok(c.env.CommuniRaidDB and c.env.CommuniRaidDB.events and c.env.CommuniRaidDB.signups, "DB not initialised")
end)

test("CreateEvent stores locally, forces leader = player, and broadcasts", function()
    local a = newMockClient("Alice")
    local id, sent = a.Core:CreateEvent(eventFields({ leader = "Mallory", eventId = "Mallory-1" }))
    ok(id, "CreateEvent failed")
    eq(sent, true)
    ok(id:match("^Alice%-" .. NOW .. "%-%d+$"), "eventId format: " .. id)
    local ev = a:db().events[id]
    ok(ev, "event not stored")
    eq(ev.leader, "Alice"); eq(ev.authorName, "Alice"); eq(ev.raidName, "Onyxia's Lair")
    eq(ev.timestamp, NOW); eq(ev.recurring, false); eq(ev.contentHash, "hash0001")
    eq(#a.broadcasts, 1)
    local b = a.broadcasts[1]
    eq(b.recordType, "RaidEvent"); eq(b.eventId, id); eq(b.leader, "Alice"); eq(b.tankSlots, 2)
    eq(b.contentHash, nil, "Core must let Comm compute the hash")
end)

test("CreateEvent rejects invalid fields without storing or broadcasting", function()
    local a = newMockClient("Alice")
    for _, bad in ipairs({
        eventFields({ raidName = "" }),
        eventFields({ startTime = "tomorrow" }),
        eventFields({ tankSlots = -1 }),
        eventFields({ healSlots = 2.5 }),
        eventFields({ dpsSlots = 41 }),
        eventFields({ dpsSlots = false }),
    }) do
        local id, reason = a.Core:CreateEvent(bad)
        eq(id, nil, "accepted invalid event")
        ok(type(reason) == "string")
    end
    eq(next(a:db().events), nil)
    eq(#a.broadcasts, 0)
end)

test("CreateEvent with no channel still stores the event locally", function()
    local a = newMockClient("Alice")
    a.commFail = "no channel"
    local id, sent, err = a.Core:CreateEvent(eventFields())
    ok(id); eq(sent, false); eq(err, "no channel")
    ok(a:db().events[id])
end)

test("Signup stores + broadcasts; rejects unknown event and invalid role/status locally", function()
    local a = newMockClient("Alice")
    a:push("RaidEvent", remoteEvent("Carol"))
    local id = remoteEvent("Carol").eventId

    local okSign, sent = a.Core:Signup(id, "HEAL", "SIGNED_UP")
    ok(okSign); eq(sent, true)
    local s = a:db().signups[id].Alice
    eq(s.role, "HEAL"); eq(s.status, "SIGNED_UP"); eq(s.player, "Alice"); eq(s.timestamp, NOW)
    eq(#a.broadcasts, 1)
    eq(a.broadcasts[1].recordType, "Signup"); eq(a.broadcasts[1].eventId, id)

    local r1, e1 = a.Core:Signup("nope", "HEAL", "SIGNED_UP")
    eq(r1, nil); eq(e1, "unknown event")
    local r2 = a.Core:Signup(id, "HEALER", "SIGNED_UP")
    eq(r2, nil, "invalid role accepted")
    local r3 = a.Core:Signup(id, "HEAL", "MAYBE")
    eq(r3, nil, "invalid status accepted")
    eq(#a.broadcasts, 1)
end)

test("a quick second local Signup gets a newer timestamp and replaces the first", function()
    local a = newMockClient("Alice")
    a:push("RaidEvent", remoteEvent("Carol"))
    local id = remoteEvent("Carol").eventId
    assert(a.Core:Signup(id, "DPS", "SIGNED_UP"))
    assert(a.Core:Signup(id, "DPS", "DECLINED")) -- same clock second
    local s = a:db().signups[id].Alice
    eq(s.status, "DECLINED"); eq(s.timestamp, NOW + 1)
    eq(a.broadcasts[2].timestamp, NOW + 1)
end)

---------------------------------------------------------------------------
-- Core: roster / slot counts
---------------------------------------------------------------------------

test("roster counts only SIGNED_UP as filled; tentative/declined listed separately", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol", { tankSlots = 1, healSlots = 2, dpsSlots = 3 }))
    a:push("Signup", remoteSignup("Tom", id, { role = "TANK", timestamp = NOW - 40 }))
    a:push("Signup", remoteSignup("Hal", id, { role = "HEAL", timestamp = NOW - 30 }))
    a:push("Signup", remoteSignup("Dee", id, { role = "DPS", timestamp = NOW - 20 }))
    a:push("Signup", remoteSignup("Dan", id, { role = "DPS", timestamp = NOW - 25 }))
    a:push("Signup", remoteSignup("Tess", id, { role = "TANK", status = "TENTATIVE" }))
    a:push("Signup", remoteSignup("Nope", id, { role = "HEAL", status = "DECLINED" }))

    local r = a.Core:GetSignupsForEvent(id)
    eq(r.event.eventId, id)
    eq(r.roles.TANK.filled, 1); eq(r.roles.TANK.total, 1); eq(r.roles.TANK.full, true)
    eq(r.roles.HEAL.filled, 1); eq(r.roles.HEAL.total, 2); eq(r.roles.HEAL.full, false)
    eq(r.roles.DPS.filled, 2); eq(r.roles.DPS.total, 3); eq(r.roles.DPS.full, false)
    eq(r.roles.DPS.players[1].player, "Dan", "players sorted by signup time")
    eq(r.roles.DPS.players[2].player, "Dee")
    eq(#r.tentative, 1); eq(r.tentative[1].player, "Tess")
    eq(#r.declined, 1); eq(r.declined[1].player, "Nope")
end)

test("slot-full detection: full role refuses SIGNED_UP, allows tentative/other roles", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol", { tankSlots = 1, healSlots = 1, dpsSlots = 0 }))
    a:push("Signup", remoteSignup("Tom", id, { role = "TANK" }))

    ok(a.Core:IsRoleFull(id, "TANK", "Alice"))
    ok(a.Core:IsRoleFull(id, "DPS", "Alice"), "0-slot role must be full")
    ok(not a.Core:IsRoleFull(id, "HEAL", "Alice"))
    ok(not a.Core:IsRoleFull(id, "TANK", "Tom"), "own slot must not block re-signup")

    local r1, e1 = a.Core:Signup(id, "TANK", "SIGNED_UP")
    eq(r1, nil); eq(e1, "role full")
    ok(a.Core:Signup(id, "TANK", "TENTATIVE"), "tentative on a full role should be allowed")
    ok(a.Core:Signup(id, "HEAL", "SIGNED_UP"))
    eq(a.Core:GetSignupsForEvent(id).roles.HEAL.full, true)
    ok(a.Core:Signup(id, "HEAL", "SIGNED_UP"), "re-sending own signup into own slot")
end)

test("signups that arrive before their event are kept and appear once it arrives", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("Signup", remoteSignup("Tom", id, { role = "TANK" }))
    local before = a.Core:GetSignupsForEvent(id)
    eq(before.event, nil); eq(before.roles.TANK.filled, 1); eq(before.roles.TANK.total, 0)
    a:push("RaidEvent", remoteEvent("Carol"))
    local after = a.Core:GetSignupsForEvent(id)
    eq(after.roles.TANK.filled, 1); eq(after.roles.TANK.total, 2); eq(after.roles.TANK.full, false)
end)

---------------------------------------------------------------------------
-- Core: network merge
---------------------------------------------------------------------------

test("last-write-wins: newer signup replaces, older is ignored", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("Signup", remoteSignup("Bob", id, { status = "SIGNED_UP", timestamp = 100 }))
    a:push("Signup", remoteSignup("Bob", id, { status = "DECLINED", timestamp = 200 }))
    eq(a:db().signups[id].Bob.status, "DECLINED")
    a:push("Signup", remoteSignup("Bob", id, { status = "TENTATIVE", timestamp = 150 }))
    eq(a:db().signups[id].Bob.status, "DECLINED", "stale update overwrote newer")
    eq(a:db().signups[id].Bob.hopCount, nil, "hopCount must not be persisted")
end)

test("last-write-wins: equal timestamps converge on the same record in any order", function()
    local x = remoteSignup("Bob", "Carol-1-1", { status = "SIGNED_UP", timestamp = 100, contentHash = "aaaa" })
    local y = remoteSignup("Bob", "Carol-1-1", { status = "DECLINED", timestamp = 100, contentHash = "bbbb" })
    local c1, c2 = newMockClient("C1"), newMockClient("C2")
    c1:push("Signup", x); c1:push("Signup", y)
    c2:push("Signup", y); c2:push("Signup", x)
    eq(c1:db().signups["Carol-1-1"].Bob.status, "DECLINED")
    eq(c2:db().signups["Carol-1-1"].Bob.status, "DECLINED")
end)

test("last-write-wins on RaidEvent updates from the leader", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol", { raidName = "MC", timestamp = 100 }))
    a:push("RaidEvent", remoteEvent("Carol", { raidName = "BWL", timestamp = 300 }))
    a:push("RaidEvent", remoteEvent("Carol", { raidName = "ZG", timestamp = 200 }))
    eq(a:db().events[id].raidName, "BWL")
end)

test("RaidEvent hijack: another leader reusing an eventId is rejected", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol", { timestamp = 100 }))
    -- Mallory signs as leader of a record carrying Carol's eventId.
    a:push("RaidEvent", remoteEvent("Mallory", { eventId = id, raidName = "Pwned", timestamp = 999 }))
    eq(a:db().events[id].leader, "Carol")
    eq(a:db().events[id].raidName, "Molten Core")
    -- And an eventId minted for someone else is refused even when it is new.
    a:push("RaidEvent", remoteEvent("Mallory", { eventId = "Zed-1-1" }))
    eq(a:db().events["Zed-1-1"], nil)
    -- Author != leader (normally caught by Comm) is also refused by Core.
    a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-2-2", authorName = "Mallory" }))
    eq(a:db().events["Carol-2-2"], nil)
end)

test("invalid incoming role/status/author is dropped and logged", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol"))
    local calls = a:watch()
    a:push("Signup", remoteSignup("Bob", id, { role = "HEALER" }))
    a:push("Signup", remoteSignup("Bob", id, { role = 1 }))
    a:push("Signup", remoteSignup("Bob", id, { status = "MAYBE" }))
    a:push("Signup", remoteSignup("Bob", id, { status = "signed_up" }))
    a:push("Signup", remoteSignup("Bob", id, { authorName = "Mallory" }))
    a:push("Signup", remoteSignup("Bob", id, { player = "" , authorName = "" }))
    eq(a:db().signups[id], nil, "invalid signup stored")
    eq(#calls, 0, "OnChange fired for a rejected record")
    eq(#a.log, 6, "each rejection should be logged")
    ok(a.log[1]:find("invalid role"), a.log[1])
    ok(a.log[3]:find("invalid status"), a.log[3])
end)

test("invalid incoming RaidEvent fields are dropped", function()
    local a = newMockClient("Alice")
    a:push("RaidEvent", remoteEvent("Carol", { tankSlots = -3 }))
    a:push("RaidEvent", remoteEvent("Carol", { startTime = "soon" }))
    a:push("RaidEvent", remoteEvent("Carol", { raidName = "" }))
    a:push("RaidEvent", remoteEvent("Carol", { recurring = "yes" }))
    eq(next(a:db().events), nil)
end)

---------------------------------------------------------------------------
-- Core: queries
---------------------------------------------------------------------------

test("GetEventsForDay: [local midnight, next midnight), sorted by start", function()
    local a = newMockClient("Alice")
    local function ev(n, start)
        a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-" .. n .. "-1", startTime = start, raidName = "E" .. n }))
    end
    ev(1, at(25, 21))
    ev(2, at(25, 0))      -- exactly midnight: included
    ev(3, at(26, 0))      -- next midnight: excluded
    ev(4, at(24, 23, 59)) -- previous day
    ev(5, at(25, 19, 30))
    local day = a.Core:DayStart(at(25, 15))
    eq(day, at(25, 0))
    local list = a.Core:GetEventsForDay(day)
    eq(#list, 3)
    eq(list[1].raidName, "E2"); eq(list[2].raidName, "E5"); eq(list[3].raidName, "E1")
    eq(#a.Core:GetEventsForDay(at(27, 0)), 0)
end)

test("GetUpcomingEvents: excludes started events, sorted, honours limit", function()
    local a = newMockClient("Alice")
    local starts = { at(24, 11), at(30, 20), at(24, 12), at(25, 20), at(27, 20) }
    for i, s in ipairs(starts) do
        a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-" .. i .. "-1", startTime = s }))
    end
    local all = a.Core:GetUpcomingEvents()
    eq(#all, 4, "event that started an hour ago should be excluded")
    eq(all[1].startTime, at(24, 12)); eq(all[2].startTime, at(25, 20))
    eq(all[3].startTime, at(27, 20)); eq(all[4].startTime, at(30, 20))
    local two = a.Core:GetUpcomingEvents(2)
    eq(#two, 2); eq(two[2].startTime, at(25, 20))
end)

---------------------------------------------------------------------------
-- Core: OnChange
---------------------------------------------------------------------------

test("OnChange fires for local and network mutations, not for stale/duplicate ones", function()
    local a = newMockClient("Alice")
    local calls = a:watch()
    local id = a.Core:CreateEvent(eventFields())
    eq(#calls, 1); eq(calls[1].kind, "RaidEvent"); eq(calls[1].record.eventId, id)

    a.Core:Signup(id, "TANK", "TENTATIVE")
    eq(#calls, 2); eq(calls[2].kind, "Signup"); eq(calls[2].record.player, "Alice")

    a:push("RaidEvent", remoteEvent("Carol"))
    eq(#calls, 3); eq(calls[3].kind, "RaidEvent"); eq(calls[3].record.leader, "Carol")

    a:push("Signup", remoteSignup("Bob", id, { timestamp = 500 }))
    eq(#calls, 4); eq(calls[4].kind, "Signup"); eq(calls[4].record.player, "Bob")

    a:push("Signup", remoteSignup("Bob", id, { timestamp = 500 })) -- identical
    a:push("Signup", remoteSignup("Bob", id, { timestamp = 400 })) -- stale
    eq(#calls, 4, "no-op merges must not notify")
end)

test("a throwing OnChange subscriber does not block the others", function()
    local a = newMockClient("Alice")
    a.env.geterrorhandler = function() return function() end end
    local n = 0
    a.Core:OnChange(function() error("boom") end)
    a.Core:OnChange(function() n = n + 1 end)
    a:push("RaidEvent", remoteEvent("Carol"))
    eq(n, 1)
end)

---------------------------------------------------------------------------
-- UILogic
---------------------------------------------------------------------------

test("SignupButtonState: leader / none / choose / signedUp / tentative", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    eq(L.SignupButtonState(nil, "Alice").mode, "none")

    local mine = a.Core:CreateEvent(eventFields())
    eq(L.SignupButtonState(a.Core:GetSignupsForEvent(mine), "Alice").mode, "leader")

    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol", { tankSlots = 1, healSlots = 2, dpsSlots = 0 }))
    a:push("Signup", remoteSignup("Tom", id, { role = "TANK" }))
    local s = L.SignupButtonState(a.Core:GetSignupsForEvent(id), "Alice")
    eq(s.mode, "choose")
    eq(s.roles.TANK.enabled, false, "full tank role enabled")
    eq(s.roles.HEAL.enabled, true)
    eq(s.roles.DPS.enabled, false, "0-slot role enabled")
    eq(s.tentative, true); eq(s.decline, true); eq(s.myStatus, nil)
    eq(L.RoleForStatusChange(s), "DPS")

    assert(a.Core:Signup(id, "HEAL", "TENTATIVE"))
    s = L.SignupButtonState(a.Core:GetSignupsForEvent(id), "Alice")
    eq(s.mode, "choose"); eq(s.myStatus, "TENTATIVE"); eq(s.tentative, false); eq(s.decline, true)
    eq(L.RoleForStatusChange(s), "HEAL")

    assert(a.Core:Signup(id, "HEAL", "SIGNED_UP"))
    s = L.SignupButtonState(a.Core:GetSignupsForEvent(id), "Alice")
    eq(s.mode, "signedUp"); eq(s.myRole, "HEAL")
    eq(s.roles.HEAL.enabled, false); eq(s.tentative, true); eq(s.decline, true)
end)

test("ParseDateTime accepts valid local dates and rejects bad ones", function()
    local L = newMockClient("Alice").Logic
    eq(L.ParseDateTime("2026-12-25", "20:30"), at(25, 20, 30))
    eq(L.ParseDateTime(" 2026-12-5 ", "9:05"), at(5, 9, 5))
    for _, bad in ipairs({
        { "2026-02-31", "20:00" }, { "2026-13-01", "20:00" }, { "26-12-25", "20:00" },
        { "2026/12/25", "20:00" }, { "2026-12-25", "24:00" }, { "2026-12-25", "20:60" },
        { "2026-12-25", "8pm" }, { "", "" },
    }) do
        eq(L.ParseDateTime(bad[1], bad[2]), nil, "accepted " .. bad[1] .. " " .. bad[2])
    end
end)

test("BuildEventFields validates the form and produces CreateEvent fields", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    local form = {
        raidName = "  Naxxramas ", difficulty = "Normal", date = "2026-12-28", time = "19:00",
        tankSlots = "4", healSlots = "10", dpsSlots = "26", description = " gear check ", recurring = true,
    }
    local f = assert(L.BuildEventFields(form))
    eq(f.raidName, "Naxxramas"); eq(f.startTime, at(28, 19)); eq(f.tankSlots, 4)
    eq(f.healSlots, 10); eq(f.dpsSlots, 26); eq(f.description, "gear check"); eq(f.recurring, true)
    ok(a.Core:CreateEvent(f), "form output rejected by CreateEvent")

    for key, bad in pairs({ raidName = " ", date = "2026-02-30", tankSlots = "", healSlots = "41", dpsSlots = "x" }) do
        local copy = {}
        for k, v in pairs(form) do copy[k] = v end
        copy[key] = bad
        local res, err = L.BuildEventFields(copy)
        eq(res, nil, "accepted bad " .. key)
        ok(type(err) == "string")
    end
end)

test("WeekDayStarts returns 7 consecutive local midnights starting today", function()
    local L = newMockClient("Alice").Logic
    local days = L.WeekDayStarts(NOW, 7)
    eq(#days, 7)
    for i = 1, 7 do eq(days[i], at(23 + i, 0), "day " .. i) end
end)

test("DefaultFormValues copies a template a week later", function()
    local L = newMockClient("Alice").Logic
    local v = L.DefaultFormValues(NOW, remoteEvent("Alice", { startTime = at(24, 20, 15), tankSlots = 3 }))
    eq(v.date, "2026-12-31"); eq(v.time, "20:15"); eq(v.tankSlots, "3"); eq(v.raidName, "Molten Core")
    local blank = L.DefaultFormValues(NOW)
    eq(blank.date, "2026-12-25"); eq(blank.time, "20:00"); eq(blank.raidName, "")
end)

test("roster formatting helpers", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol"))
    a:push("Signup", remoteSignup("Tom", id, { role = "TANK" }))
    a:push("Signup", remoteSignup("Tess", id, { role = "HEAL", status = "TENTATIVE" }))
    local r = a.Core:GetSignupsForEvent(id)
    eq(a.Logic.FormatRoleCounts(r), "T 1/2  H 0/8  D 0/30")
    eq(a.Logic.FormatEventCell(r.event, r), "20:00 Molten Core\nCarol\nT 1/2  H 0/8  D 0/30")
    local text = table.concat(a.Logic.FormatRosterLines(r), "\n")
    ok(text:find("Tank 1/2: Tom", 1, true), text)
    ok(text:find("Tentative: Tess (H)", 1, true), text)
end)

---------------------------------------------------------------------------
-- Core: PlayerProfile
---------------------------------------------------------------------------

test("PublishProfile stores under name-realm, stamps lastSeen, and broadcasts", function()
    local a = newMockClient("Alice")
    local name, sent = a.Core:PublishProfile({
        class = "Priest", spec = "Holy", itemLevel = 62, role = "HEAL", isMain = false,
        availabilityNote = "weekends", playerName = "Mallory-Forever",
    })
    eq(name, "Alice-Forever"); eq(sent, true)
    eq(a.Core:GetPlayerFullName(), "Alice-Forever")
    eq(a:db().profiles["Mallory-Forever"], nil, "fields.playerName must be ignored")
    local p = a:db().profiles["Alice-Forever"]
    ok(p, "profile not stored")
    eq(p.playerName, "Alice-Forever"); eq(p.authorName, "Alice-Forever")
    eq(p.class, "Priest"); eq(p.spec, "Holy"); eq(p.itemLevel, 62); eq(p.role, "HEAL")
    eq(p.isMain, false); eq(p.availabilityNote, "weekends")
    eq(p.lastSeen, NOW); eq(p.timestamp, NOW); eq(p.contentHash, "hash0001")
    eq(#a.broadcasts, 1)
    local b = a.broadcasts[1]
    eq(b.recordType, "PlayerProfile"); eq(b.playerName, "Alice-Forever"); eq(b.authorName, "Alice-Forever")
    eq(b.role, "HEAL"); eq(b.contentHash, nil, "Core must let Comm compute the hash")
end)

test("PublishProfile with no channel still stores; defaults fill a first publish", function()
    local a = newMockClient("Alice")
    a.commFail = "no channel"
    local name, sent, err = a.Core:PublishProfile()
    eq(name, "Alice-Forever"); eq(sent, false); eq(err, "no channel")
    local p = a.Core:GetProfile("Alice-Forever")
    eq(p.class, ""); eq(p.spec, ""); eq(p.itemLevel, 0); eq(p.role, "FLEX")
    eq(p.isMain, true); eq(p.availabilityNote, "")
end)

test("repeated self-updates: last write wins, untouched fields are kept, lastSeen moves", function()
    local a = newMockClient("Alice")
    assert(a.Core:PublishProfile({ class = "Mage", spec = "Frost", itemLevel = 55, role = "DPS" }))
    assert(a.Core:PublishProfile({ itemLevel = 58 })) -- same clock second
    local p = a.Core:GetProfile("Alice-Forever")
    eq(p.itemLevel, 58); eq(p.spec, "Frost"); eq(p.role, "DPS")
    eq(p.timestamp, NOW + 1, "second publish must outrank the first")
    eq(a.broadcasts[2].timestamp, NOW + 1); eq(a.broadcasts[2].spec, "Frost")

    a.clock.now = NOW + 3600
    assert(a.Core:PublishProfile({ role = "FLEX" }))
    p = a.Core:GetProfile("Alice-Forever")
    eq(p.role, "FLEX"); eq(p.itemLevel, 58); eq(p.timestamp, NOW + 3600); eq(p.lastSeen, NOW + 3600)
    eq(#a.broadcasts, 3)
end)

test("PublishProfile clamps/ignores invalid input instead of erroring", function()
    local a = newMockClient("Alice")
    assert(a.Core:PublishProfile({ role = "TANK", itemLevel = 60, isMain = true }))
    local name = a.Core:PublishProfile({
        role = "HEALER",                         -- invalid: keep TANK
        availabilityNote = string.rep("x", 150), -- truncated
        spec = string.rep("s", 50),              -- truncated
        itemLevel = 99999,                       -- clamped
        isMain = "yes",                          -- not a boolean: keep true
        class = 42,                              -- not a string: keep previous
    })
    eq(name, "Alice-Forever")
    local p = a.Core:GetProfile(name)
    eq(p.role, "TANK"); eq(#p.availabilityNote, 100); eq(#p.spec, a.Core.MAX_PROFILE_TEXT_LEN)
    eq(p.itemLevel, a.Core.MAX_ITEM_LEVEL); eq(p.isMain, true); eq(p.class, "")
    assert(a.Core:PublishProfile({ itemLevel = -5.5, role = "tank" }))
    p = a.Core:GetProfile(name)
    eq(p.itemLevel, 0); eq(p.role, "TANK", "lowercase role is not a valid role")
    assert(a.Core:PublishProfile({ itemLevel = 61.7 }))
    eq(a.Core:GetProfile(name).itemLevel, 61)
end)

test("note truncation never splits a UTF-8 character", function()
    local a = newMockClient("Alice")
    -- 99 ASCII bytes then a 2-byte char: cutting at 100 would leave half of it.
    assert(a.Core:PublishProfile({ availabilityNote = string.rep("a", 99) .. "\195\169" .. "zz" }))
    local note = a.Core:GetProfile("Alice-Forever").availabilityNote
    eq(note, string.rep("a", 99))
    assert(a.Core:PublishProfile({ availabilityNote = string.rep("a", 98) .. "\195\169" .. "zz" }))
    eq(a.Core:GetProfile("Alice-Forever").availabilityNote, string.rep("a", 98) .. "\195\169")
end)

test("player name: realm spaces stripped, short name if realm unknown, existing realm kept", function()
    local a = newMockClient("Alice")
    a.realm = "Forever Classic"
    eq(a.Core:GetPlayerFullName(), "Alice-ForeverClassic")
    a.realm = nil
    eq(a.Core:GetPlayerFullName(), "Alice")
    a.env.UnitName = function() return "Alice", "Other Realm" end
    eq(a.Core:GetPlayerFullName(), "Alice-OtherRealm")
    a.env.UnitName = function() return "Alice-Somewhere" end
    eq(a.Core:GetPlayerFullName(), "Alice-Somewhere")
end)

test("GetProfile: nil on cache miss, short names resolve on our own realm", function()
    local a = newMockClient("Alice")
    eq(a.Core:GetProfile("Bob-Forever"), nil)
    eq(a.Core:GetProfile("Bob"), nil)
    eq(a.Core:GetProfile(""), nil)
    eq(a.Core:GetProfile(nil), nil)
    a:push("PlayerProfile", remoteProfile("Bob-Forever"))
    eq(a.Core:GetProfile("Bob-Forever").class, "Warrior")
    eq(a.Core:GetProfile("Bob").class, "Warrior", "short name should resolve on own realm")
    eq(a.Core:GetProfile("Bob-Elsewhere"), nil, "other realm must not match")
    a:push("PlayerProfile", remoteProfile("Zed-Elsewhere"))
    eq(a.Core:GetProfile("Zed"), nil, "short name must not match another realm")
    eq(a.Core:GetProfile("Zed-Elsewhere").role, "TANK")
end)

test("PlayerProfile author mismatch: someone publishing under your name is rejected", function()
    local a = newMockClient("Alice")
    assert(a.Core:PublishProfile({ role = "HEAL", itemLevel = 60 }))
    local calls = a:watch()
    a:push("PlayerProfile", remoteProfile("Alice-Forever", {
        authorName = "Mallory-Forever", role = "DPS", itemLevel = 1, timestamp = NOW + 999,
    }))
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { authorName = "Mallory-Forever" }))
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { authorName = "Bob" })) -- short != full
    local p = a.Core:GetProfile("Alice-Forever")
    eq(p.role, "HEAL"); eq(p.itemLevel, 60); eq(p.authorName, "Alice-Forever")
    eq(a.Core:GetProfile("Bob-Forever"), nil)
    eq(#calls, 0, "OnChange fired for a rejected profile")
    eq(#a.log, 3)
    ok(a.log[1]:find("Mallory%-Forever is not Alice%-Forever"), a.log[1])
end)

test("incoming PlayerProfile: last-write-wins, hopCount not persisted, invalid fields dropped", function()
    local a = newMockClient("Alice")
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { itemLevel = 50, timestamp = 100 }))
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { itemLevel = 60, timestamp = 300 }))
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { itemLevel = 55, timestamp = 200 }))
    local p = a.Core:GetProfile("Bob-Forever")
    eq(p.itemLevel, 60, "stale profile overwrote newer"); eq(p.hopCount, nil)

    for _, bad in ipairs({
        { role = "HEALER" }, { role = 1 }, { itemLevel = -1 }, { itemLevel = 60.5 }, { itemLevel = "60" },
        { isMain = "yes" }, { availabilityNote = string.rep("x", 101) }, { class = string.rep("c", 33) },
        { spec = false }, { lastSeen = "now" }, { playerName = "", authorName = "" },
    }) do
        bad.timestamp = 1000
        bad.authorName = bad.authorName or "Carl-Forever"
        bad.playerName = bad.playerName or "Carl-Forever"
        a:push("PlayerProfile", remoteProfile("Carl-Forever", bad))
    end
    eq(a.Core:GetProfile("Carl-Forever"), nil, "invalid profile stored")
    eq(#a.log, 11, "each rejection should be logged")
    ok(a.log[1]:find("invalid role"), a.log[1])
end)

test("equal-timestamp profiles converge on the same record in any order", function()
    local x = remoteProfile("Bob-Forever", { role = "TANK", timestamp = 100, contentHash = "aaaa" })
    local y = remoteProfile("Bob-Forever", { role = "DPS", timestamp = 100, contentHash = "bbbb" })
    local c1, c2 = newMockClient("C1"), newMockClient("C2")
    c1:push("PlayerProfile", x); c1:push("PlayerProfile", y)
    c2:push("PlayerProfile", y); c2:push("PlayerProfile", x)
    eq(c1.Core:GetProfile("Bob-Forever").role, "DPS")
    eq(c2.Core:GetProfile("Bob-Forever").role, "DPS")
end)

test("OnChange fires for local and network profile changes, not for stale ones", function()
    local a = newMockClient("Alice")
    local calls = a:watch()
    a.Core:PublishProfile({ role = "DPS" })
    eq(#calls, 1); eq(calls[1].kind, "PlayerProfile"); eq(calls[1].record.playerName, "Alice-Forever")
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { timestamp = 500 }))
    eq(#calls, 2); eq(calls[2].kind, "PlayerProfile"); eq(calls[2].record.playerName, "Bob-Forever")
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { timestamp = 500 })) -- identical
    a:push("PlayerProfile", remoteProfile("Bob-Forever", { timestamp = 400 })) -- stale
    eq(#calls, 2, "no-op merges must not notify")
end)

---------------------------------------------------------------------------
-- UILogic: profiles
---------------------------------------------------------------------------

test("BuildProfileFields validates the editor and its output is accepted by PublishProfile", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    local form = { class = " Druid ", spec = "Feral ", itemLevel = " 63 ", role = "FLEX",
                   isMain = nil, availabilityNote = "  most nights " }
    local f = assert(L.BuildProfileFields(form))
    eq(f.class, "Druid"); eq(f.spec, "Feral"); eq(f.itemLevel, 63); eq(f.role, "FLEX")
    eq(f.isMain, false); eq(f.availabilityNote, "most nights")
    assert(a.Core:PublishProfile(f))
    local p = a.Core:GetProfile("Alice-Forever")
    eq(p.class, "Druid"); eq(p.itemLevel, 63); eq(p.isMain, false); eq(p.availabilityNote, "most nights")

    for key, bad in pairs({
        itemLevel = "", role = "HEALER", class = string.rep("c", 33),
        availabilityNote = string.rep("n", 101),
    }) do
        local copy = {}
        for k, v in pairs(form) do copy[k] = v end
        copy[key] = bad
        local res, err = L.BuildProfileFields(copy)
        eq(res, nil, "accepted bad " .. key)
        ok(type(err) == "string")
    end
    for _, bad in ipairs({ "abc", "-1", "60.5", "1001" }) do
        eq(L.ParseItemLevel(bad), nil, "accepted item level " .. bad)
    end
    eq(L.ParseItemLevel("0"), 0); eq(L.ParseItemLevel("1000"), 1000)
end)

test("ProfileFormValues: blanks with the client's class, or the stored profile", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    local blank = L.ProfileFormValues(nil, "Rogue")
    eq(blank.class, "Rogue"); eq(blank.itemLevel, ""); eq(blank.role, "FLEX"); eq(blank.isMain, true)
    eq(L.ProfileFormValues(nil).class, "")
    a:push("PlayerProfile", remoteProfile("Bob-Forever"))
    local v = L.ProfileFormValues(a.Core:GetProfile("Bob"), "Rogue")
    eq(v.class, "Warrior"); eq(v.itemLevel, "60"); eq(v.role, "TANK"); eq(v.availabilityNote, "Tue/Thu evenings")
    ok(L.BuildProfileFields(v), "stored profile should round-trip through the editor")
end)

test("FormatProfileLines: no-data state and full profile", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    local none = L.FormatProfileLines(a.Core:GetProfile("Bob"), "Bob", NOW)
    eq(#none, 2); eq(none[1], "Bob"); eq(none[2], "No profile data yet.")

    a:push("PlayerProfile", remoteProfile("Bob-Forever", { lastSeen = NOW - 2 * 86400 }))
    local lines = L.FormatProfileLines(a.Core:GetProfile("Bob"), "Bob", NOW)
    eq(lines[1], "Bob-Forever (main)")
    eq(lines[2], "Protection Warrior - Tank")
    eq(lines[3], "Item level: 60")
    eq(lines[4], "Availability: Tue/Thu evenings")
    eq(lines[5], "Last seen: 2 days ago")

    a:push("PlayerProfile", remoteProfile("Cy-Forever", {
        class = "", spec = "", itemLevel = 0, role = "FLEX", isMain = false, availabilityNote = "",
    }))
    lines = L.FormatProfileLines(a.Core:GetProfile("Cy"), "Cy", NOW)
    eq(#lines, 4, "empty note should be omitted")
    eq(lines[1], "Cy-Forever (alt)"); eq(lines[2], "Unknown class - Flex"); eq(lines[3], "Item level: ?")
end)

test("FormatAgo buckets", function()
    local L = newMockClient("Alice").Logic
    eq(L.FormatAgo(NOW, NOW), "just now")
    eq(L.FormatAgo(NOW + 30, NOW), "just now", "future timestamps (clock skew) clamp to now")
    eq(L.FormatAgo(NOW - 59, NOW), "just now")
    eq(L.FormatAgo(NOW - 300, NOW), "5 min ago")
    eq(L.FormatAgo(NOW - 3 * 3600, NOW), "3 h ago")
    eq(L.FormatAgo(NOW - 86400, NOW), "1 day ago")
    eq(L.FormatAgo(NOW - 10 * 86400, NOW), "10 days ago")
end)

test("ParseSlashCommand", function()
    local L = newMockClient("Alice").Logic
    eq(L.ParseSlashCommand(""), "toggle")
    eq(L.ParseSlashCommand("   "), "toggle")
    local cmd, arg = L.ParseSlashCommand("profile")
    eq(cmd, "profile"); eq(arg, nil)
    cmd, arg = L.ParseSlashCommand("  PROFILE   Bob-Forever ")
    eq(cmd, "profile"); eq(arg, "Bob-Forever")
    cmd = L.ParseSlashCommand("help")
    eq(cmd, "help")
end)

test("RosterPlayers lists everyone in display order; Page slices and clamps", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol"))
    a:push("Signup", remoteSignup("Dee", id, { role = "DPS", timestamp = NOW - 30 }))
    a:push("Signup", remoteSignup("Tom", id, { role = "TANK", timestamp = NOW - 20 }))
    a:push("Signup", remoteSignup("Nope", id, { role = "HEAL", status = "DECLINED" }))
    a:push("Signup", remoteSignup("Tess", id, { role = "HEAL", status = "TENTATIVE" }))
    local list = a.Logic.RosterPlayers(a.Core:GetSignupsForEvent(id))
    eq(#list, 4)
    eq(list[1].player, "Tom"); eq(list[2].player, "Dee"); eq(list[3].player, "Tess"); eq(list[4].player, "Nope")
    eq(list[3].status, "TENTATIVE"); eq(list[3].role, "HEAL")

    local items, page, count = a.Logic.Page(list, 2, 3)
    eq(page, 2); eq(count, 2); eq(#items, 1); eq(items[1].player, "Nope")
    items, page = a.Logic.Page(list, 9, 3)
    eq(page, 2, "page past the end clamps to last")
    items, page = a.Logic.Page(list, 0, 3)
    eq(page, 1); eq(#items, 3)
    items, page, count = a.Logic.Page({}, 1, 12)
    eq(#items, 0); eq(page, 1); eq(count, 1)
end)

---------------------------------------------------------------------------
-- Core: RaidProgress
---------------------------------------------------------------------------

local function bossList(rec)
    local names = {}
    for boss in pairs(rec.kills) do names[#names + 1] = boss end
    table.sort(names)
    return table.concat(names, ",")
end

test("ReportProgress stores under name-realm and broadcasts a flat wire record", function()
    local a = newMockClient("Alice")
    local name, sent = a.Core:ReportProgress("Molten Core", "Normal", "Lucifron")
    eq(name, "Alice-Forever"); eq(sent, true)
    local p = a.Core:GetProgress("Alice-Forever", "Molten Core", "Normal")
    ok(p, "progress not stored")
    eq(p.player, "Alice-Forever"); eq(p.authorName, "Alice-Forever")
    eq(p.kills.Lucifron, NOW); eq(p.lastUpdated, NOW); eq(p.timestamp, NOW)
    eq(#a.broadcasts, 1)
    local b = a.broadcasts[1]
    eq(b.recordType, "RaidProgress"); eq(b.player, "Alice-Forever"); eq(b.authorName, "Alice-Forever")
    eq(b.raidName, "Molten Core"); eq(b.difficulty, "Normal")
    eq(b.bossesKilled, "Lucifron@" .. NOW); eq(b.lastUpdated, NOW); eq(b.timestamp, NOW)
    eq(b.kills, nil, "wire record must stay flat"); eq(b.contentHash, nil)
    for k, v in pairs(b) do
        ok(type(v) == "string" or type(v) == "number" or type(v) == "boolean", "non-flat field " .. k)
    end
end)

test("ReportProgress is additive: separate reports accumulate, duplicates dedupe", function()
    local a = newMockClient("Alice")
    assert(a.Core:ReportProgress("Molten Core", "Normal", "Lucifron"))
    a.clock.now = NOW + 600
    assert(a.Core:ReportProgress("Molten Core", "Normal", "Magmadar"))
    local p = a.Core:GetProgress("Alice", "Molten Core", "Normal")
    eq(bossList(p), "Lucifron,Magmadar", "second report replaced the first")
    eq(p.kills.Lucifron, NOW); eq(p.kills.Magmadar, NOW + 600); eq(p.lastUpdated, NOW + 600)
    eq(a.broadcasts[2].bossesKilled, "Lucifron@" .. NOW .. ";Magmadar@" .. (NOW + 600),
        "broadcast must carry the full merged list")

    a.clock.now = NOW + 7200
    assert(a.Core:ReportProgress("Molten Core", "Normal", "Lucifron")) -- killed again
    p = a.Core:GetProgress("Alice", "Molten Core", "Normal")
    eq(bossList(p), "Lucifron,Magmadar", "duplicate boss added twice")
    eq(p.kills.Lucifron, NOW + 7200, "re-kill moves killedAt forward")

    -- Other raid / difficulty keys are independent.
    assert(a.Core:ReportProgress("Molten Core", "Heroic", "Ragnaros"))
    assert(a.Core:ReportProgress("Onyxia's Lair", "Normal", "Onyxia"))
    eq(bossList(a.Core:GetProgress("Alice", "Molten Core", "Normal")), "Lucifron,Magmadar")
    eq(bossList(a.Core:GetProgress("Alice", "Molten Core", "Heroic")), "Ragnaros")
end)

test("ReportProgress validates raid/difficulty/boss without storing or broadcasting", function()
    local a = newMockClient("Alice")
    local long = string.rep("x", 65)
    for _, bad in ipairs({
        { "", "Normal", "Rag" }, { nil, "Normal", "Rag" }, { 5, "Normal", "Rag" },
        { "MC", "", "Rag" }, { "MC", false, "Rag" }, { "MC", string.rep("d", 33), "Rag" },
        { "MC", "Normal", "" }, { "MC", "Normal", {} }, { long, "Normal", "Rag" }, { "MC", "Normal", long },
    }) do
        local res, reason = a.Core:ReportProgress(bad[1], bad[2], bad[3])
        eq(res, nil, "accepted " .. tostring(bad[1]) .. "/" .. tostring(bad[2]) .. "/" .. tostring(bad[3]))
        ok(type(reason) == "string")
    end
    eq(next(a:db().progress), nil); eq(#a.broadcasts, 0)
    -- Exactly at the caps is fine.
    ok(a.Core:ReportProgress(string.rep("r", 64), string.rep("d", 32), string.rep("b", 64)))
end)

test("ReportProgress caps bosses per raid; no channel still stores", function()
    local a = newMockClient("Alice")
    a.commFail = "no channel"
    for i = 1, a.Core.MAX_BOSSES do
        local name, sent, err = a.Core:ReportProgress("MC", "Normal", "Boss" .. i)
        eq(name, "Alice-Forever"); eq(sent, false); eq(err, "no channel")
    end
    local res, reason = a.Core:ReportProgress("MC", "Normal", "OneTooMany")
    eq(res, nil); ok(reason:find("at most"), reason)
    ok(a.Core:ReportProgress("MC", "Normal", "Boss1"), "re-reporting a known boss at the cap")
end)

test("boss names with delimiters survive encode/decode", function()
    local a = newMockClient("Alice")
    local weird = "C'Thun; the @Old% God"
    assert(a.Core:ReportProgress("AQ40", "Normal", weird))
    assert(a.Core:ReportProgress("AQ40", "Normal", "Skeram"))
    local wire = a.broadcasts[2].bossesKilled
    eq(wire, "C'Thun%3B the %40Old%25 God@" .. NOW .. ";Skeram@" .. NOW, "delimiters must be escaped")
    local kills = assert(a.Core._DecodeKills(wire))
    eq(kills[weird], NOW); eq(kills.Skeram, NOW)
    eq(a.Core._EncodeKills(kills), wire, "encoding must be deterministic")

    -- And a remote client stores the same names.
    local b = newMockClient("Bob")
    b:push("RaidProgress", { authorName = "Alice-Forever", player = "Alice-Forever", raidName = "AQ40",
        difficulty = "Normal", bossesKilled = wire, lastUpdated = NOW, timestamp = NOW, contentHash = "x" })
    eq(b.Core:GetProgress("Alice-Forever", "AQ40", "Normal").kills[weird], NOW)

    for _, bad in ipairs({ "", "Rag", "Rag@", "@1", "Rag@1;", "Rag@1;Rag@2", "R%ag@1", "R%zzag@1", "Rag@-1", "Rag@1.5" }) do
        eq(a.Core._DecodeKills(bad), nil, "decoded malformed " .. bad)
    end
end)

test("incoming RaidProgress: author mismatch rejected, valid one stored with OnChange", function()
    local a = newMockClient("Alice")
    local calls = a:watch()
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Ragnaros = NOW }, { authorName = "Mallory-Forever" }))
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Ragnaros = NOW }, { authorName = "Bob" })) -- short != full
    eq(a.Core:GetProgress("Bob-Forever", "Molten Core", "Normal"), nil, "spoofed progress stored")
    eq(#calls, 0, "OnChange fired for a rejected record")
    eq(#a.log, 2)
    ok(a.log[1]:find("Mallory%-Forever is not Bob%-Forever"), a.log[1])

    a:push("RaidProgress", remoteProgress("Bob-Forever", { Ragnaros = NOW - 10, Lucifron = NOW - 20 }))
    local p = a.Core:GetProgress("Bob", "Molten Core", "Normal")
    ok(p, "valid progress dropped")
    eq(bossList(p), "Lucifron,Ragnaros"); eq(p.hopCount, nil); eq(p.bossesKilled, nil); eq(p.lastUpdated, NOW - 10)
    eq(#calls, 1); eq(calls[1].kind, "RaidProgress"); eq(calls[1].record.player, "Bob-Forever")

    -- Mallory can't add kills to Bob's record either.
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Onyxia = NOW }, { authorName = "Mallory-Forever" }))
    eq(bossList(a.Core:GetProgress("Bob", "Molten Core", "Normal")), "Lucifron,Ragnaros")
    eq(#calls, 1)
end)

test("incoming RaidProgress merges additively in any order and never shrinks", function()
    local older = remoteProgress("Bob-Forever", { Lucifron = 100, Magmadar = 200 }, { contentHash = "h1" })
    local newer = remoteProgress("Bob-Forever", { Lucifron = 150, Garr = 300 }, { contentHash = "h2" })
    local c1, c2 = newMockClient("C1"), newMockClient("C2")
    c1:push("RaidProgress", older); c1:push("RaidProgress", newer)
    c2:push("RaidProgress", newer); c2:push("RaidProgress", older)
    for _, c in ipairs({ c1, c2 }) do
        local p = c.Core:GetProgress("Bob-Forever", "Molten Core", "Normal")
        eq(bossList(p), "Garr,Lucifron,Magmadar", "union of kill lists")
        eq(p.kills.Lucifron, 150, "later killedAt wins per boss")
        eq(p.kills.Magmadar, 200); eq(p.lastUpdated, 300); eq(p.timestamp, 300)
    end
    -- An older, smaller record (e.g. a late relay) changes nothing and does not notify.
    local calls = c1:watch()
    c1:push("RaidProgress", remoteProgress("Bob-Forever", { Lucifron = 50 }))
    c1:push("RaidProgress", newer) -- identical
    eq(#calls, 0, "no-op merge notified")
    eq(bossList(c1.Core:GetProgress("Bob-Forever", "Molten Core", "Normal")), "Garr,Lucifron,Magmadar")
end)

test("a local report merges onto progress heard from the network for our own name", function()
    local a = newMockClient("Alice")
    -- Our own earlier progress comes back to us via gossip (e.g. after a reinstall).
    a:push("RaidProgress", remoteProgress("Alice-Forever", { Lucifron = NOW - 86400 }))
    assert(a.Core:ReportProgress("Molten Core", "Normal", "Magmadar"))
    eq(bossList(a.Core:GetProgress("Alice", "Molten Core", "Normal")), "Lucifron,Magmadar")
    eq(a.broadcasts[1].bossesKilled, "Lucifron@" .. (NOW - 86400) .. ";Magmadar@" .. NOW)
end)

test("invalid incoming RaidProgress fields are dropped and logged", function()
    local a = newMockClient("Alice")
    local many = {}
    for i = 1, 41 do many["B" .. i] = NOW end
    for _, bad in ipairs({
        { raidName = "" }, { raidName = string.rep("r", 65) }, { difficulty = "" }, { difficulty = 3 },
        { bossesKilled = "" }, { bossesKilled = 7 }, { bossesKilled = "Rag@x" },
        { bossesKilled = string.rep("b", 65) .. "@1" }, { lastUpdated = "now" }, { player = "", authorName = "" },
    }) do
        a:push("RaidProgress", remoteProgress("Carl-Forever", { Rag = NOW }, bad))
    end
    a:push("RaidProgress", remoteProgress("Carl-Forever", many))
    eq(next(a:db().progress), nil, "invalid progress stored")
    eq(#a.log, 11, "each rejection should be logged")
end)

test("GetProgress / GetProgressForPlayer / GetAllProgress", function()
    local a = newMockClient("Alice")
    eq(a.Core:GetProgress("Bob-Forever", "Molten Core", "Normal"), nil)
    eq(a.Core:GetProgress(nil, "Molten Core", "Normal"), nil)
    eq(#a.Core:GetProgressForPlayer("Bob"), 0)
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Rag = NOW }, { raidName = "Molten Core", difficulty = "Normal" }))
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Ony = NOW }, { raidName = "Onyxia's Lair", difficulty = "Normal" }))
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Rag = NOW }, { raidName = "Molten Core", difficulty = "Heroic" }))
    a:push("RaidProgress", remoteProgress("Zed-Elsewhere", { Rag = NOW }))
    ok(a.Core:GetProgress("Bob", "Molten Core", "Normal"), "short name should resolve on own realm")
    eq(a.Core:GetProgress("Bob", "Molten Core", "Mythic"), nil)
    eq(a.Core:GetProgress("Bob", "Blackwing Lair", "Normal"), nil)
    eq(a.Core:GetProgress("Zed", "Molten Core", "Normal"), nil, "short name must not match another realm")
    local list = a.Core:GetProgressForPlayer("Bob-Forever")
    eq(#list, 3)
    eq(list[1].raidName .. "/" .. list[1].difficulty, "Molten Core/Heroic")
    eq(list[2].raidName .. "/" .. list[2].difficulty, "Molten Core/Normal")
    eq(list[3].raidName, "Onyxia's Lair")
    eq(#a.Core:GetAllProgress(), 4)
end)

test("GetRecentKillers: distinct players, inclusive window start, future skew bound", function()
    local a = newMockClient("Alice")
    local W = 7 * 86400
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Rag = NOW - W }))         -- exactly at start: in
    a:push("RaidProgress", remoteProgress("Cat-Forever", { Rag = NOW - W - 1 }))     -- one second too old
    a:push("RaidProgress", remoteProgress("Dan-Forever", { Rag = NOW }))             -- now: in
    a:push("RaidProgress", remoteProgress("Eve-Forever", { Rag = NOW + 300 }))       -- max skew: in
    a:push("RaidProgress", remoteProgress("Fay-Forever", { Rag = NOW + 301 }))       -- too far ahead
    a:push("RaidProgress", remoteProgress("Gus-Forever", { Rag = NOW }, { difficulty = "Heroic" }))
    a:push("RaidProgress", remoteProgress("Hal-Forever", { Garr = NOW }))            -- other boss
    -- Bob reporting the boss twice is still one player.
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Rag = NOW - W, Garr = NOW - 5 }, { contentHash = "b2" }))

    local names, n = a.Core:GetRecentKillers("Molten Core", "Normal", "Rag", W)
    eq(n, 3); eq(table.concat(names, ","), "Bob-Forever,Dan-Forever,Eve-Forever")
    local _, dflt = a.Core:GetRecentKillers("Molten Core", "Normal", "Rag")
    eq(dflt, 3, "default window is RECENT_KILL_WINDOW (7 days)")
    local _, short = a.Core:GetRecentKillers("Molten Core", "Normal", "Rag", 0)
    eq(short, 2, "zero window: only kills at now..now+skew")
    eq(select(2, a.Core:GetRecentKillers("Molten Core", "Heroic", "Rag", W)), 1)
    eq(select(2, a.Core:GetRecentKillers("Molten Core", "Normal", "Nobody", W)), 0)
    eq(select(2, a.Core:GetRecentKillers("Blackwing Lair", "Normal", "Rag", W)), 0)

    a.clock.now = NOW + 1 -- Bob's kill slides out, Fay's future kill slides into the skew bound
    names = a.Core:GetRecentKillers("Molten Core", "Normal", "Rag", W)
    eq(table.concat(names, ","), "Dan-Forever,Eve-Forever,Fay-Forever")
end)

test("OnChange fires for local reports, including repeats", function()
    local a = newMockClient("Alice")
    local calls = a:watch()
    assert(a.Core:ReportProgress("Molten Core", "Normal", "Lucifron"))
    eq(#calls, 1); eq(calls[1].kind, "RaidProgress"); eq(calls[1].record.player, "Alice-Forever")
    eq(calls[1].record.kills.Lucifron, NOW)
    a.Core:ReportProgress("", "Normal", "Lucifron") -- invalid
    eq(#calls, 1, "invalid report notified")
end)

---------------------------------------------------------------------------
-- UILogic: progress
---------------------------------------------------------------------------

test("BuildProgressReport trims, requires every field, enforces caps", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    local r = assert(L.BuildProgressReport({ raidName = " Molten Core ", difficulty = "Normal ", bossName = " Garr" }))
    eq(r.raidName, "Molten Core"); eq(r.difficulty, "Normal"); eq(r.bossName, "Garr")
    ok(a.Core:ReportProgress(r.raidName, r.difficulty, r.bossName), "output rejected by ReportProgress")
    for key, bad in pairs({ raidName = "  ", difficulty = "", bossName = string.rep("b", 65) }) do
        local form = { raidName = "MC", difficulty = "Normal", bossName = "Garr" }
        form[key] = bad
        local res, err = L.BuildProgressReport(form)
        eq(res, nil, "accepted bad " .. key); ok(type(err) == "string")
    end
    eq(select(2, L.BuildProgressReport({ raidName = "MC", difficulty = "N" })), "boss name is required")
end)

test("KnownRaids merges event and progress raids, distinct and sorted", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    eq(#L.KnownRaids({}, {}), 0)
    a:push("RaidEvent", remoteEvent("Carol", { raidName = "Onyxia's Lair", difficulty = "Normal" }))
    a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-2-2", raidName = "Molten Core", difficulty = "" }))
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Rag = NOW }))
    a:push("RaidProgress", remoteProgress("Dan-Forever", { Rag = NOW }))
    a:push("RaidProgress", remoteProgress("Dan-Forever", { Ony = NOW }, { raidName = "Onyxia's Lair" }))
    local raids = L.KnownRaids(a.Core:GetUpcomingEvents(), a.Core:GetAllProgress())
    eq(#raids, 3)
    eq(raids[1].raidName .. "/" .. raids[1].difficulty, "Molten Core/")
    eq(raids[2].raidName .. "/" .. raids[2].difficulty, "Molten Core/Normal")
    eq(raids[3].raidName .. "/" .. raids[3].difficulty, "Onyxia's Lair/Normal")
end)

test("BossChecklist: union of reported bosses, own ticks, others-recent excludes self", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    eq(#L.BossChecklist("Molten Core", "Normal", "Alice-Forever"), 0)
    a:push("RaidProgress", remoteProgress("Bob-Forever", { Lucifron = NOW - 100, Garr = NOW - 100 }))
    a:push("RaidProgress", remoteProgress("Cat-Forever", { Garr = NOW - 30 * 86400 })) -- not recent
    a:push("RaidProgress", remoteProgress("Dan-Forever", { Onyxia = NOW }, { raidName = "Onyxia's Lair" }))
    a.clock.now = NOW
    assert(a.Core:ReportProgress("Molten Core", "Normal", "Garr"))

    local rows = L.BossChecklist("Molten Core", "Normal", "Alice-Forever")
    eq(#rows, 2, "Onyxia (other raid) must not appear")
    eq(rows[1].boss, "Garr"); eq(rows[1].killed, true); eq(rows[1].killedAt, NOW)
    eq(rows[1].othersRecent, 1, "Bob only: Cat is too old, Alice is self")
    eq(rows[2].boss, "Lucifron"); eq(rows[2].killed, false); eq(rows[2].killedAt, nil); eq(rows[2].othersRecent, 1)

    eq(L.FormatChecklistRow(rows[1], NOW + 86400), "[x] Garr - 1 day ago (1 other recent)")
    eq(L.FormatChecklistRow(rows[2], NOW), "[ ] Lucifron (1 other recent)")
    eq(L.FormatChecklistRow({ boss = "X", killed = false, othersRecent = 0 }, NOW), "[ ] X (0 others recent)")
end)

test("FormatProgressLines / FormatProgressSummary label progress as self-reported", function()
    local a = newMockClient("Alice")
    local L = a.Logic
    local none = L.FormatProgressLines("Bob", a.Core:GetProgressForPlayer("Bob"), NOW)
    eq(#none, 2)
    eq(none[1], "Bob - raid progress (Self-reported, unverified.)")
    eq(none[2], "No raid progress reported yet.")
    eq(#L.FormatProgressSummary({}), 0)

    a:push("RaidProgress", remoteProgress("Bob-Forever", { Lucifron = NOW - 2 * 86400, Garr = NOW - 3600 }))
    a:push("RaidProgress", remoteProgress("Dan-Forever", { Garr = NOW - 60 }))
    local lines = L.FormatProgressLines("Bob", a.Core:GetProgressForPlayer("Bob"), NOW)
    local text = table.concat(lines, "\n")
    ok(lines[1]:find("Self-reported, unverified", 1, true), lines[1])
    ok(text:find("Molten Core (Normal): 2 bosses, updated 1 h ago", 1, true), text)
    ok(text:find("  Garr - reported 1 h ago (1 other recent)", 1, true), text)
    ok(text:find("  Lucifron - reported 2 days ago (0 others recent)", 1, true), text)
    ok(text:find("does not confirm", 1, true), "missing context-only note")
    for _, word in ipairs({ "verified", "corroborated", "confirmed" }) do
        for _, line in ipairs(lines) do
            local lower = line:lower()
            ok(not lower:find(" " .. word, 1, true) or lower:find("un" .. word, 1, true)
                or lower:find("not confirm", 1, true), "overclaiming text: " .. line)
        end
    end

    for i = 1, 3 do
        a:push("RaidProgress", remoteProgress("Bob-Forever", { Boss = NOW }, { raidName = "Raid" .. i, contentHash = "r" .. i }))
    end
    local summary = L.FormatProgressSummary(a.Core:GetProgressForPlayer("Bob"))
    eq(summary[1], "Raid progress (Self-reported, unverified.):")
    eq(summary[2], "Molten Core (Normal): 2 bosses")
    eq(summary[3], "Raid1 (Normal): 1 boss")
    eq(#summary, 5); eq(summary[5], "+1 more")
end)

test("ParseSlashCommand: progress [name]", function()
    local L = newMockClient("Alice").Logic
    local cmd, arg = L.ParseSlashCommand("progress")
    eq(cmd, "progress"); eq(arg, nil)
    cmd, arg = L.ParseSlashCommand("Progress Bob-Forever")
    eq(cmd, "progress"); eq(arg, "Bob-Forever")
end)

---------------------------------------------------------------------------
-- Core: Review
---------------------------------------------------------------------------

-- Carol leads a Molten Core run that started an hour ago. Alice, Bob and Dan
-- are SIGNED_UP (stored under short names, as real Signups are), Tess is
-- tentative and Nope declined.
local function reviewSetup(name)
    local c = newMockClient(name or "Alice")
    local id = remoteEvent("Carol").eventId
    c:push("RaidEvent", remoteEvent("Carol", { startTime = NOW - 3600 }))
    for i, p in ipairs({ "Alice", "Bob", "Dan" }) do
        c:push("Signup", remoteSignup(p, id, { timestamp = NOW - 100 + i }))
    end
    c:push("Signup", remoteSignup("Tess", id, { status = "TENTATIVE" }))
    c:push("Signup", remoteSignup("Nope", id, { status = "DECLINED" }))
    return c, id
end

local function remoteReview(author, subject, eventId, extra)
    local r = {
        authorName = author,
        author = author,
        subject = subject,
        raidEventId = eventId,
        rating = 4,
        tag = "solid",
        timestamp = NOW - 10,
        contentHash = "rev" .. author .. subject,
    }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

local function reviewCount(c, subject)
    return #c.Core:GetReviewsForPlayer(subject)
end

test("SubmitReview stores under name-realm, broadcasts a flat record, fires OnChange", function()
    local a, id = reviewSetup()
    local calls = a:watch()
    local done, sent = a.Core:SubmitReview("Bob", id, 5, "great tank")
    eq(done, true); eq(sent, true)
    local list = a.Core:GetReviewsForPlayer("Bob-Forever")
    eq(#list, 1)
    local r = list[1]
    eq(r.subject, "Bob-Forever", "short subject resolves on our realm")
    eq(r.author, "Alice-Forever"); eq(r.authorName, "Alice-Forever"); eq(r.raidEventId, id)
    eq(r.rating, 5); eq(r.tag, "great tank"); eq(r.timestamp, NOW); eq(r.acceptedAt, NOW)
    eq(r.contentHash, "hash0001")
    eq(#a.broadcasts, 1)
    local b = a.broadcasts[1]
    eq(b.recordType, "Review"); eq(b.subject, "Bob-Forever"); eq(b.author, "Alice-Forever")
    eq(b.authorName, "Alice-Forever"); eq(b.raidEventId, id); eq(b.rating, 5); eq(b.tag, "great tank")
    eq(b.acceptedAt, nil, "local-only acceptedAt must not go on the wire"); eq(b.contentHash, nil)
    eq(#calls, 1); eq(calls[1].kind, "Review"); eq(calls[1].record.subject, "Bob-Forever")
end)

test("SubmitReview clamps rating, truncates tag, keeps the record locally with no channel", function()
    local a, id = reviewSetup()
    a.commFail = "no channel"
    local done, sent, err = a.Core:SubmitReview("Bob-Forever", id, 99, string.rep("t", 60))
    eq(done, true); eq(sent, false); eq(err, "no channel")
    local r = a.Core:GetReviewsForPlayer("Bob")[1]
    eq(r.rating, 5); eq(#r.tag, a.Core.MAX_TAG_LEN)
    assert(a.Core:SubmitReview("Dan", id, -3))
    eq(a.Core:GetReviewsForPlayer("Dan")[1].rating, 1); eq(a.Core:GetReviewsForPlayer("Dan")[1].tag, "")
    assert(a.Core:SubmitReview("Carol", id, 3.9))
    eq(a.Core:GetReviewsForPlayer("Carol")[1].rating, 3, "rating is floored")
    for _, bad in ipairs({ "4", 0 / 0, nil, {} }) do
        local res, reason = a.Core:SubmitReview("Tess", id, bad)
        eq(res, nil, "accepted rating " .. tostring(bad)); ok(type(reason) == "string")
    end
    eq(reviewCount(a, "Tess"), 0)
end)

test("gate: a review for an unknown eventId is rejected, local and incoming", function()
    local a = reviewSetup()
    local calls = a:watch()
    local res, reason = a.Core:SubmitReview("Bob", "Carol-999-1", 5)
    eq(res, nil); eq(reason, "unknown event")
    res, reason = a.Core:SubmitReview("Bob", nil, 5)
    eq(res, nil); eq(reason, "unknown event")
    -- Signups exist for the id, but the RaidEvent itself was never heard.
    a:push("Signup", remoteSignup("Bob", "Carol-999-1"))
    a:push("Signup", remoteSignup("Dan", "Carol-999-1"))
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", "Carol-999-1"))
    eq(reviewCount(a, "Dan"), 0); eq(#a.broadcasts, 0)
    eq(#calls, 2, "only the two Signups notified")
    ok(a.log[#a.log]:find("unknown event"), a.log[#a.log])
end)

test("gate: an author not SIGNED_UP for the event is rejected, local and incoming", function()
    local a, id = reviewSetup("Tess") -- Tess is only tentative
    local res, reason = a.Core:SubmitReview("Bob", id, 5)
    eq(res, nil); ok(reason:find("not signed up"), reason)
    eq(#a.broadcasts, 0)

    local m = reviewSetup("Mallory") -- Mallory has no signup at all
    res = m.Core:SubmitReview("Bob", id, 1)
    eq(res, nil)

    a:push("Review", remoteReview("Mallory-Forever", "Bob-Forever", id, { rating = 1 }))
    a:push("Review", remoteReview("Nope-Forever", "Bob-Forever", id, { rating = 1 }))   -- declined
    a:push("Review", remoteReview("Tess-Forever", "Bob-Forever", id, { rating = 1 }))   -- tentative
    a:push("Review", remoteReview("Bob-Elsewhere", "Dan-Forever", id, { rating = 1 }))  -- other realm's Bob
    eq(reviewCount(a, "Bob"), 0); eq(reviewCount(a, "Dan"), 0)
    ok(a.log[#a.log]:find("Bob%-Elsewhere is not signed up"), a.log[#a.log])

    -- An author who later drops to DECLINED can no longer review.
    a:push("Review", remoteReview("Dan-Forever", "Bob-Forever", id))
    eq(reviewCount(a, "Bob"), 1)
    a:push("Signup", remoteSignup("Dan", id, { status = "DECLINED", timestamp = NOW }))
    a:push("Review", remoteReview("Dan-Forever", "Alice-Forever", id))
    eq(reviewCount(a, "Alice"), 0)
end)

test("gate: self-reviews are rejected, local and incoming", function()
    local a, id = reviewSetup()
    local res, reason = a.Core:SubmitReview("Alice", id, 5)
    eq(res, nil); eq(reason, "cannot review yourself")
    res = a.Core:SubmitReview("Alice-Forever", id, 5)
    eq(res, nil)
    a:push("Review", remoteReview("Bob-Forever", "Bob-Forever", id, { rating = 5 }))
    eq(reviewCount(a, "Bob"), 0); eq(reviewCount(a, "Alice"), 0); eq(#a.broadcasts, 0)
    ok(a.log[#a.log]:find("cannot review yourself"), a.log[#a.log])
    -- A short subject can't sneak past the check: incoming names must be name-realm.
    a:push("Review", remoteReview("Bob-Forever", "Bob", id, { rating = 5 }))
    eq(reviewCount(a, "Bob"), 0)
    ok(a.log[#a.log]:find("bad subject"), a.log[#a.log])
end)

test("gate: one review per (author, subject, event); a newer one replaces, an older one is ignored", function()
    local a, id = reviewSetup()
    local calls = a:watch()
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, { rating = 2, timestamp = NOW - 50, contentHash = "a" }))
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, { rating = 5, timestamp = NOW - 20, contentHash = "b" }))
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, { rating = 1, timestamp = NOW - 30, contentHash = "c" }))
    local list = a.Core:GetReviewsForPlayer("Dan")
    eq(#list, 1, "same author/subject/event stacked")
    eq(list[1].rating, 5); eq(list[1].hopCount, nil)
    eq(#calls, 2, "stale replay must not notify")

    -- Our own second review in the same second replaces the first.
    assert(a.Core:SubmitReview("Dan", id, 3, "ok"))
    assert(a.Core:SubmitReview("Dan", id, 4, "better"))
    list = a.Core:GetReviewsForPlayer("Dan")
    eq(#list, 2, "Bob's + Alice's")
    local mine = list[1].author == "Alice-Forever" and list[1] or list[2]
    eq(mine.rating, 4); eq(mine.tag, "better"); eq(mine.timestamp, NOW + 1)

    -- The same pair in a different event is a separate review.
    local id2 = "Carol-2-2"
    a:push("RaidEvent", remoteEvent("Carol", { eventId = id2, startTime = NOW - 86400 }))
    a:push("Signup", remoteSignup("Bob", id2))
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id2, { rating = 1, contentHash = "d" }))
    local agg = a.Core:GetReviewAggregate("Dan")
    eq(agg.count, 3); eq(agg.authors, 2)
end)

test("gate: rate limit trips after N accepted reviews per author and resets after the window", function()
    local a, id = reviewSetup()
    local N = a.Core.MAX_REVIEWS_PER_WINDOW
    eq(N, 10); eq(a.Core.REVIEW_RATE_WINDOW, 3600)
    for i = 1, N do
        -- Back-dated timestamps must not help: the limit uses our clock at acceptance.
        a:push("Review", remoteReview("Bob-Forever", "P" .. i .. "-Forever", id, { timestamp = NOW - 100000 }))
    end
    for i = 1, N do eq(reviewCount(a, "P" .. i .. "-Forever"), 1, "review " .. i .. " under the limit dropped") end
    a:push("Review", remoteReview("Bob-Forever", "P11-Forever", id))
    eq(reviewCount(a, "P11-Forever"), 0, "review past the limit accepted")
    ok(a.log[#a.log]:find("rate limit"), a.log[#a.log])
    -- Other authors are unaffected.
    a:push("Review", remoteReview("Dan-Forever", "P11-Forever", id))
    eq(reviewCount(a, "P11-Forever"), 1)

    a.clock.now = NOW + 3599
    a:push("Review", remoteReview("Bob-Forever", "P12-Forever", id))
    eq(reviewCount(a, "P12-Forever"), 0, "window not over yet")
    a.clock.now = NOW + 3600
    a:push("Review", remoteReview("Bob-Forever", "P12-Forever", id))
    eq(reviewCount(a, "P12-Forever"), 1, "limit should reset after the window")
end)

test("gate: the local player is rate limited too", function()
    local a, id = reviewSetup()
    for i = 1, a.Core.MAX_REVIEWS_PER_WINDOW do
        assert(a.Core:SubmitReview("P" .. i, id, 4))
    end
    local res, reason = a.Core:SubmitReview("Bob", id, 4)
    eq(res, nil); ok(reason:find("rate limit"), reason)
    eq(#a.broadcasts, a.Core.MAX_REVIEWS_PER_WINDOW)
    a.clock.now = NOW + 3600
    ok(a.Core:SubmitReview("Bob", id, 4), "limit should reset after the window")
end)

test("gate: fail closed when the event is known but no roster data has been heard", function()
    local a = newMockClient("Alice")
    local id = remoteEvent("Carol").eventId
    a:push("RaidEvent", remoteEvent("Carol"))
    local calls = a:watch()
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id))
    eq(reviewCount(a, "Dan"), 0, "unverifiable review accepted")
    ok(a.log[#a.log]:find("no roster data"), a.log[#a.log])
    local res, reason = a.Core:SubmitReview("Dan", id, 4)
    eq(res, nil); ok(reason:find("no roster data"), reason)
    eq(#calls, 0)
    -- Once the roster arrives, a fresh review is checked normally. The earlier
    -- one is not resurrected: rejected reviews are not buffered.
    a:push("Signup", remoteSignup("Bob", id))
    eq(reviewCount(a, "Dan"), 0)
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, { contentHash = "again" }))
    eq(reviewCount(a, "Dan"), 1)
end)

test("invalid incoming Review fields are dropped and logged", function()
    local a, id = reviewSetup()
    for _, bad in ipairs({
        { rating = 0 }, { rating = 6 }, { rating = 4.5 }, { rating = "4" }, { tag = string.rep("x", 41) },
        { tag = 5 }, { subject = "Dan" }, { subject = "" }, { raidEventId = "" }, { timestamp = "now" },
        { authorName = "Mallory-Forever" }, { author = "Bob", authorName = "Bob" },
    }) do
        a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, bad))
    end
    eq(reviewCount(a, "Dan"), 0, "invalid review stored")
    eq(#a.log, 12, "each rejection should be logged")
    ok(a.log[11]:find("Mallory%-Forever is not Bob%-Forever"), a.log[11])
    -- Exactly at the caps is fine.
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, { rating = 1, tag = string.rep("x", 40) }))
    eq(reviewCount(a, "Dan"), 1)
end)

test("GetReviewsForPlayer / GetReviewAggregate", function()
    local a, id = reviewSetup()
    eq(reviewCount(a, "Dan"), 0)
    local empty = a.Core:GetReviewAggregate("Dan")
    eq(empty.count, 0); eq(empty.average, nil); eq(empty.authors, 0)
    eq(#a.Core:GetReviewsForPlayer(nil), 0)

    local id2 = "Carol-2-2"
    a:push("RaidEvent", remoteEvent("Carol", { eventId = id2, startTime = NOW - 86400 }))
    a:push("Signup", remoteSignup("Bob", id2))
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, { rating = 5, timestamp = NOW - 30 }))
    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id2, { rating = 2, timestamp = NOW - 20, contentHash = "x" }))
    a:push("Review", remoteReview("Carol-Forever", "Dan-Forever", id, { rating = 4, timestamp = NOW - 40 }))
    eq(reviewCount(a, "Dan"), 2, "Carol is the leader, not SIGNED_UP: her review is dropped")
    a:push("Signup", remoteSignup("Carol", id))
    a:push("Review", remoteReview("Carol-Forever", "Dan-Forever", id, { rating = 4, timestamp = NOW - 40, contentHash = "y" }))
    a:push("Review", remoteReview("Bob-Forever", "Alice-Forever", id, { rating = 1 }))

    local list = a.Core:GetReviewsForPlayer("Dan")
    eq(#list, 3)
    eq(list[1].timestamp, NOW - 20, "newest first"); eq(list[2].timestamp, NOW - 30); eq(list[3].timestamp, NOW - 40)
    eq(list[1].author, "Bob-Forever"); eq(list[3].author, "Carol-Forever", "author is always kept")
    eq(#a.Core:GetReviewsForPlayer("Dan-Forever"), 3)
    eq(#a.Core:GetReviewsForPlayer("Dan-Elsewhere"), 0)
    local agg = a.Core:GetReviewAggregate("Dan")
    eq(agg.count, 3); eq(agg.authors, 2, "Bob twice is one voice")
    ok(math.abs(agg.average - 11 / 3) < 1e-9, "average " .. tostring(agg.average))
    eq(a.Core:GetReviewAggregate("Alice").count, 1)
end)

test("IsSignedUp / GetFullName / GetAllEvents", function()
    local a, id = reviewSetup()
    ok(a.Core:IsSignedUp(id, "Bob")); ok(a.Core:IsSignedUp(id, "Bob-Forever"))
    ok(not a.Core:IsSignedUp(id, "Bob-Elsewhere")); ok(not a.Core:IsSignedUp(id, "Tess"))
    ok(not a.Core:IsSignedUp(id, "Nobody")); ok(not a.Core:IsSignedUp("nope", "Bob"))
    eq(a.Core:GetFullName("Bob"), "Bob-Forever"); eq(a.Core:GetFullName("Bob-Elsewhere"), "Bob-Elsewhere")
    a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-0-0", startTime = NOW - 86400 }))
    local all = a.Core:GetAllEvents()
    eq(#all, 2); eq(all[1].eventId, "Carol-0-0")
end)

---------------------------------------------------------------------------
-- UILogic: reviews
---------------------------------------------------------------------------

test("ReviewableEvents / CanRateEvent: started events the player is signed up for", function()
    local a, id = reviewSetup()
    local L = a.Logic
    a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-3-3", startTime = NOW + 3600 })) -- future
    a:push("Signup", remoteSignup("Alice", "Carol-3-3"))
    a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-4-4", startTime = NOW - 60 }))   -- tentative
    a:push("Signup", remoteSignup("Alice", "Carol-4-4", { status = "TENTATIVE" }))
    a:push("RaidEvent", remoteEvent("Carol", { eventId = "Carol-5-5", startTime = NOW - 86400 }))
    a:push("Signup", remoteSignup("Alice", "Carol-5-5"))
    local list = L.ReviewableEvents(a.Core:GetAllEvents(), "Alice-Forever", NOW)
    eq(#list, 2)
    eq(list[1].eventId, id, "most recent first"); eq(list[2].eventId, "Carol-5-5")
    ok(L.CanRateEvent(a.Core:GetSignupsForEvent(id), "Alice-Forever", NOW))
    ok(not L.CanRateEvent(a.Core:GetSignupsForEvent("Carol-3-3"), "Alice-Forever", NOW), "not started")
    ok(not L.CanRateEvent(a.Core:GetSignupsForEvent("Carol-4-4"), "Alice-Forever", NOW), "tentative")
    ok(not L.CanRateEvent(a.Core:GetSignupsForEvent("unknown"), "Alice-Forever", NOW))
    ok(not L.CanRateEvent(nil, "Alice-Forever", NOW))
    eq(L.FormatEventLabel(list[1]), "Molten Core (Normal) - Thu 24 Dec 11:00")
end)

test("ReviewSubjects: leader then SIGNED_UP players, never self, marks own existing rating", function()
    local a, id = reviewSetup()
    local L = a.Logic
    assert(a.Core:SubmitReview("Dan", id, 3))
    local subjects = L.ReviewSubjects(a.Core:GetSignupsForEvent(id), "Alice-Forever")
    eq(#subjects, 3, "Carol, Bob, Dan (no Alice, no tentative/declined)")
    eq(subjects[1].name, "Carol-Forever"); eq(subjects[1].note, "Leader")
    eq(subjects[2].name, "Bob-Forever"); eq(subjects[2].note, "D"); eq(subjects[2].rated, nil)
    eq(subjects[3].name, "Dan-Forever"); eq(subjects[3].rated, 3)
    eq(#L.ReviewSubjects(a.Core:GetSignupsForEvent("unknown"), "Alice-Forever"), 0)
    -- Every subject offered is one SubmitReview accepts.
    for _, s in ipairs(subjects) do
        ok(a.Core:SubmitReview(s.name, id, 4), "subject " .. s.name .. " rejected")
    end
end)

test("BuildReview validates the rate form and its output is accepted by SubmitReview", function()
    local a, id = reviewSetup()
    local L = a.Logic
    local r = assert(L.BuildReview({ subject = "Bob-Forever", rating = 5, tag = "  great tank " }))
    eq(r.subject, "Bob-Forever"); eq(r.rating, 5); eq(r.tag, "great tank")
    ok(a.Core:SubmitReview(r.subject, id, r.rating, r.tag))
    eq(L.BuildReview({ subject = "Bob-Forever", rating = 3 }).tag, "", "tag is optional")
    for _, bad in ipairs({
        { rating = 5 }, { subject = "", rating = 5 }, { subject = "Bob-Forever" },
        { subject = "Bob-Forever", rating = 0 }, { subject = "Bob-Forever", rating = 6 },
        { subject = "Bob-Forever", rating = 2.5 }, { subject = "Bob-Forever", rating = 3, tag = string.rep("t", 41) },
    }) do
        local res, err = L.BuildReview(bad)
        eq(res, nil); ok(type(err) == "string")
    end
end)

test("review viewer/summary text carries the community-reported disclaimer and authors", function()
    local a, id = reviewSetup()
    local L = a.Logic
    eq(L.REVIEW_DISCLAIMER, "Community-reported, unverified.")
    local none = L.FormatReviewLines("Dan", a.Core:GetReviewAggregate("Dan"), a.Core:GetReviewsForPlayer("Dan"), NOW)
    eq(none[1], "Dan - reviews (Community-reported, unverified.)")
    eq(none[2], "No reviews heard yet.")
    eq(none[#none], L.REVIEW_NOTE)
    eq(#L.FormatReviewSummary(a.Core:GetReviewAggregate("Dan")), 0)

    a:push("Review", remoteReview("Bob-Forever", "Dan-Forever", id, { rating = 5, tag = "great tank", timestamp = NOW - 7200 }))
    a:push("Review", remoteReview("Alice-Forever", "Dan-Forever", id, { rating = 2, tag = "", timestamp = NOW - 60 }))
    local agg = a.Core:GetReviewAggregate("Dan")
    eq(L.FormatReviewAggregate(agg), "3.5/5 average from 2 reviews by 2 players")
    local lines = L.FormatReviewLines("Dan", agg, a.Core:GetReviewsForPlayer("Dan"), NOW)
    eq(lines[1], "Dan - reviews (Community-reported, unverified.)")
    eq(lines[4], "2/5 by Alice-Forever - Molten Core (Normal) 24 Dec, 1 min ago")
    eq(lines[5], "5/5 by Bob-Forever: \"great tank\" - Molten Core (Normal) 24 Dec, 2 h ago")
    ok(table.concat(lines, "\n"):find("Not a global reputation score", 1, true))
    for _, word in ipairs({ "verified", "corroborated", "confirmed", "trusted" }) do
        for _, line in ipairs(lines) do
            local lower = line:lower()
            ok(not lower:find(" " .. word, 1, true) or lower:find("un" .. word, 1, true), "overclaiming text: " .. line)
        end
    end
    local summary = L.FormatReviewSummary(agg)
    eq(summary[1], "Reviews (Community-reported, unverified.):")
    eq(summary[2], "3.5/5 average from 2 reviews by 2 players")
    eq(L.FormatReviewAggregate({ count = 1, average = 4, authors = 1 }), "4.0/5 average from 1 review by 1 player")
end)

test("ParseSlashCommand: rate / reviews [name]", function()
    local L = newMockClient("Alice").Logic
    eq(L.ParseSlashCommand("rate"), "rate")
    local cmd, arg = L.ParseSlashCommand("Reviews Bob-Forever")
    eq(cmd, "reviews"); eq(arg, "Bob-Forever")
end)

---------------------------------------------------------------------------
-- Integration with the real Comm.lua
---------------------------------------------------------------------------

-- Two clients in one guild; every SendAddonMessage is queued and flushed to all
-- guild members, the sender included (GUILD echoes back).
local function newGuild(names)
    local queue, clients, clock = {}, {}, { now = NOW }
    for _, name in ipairs(names) do
        local c = newEnv(name, clock)
        c.env.C_ChatInfo = {
            RegisterAddonMessagePrefix = function() return true end,
            SendAddonMessage = function(prefix, text, channel)
                assert(#text <= 255)
                queue[#queue + 1] = { prefix = prefix, text = text, channel = channel, from = name .. "-Forever" }
            end,
        }
        c.env.C_Timer = { After = function() end }
        c.env.IsInGuild = function() return true end
        c.env.IsInRaid = function() return false end
        c.env.IsInGroup = function() return false end
        c:load(CORE_PATH)
        c:load(COMM_PATH)
        c:load(LOGIC_PATH)
        c:fire("ADDON_LOADED", "CommuniRaid")
        c.Core = c.env.CommuniRaid.Core
        clients[name] = c
    end
    local function flush()
        local n = 0
        while #queue > 0 do
            local m = table.remove(queue, 1)
            for _, c in pairs(clients) do
                c:fire("CHAT_MSG_ADDON", m.prefix, m.text, m.channel, m.from, c.name)
            end
            n = n + 1
            assert(n < 1000, "message storm")
        end
    end
    return clients, flush
end

test("integration: event + signup gossip between two real Comm clients", function()
    local clients, flush = newGuild({ "Alice", "Bob" })
    local alice, bob = clients.Alice, clients.Bob
    local aliceCalls, bobCalls = {}, {}
    alice.Core:OnChange(function(kind) aliceCalls[#aliceCalls + 1] = kind end)
    bob.Core:OnChange(function(kind) bobCalls[#bobCalls + 1] = kind end)

    local id, sent = alice.Core:CreateEvent(eventFields({ description = string.rep("long text ", 40) }))
    ok(id); eq(sent, true)
    flush()
    local bobEv = bob.Core:GetEvent(id)
    ok(bobEv, "Bob did not receive the event")
    eq(bobEv.leader, "Alice"); eq(bobEv.raidName, "Onyxia's Lair")
    eq(bobEv.contentHash, alice.Core:GetEvent(id).contentHash)
    eq(#bobCalls, 1)

    clients.Bob.env.CommuniRaid.Core:Signup(id, "TANK", "SIGNED_UP")
    flush()
    local roster = alice.Core:GetSignupsForEvent(id)
    eq(roster.roles.TANK.filled, 1); eq(roster.roles.TANK.players[1].player, "Bob")
    eq(aliceCalls[#aliceCalls], "Signup")
    eq(#aliceCalls, 2, "Alice: own create + Bob's signup, no echo duplicates")
end)

test("integration: Comm-level spoofed Signup (author != player) is dropped by Core", function()
    local clients, flush = newGuild({ "Alice", "Mallory" })
    local id = clients.Alice.Core:CreateEvent(eventFields())
    flush()
    -- Mallory broadcasts a Signup claiming to be Bob.
    clients.Mallory.env.CommuniRaid.Comm.Broadcast({
        recordType = "Signup", eventId = id, player = "Bob", role = "TANK", status = "SIGNED_UP",
    })
    flush()
    eq(clients.Alice.Core:GetSignupsForEvent(id).roles.TANK.filled, 0)
end)

test("integration: profile gossip between real Comm clients; spoofed profile is refused", function()
    local clients, flush = newGuild({ "Alice", "Bob", "Mallory" })
    local alice, bob = clients.Alice, clients.Bob
    local bobCalls = {}
    bob.Core:OnChange(function(kind, r) bobCalls[#bobCalls + 1] = kind .. ":" .. r.playerName end)

    local name, sent = alice.Core:PublishProfile({ class = "Paladin", role = "HEAL", itemLevel = 61 })
    eq(name, "Alice-Forever"); eq(sent, true)
    flush()
    local seen = bob.Core:GetProfile("Alice")
    ok(seen, "Bob did not receive Alice's profile")
    eq(seen.class, "Paladin"); eq(seen.itemLevel, 61)
    eq(seen.contentHash, alice.Core:GetProfile("Alice-Forever").contentHash)
    eq(#bobCalls, 1); eq(bobCalls[1], "PlayerProfile:Alice-Forever")

    -- Mallory tries to overwrite Alice's profile, both claiming to be Alice and honestly.
    local mComm = clients.Mallory.env.CommuniRaid.Comm
    local okSpoof = mComm.Broadcast({ recordType = "PlayerProfile", playerName = "Alice-Forever",
        authorName = "Mallory-Forever", class = "Rogue", spec = "", itemLevel = 1, role = "DPS",
        isMain = true, availabilityNote = "", lastSeen = NOW, timestamp = NOW + 999 })
    eq(okSpoof, false, "Comm let Mallory sign as someone else")
    flush()
    eq(bob.Core:GetProfile("Alice").class, "Paladin")

    alice.clock.now = NOW + 60
    assert(alice.Core:PublishProfile({ itemLevel = 63 }))
    flush()
    eq(bob.Core:GetProfile("Alice").itemLevel, 63); eq(bob.Core:GetProfile("Alice").class, "Paladin")
    eq(#bobCalls, 2)
end)

test("integration: progress gossip accumulates on peers; spoofed progress is refused", function()
    local clients, flush = newGuild({ "Alice", "Bob", "Mallory" })
    local alice, bob = clients.Alice, clients.Bob
    local bobCalls = {}
    bob.Core:OnChange(function(kind, r) bobCalls[#bobCalls + 1] = kind .. ":" .. r.player end)

    local weird = "C'Thun; the @Old% God"
    assert(alice.Core:ReportProgress("Molten Core", "Normal", "Lucifron"))
    flush()
    alice.clock.now = NOW + 60
    assert(alice.Core:ReportProgress("Molten Core", "Normal", weird))
    flush()
    local seen = bob.Core:GetProgress("Alice", "Molten Core", "Normal")
    ok(seen, "Bob did not receive Alice's progress")
    eq(bossList(seen), "C'Thun; the @Old% God,Lucifron")
    eq(seen.kills.Lucifron, NOW); eq(seen.kills[weird], NOW + 60)
    eq(#bobCalls, 2); eq(bobCalls[2], "RaidProgress:Alice-Forever")

    local okSpoof = clients.Mallory.env.CommuniRaid.Comm.Broadcast({ recordType = "RaidProgress",
        player = "Alice-Forever", authorName = "Mallory-Forever", raidName = "Molten Core",
        difficulty = "Normal", bossesKilled = "Ragnaros@" .. NOW, lastUpdated = NOW })
    eq(okSpoof, false, "Comm let Mallory sign as someone else")
    flush()
    eq(bossList(bob.Core:GetProgress("Alice", "Molten Core", "Normal")), "C'Thun; the @Old% God,Lucifron")

    assert(bob.Core:ReportProgress("Molten Core", "Normal", "Lucifron"))
    flush()
    eq(select(2, alice.Core:GetRecentKillers("Molten Core", "Normal", "Lucifron")), 2)
end)

test("integration: review gossip between real Comm clients; forged and off-roster reviews refused", function()
    local clients, flush = newGuild({ "Carol", "Alice", "Bob", "Mallory" })
    local alice, bob = clients.Alice, clients.Bob
    local id = clients.Carol.Core:CreateEvent(eventFields())
    flush()
    assert(alice.Core:Signup(id, "DPS", "SIGNED_UP"))
    assert(bob.Core:Signup(id, "TANK", "SIGNED_UP"))
    flush()
    local bobCalls = {}
    bob.Core:OnChange(function(kind, r) bobCalls[#bobCalls + 1] = kind .. ":" .. r.author end)

    local done, sent = alice.Core:SubmitReview("Bob", id, 5, "great tank")
    eq(done, true); eq(sent, true)
    flush()
    local seen = bob.Core:GetReviewsForPlayer("Bob")
    eq(#seen, 1, "Bob did not receive Alice's review")
    eq(seen[1].author, "Alice-Forever"); eq(seen[1].rating, 5); eq(seen[1].tag, "great tank")
    eq(seen[1].contentHash, alice.Core:GetReviewsForPlayer("Bob")[1].contentHash)
    eq(#bobCalls, 1); eq(bobCalls[1], "Review:Alice-Forever")
    eq(#clients.Carol.Core:GetReviewsForPlayer("Bob"), 1, "relayed to the leader too")

    -- Mallory is not on the roster: her own client refuses, and a hand-built
    -- broadcast passes Comm but every peer's Core drops it.
    eq(clients.Mallory.Core:SubmitReview("Bob", id, 1), nil)
    local mComm = clients.Mallory.env.CommuniRaid.Comm
    ok(mComm.Broadcast({ recordType = "Review", subject = "Bob-Forever", author = "Mallory-Forever",
        authorName = "Mallory-Forever", raidEventId = id, rating = 1, tag = "awful" }))
    flush()
    eq(#bob.Core:GetReviewsForPlayer("Bob"), 1)
    -- Signing as Alice without claiming authorName = Alice is refused by Comm itself.
    local okSpoof = mComm.Broadcast({ recordType = "Review", subject = "Bob-Forever", author = "Alice-Forever",
        authorName = "Mallory-Forever", raidEventId = id, rating = 1, tag = "" })
    eq(okSpoof, false, "Comm let Mallory sign as someone else")
    eq(#bobCalls, 1)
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
