-- CommuniRaid Core.lua
-- Addon lifecycle, SavedVariables schema/versioning + migration, and the
-- RaidEvent / Signup data layer. See DESIGN.md for data model.

CommuniRaid = CommuniRaid or {}
CommuniRaid.SCHEMA_VERSION = 1

local Core = {}
CommuniRaid.Core = Core

local VALID_ROLES = { TANK = true, HEAL = true, DPS = true }
local VALID_STATUSES = { SIGNED_UP = true, TENTATIVE = true, DECLINED = true }
local ROLE_SLOT_FIELD = { TANK = "tankSlots", HEAL = "healSlots", DPS = "dpsSlots" }
local MAX_SLOTS = 40

Core.ROLES = { "TANK", "HEAL", "DPS" }
Core.VALID_ROLES = VALID_ROLES
Core.VALID_STATUSES = VALID_STATUSES
Core.ROLE_SLOT_FIELD = ROLE_SLOT_FIELD
Core.MAX_SLOTS = MAX_SLOTS

local function log(msg)
    msg = "|cff33ff99CommuniRaid|r: " .. msg
    if DEFAULT_CHAT_FRAME then
        DEFAULT_CHAT_FRAME:AddMessage(msg)
    else
        print(msg)
    end
end

---------------------------------------------------------------------------
-- SavedVariables
--   CommuniRaidDB.events[eventId]           = RaidEvent
--   CommuniRaidDB.signups[eventId][player]  = Signup
---------------------------------------------------------------------------

local function db()
    CommuniRaidDB = CommuniRaidDB or { schemaVersion = CommuniRaid.SCHEMA_VERSION }
    local d = CommuniRaidDB
    d.profiles = d.profiles or {}
    d.events = d.events or {}
    d.signups = d.signups or {}
    d.progress = d.progress or {}
    d.reviews = d.reviews or {}
    return d
end

local function playerName()
    return UnitName("player")
end

local function isNonEmptyString(v)
    return type(v) == "string" and v ~= ""
end

local function isSlotCount(v)
    return type(v) == "number" and v >= 0 and v <= MAX_SLOTS and v == math.floor(v)
end

-- Transport fields set by Comm that vary per hop and should not be persisted.
local function storedCopy(record)
    local copy = {}
    for k, v in pairs(record) do
        copy[k] = v
    end
    copy.hopCount = nil
    return copy
end

---------------------------------------------------------------------------
-- Change notification
---------------------------------------------------------------------------

local subscribers = {}

-- callbackFn(kind, record) where kind is "RaidEvent" or "Signup".
function Core:OnChange(callbackFn)
    assert(type(callbackFn) == "function", "callbackFn must be a function")
    subscribers[#subscribers + 1] = callbackFn
end

local function notify(kind, record)
    for i = 1, #subscribers do
        local ok, err = pcall(subscribers[i], kind, record)
        if not ok then
            local onError = geterrorhandler and geterrorhandler() or print
            onError(err)
        end
    end
end

---------------------------------------------------------------------------
-- Last-write-wins (DESIGN.md section 3)
-- Newer timestamp wins. Equal timestamps fall back to comparing contentHash so
-- every client converges on the same record regardless of arrival order.
---------------------------------------------------------------------------

local function isNewer(incoming, existing)
    if not existing then
        return true
    end
    if incoming.timestamp ~= existing.timestamp then
        return incoming.timestamp > existing.timestamp
    end
    return (incoming.contentHash or "") > (existing.contentHash or "")
end

-- Timestamp for a record we are about to author. time() has one-second
-- resolution, so a quick second edit would tie with the first; bump past the
-- previous version so our own latest action always wins LWW.
local function nextTimestamp(existing)
    local now = time()
    if existing and type(existing.timestamp) == "number" and existing.timestamp >= now then
        return existing.timestamp + 1
    end
    return now
end

---------------------------------------------------------------------------
-- Validation (shared by local authoring and network receive)
---------------------------------------------------------------------------

local function validateEvent(r)
    if not isNonEmptyString(r.eventId) then return false, "missing eventId" end
    if not isNonEmptyString(r.raidName) then return false, "missing raidName" end
    if not isNonEmptyString(r.leader) then return false, "missing leader" end
    if type(r.startTime) ~= "number" then return false, "missing startTime" end
    if type(r.timestamp) ~= "number" then return false, "missing timestamp" end
    for _, role in ipairs(Core.ROLES) do
        if not isSlotCount(r[ROLE_SLOT_FIELD[role]]) then
            return false, "bad " .. ROLE_SLOT_FIELD[role]
        end
    end
    if r.difficulty ~= nil and type(r.difficulty) ~= "string" then return false, "bad difficulty" end
    if r.description ~= nil and type(r.description) ~= "string" then return false, "bad description" end
    if r.recurring ~= nil and type(r.recurring) ~= "boolean" then return false, "bad recurring" end
    -- eventIds are minted as leader.."-"..epoch.."-"..rand, so an id can only
    -- ever belong to the player named at its front.
    if r.eventId:sub(1, #r.leader + 1) ~= r.leader .. "-" then
        return false, "eventId does not belong to leader"
    end
    return true
end

local function validateSignup(r)
    if not isNonEmptyString(r.eventId) then return false, "missing eventId" end
    if not isNonEmptyString(r.player) then return false, "missing player" end
    if not VALID_ROLES[r.role] then return false, "invalid role " .. tostring(r.role) end
    if not VALID_STATUSES[r.status] then return false, "invalid status " .. tostring(r.status) end
    if type(r.timestamp) ~= "number" then return false, "missing timestamp" end
    return true
end

---------------------------------------------------------------------------
-- Store
---------------------------------------------------------------------------

-- Returns true if the store changed.
local function storeEvent(record)
    local events = db().events
    local existing = events[record.eventId]
    if existing and existing.leader ~= record.leader then
        return false
    end
    if not isNewer(record, existing) then
        return false
    end
    events[record.eventId] = storedCopy(record)
    return true
end

local function storeSignup(record)
    local signups = db().signups
    local forEvent = signups[record.eventId]
    if not forEvent then
        forEvent = {}
        signups[record.eventId] = forEvent
    end
    if not isNewer(record, forEvent[record.player]) then
        return false
    end
    forEvent[record.player] = storedCopy(record)
    return true
end

---------------------------------------------------------------------------
-- Network receive
---------------------------------------------------------------------------

local function onRaidEvent(record)
    -- Comm already enforces authorName == leader; checked again so Core does not
    -- depend on the gate's configuration.
    if record.authorName ~= record.leader then
        log("dropped RaidEvent: author is not the leader")
        return
    end
    local ok, reason = validateEvent(record)
    if not ok then
        log("dropped RaidEvent from " .. tostring(record.authorName) .. ": " .. reason)
        return
    end
    if storeEvent(record) then
        notify("RaidEvent", db().events[record.eventId])
    end
end

-- Signups for an eventId we have not heard of yet are kept: gossip order is not
-- guaranteed, and the roster appears once the RaidEvent itself arrives.
local function onSignup(record)
    local ok, reason = validateSignup(record)
    if not ok then
        log("dropped Signup from " .. tostring(record.authorName) .. ": " .. reason)
        return
    end
    if record.authorName ~= record.player then
        log("dropped Signup: author " .. tostring(record.authorName) .. " is not " .. record.player)
        return
    end
    if storeSignup(record) then
        notify("Signup", db().signups[record.eventId][record.player])
    end
end

Core._OnRaidEvent = onRaidEvent
Core._OnSignup = onSignup

---------------------------------------------------------------------------
-- Local authoring
---------------------------------------------------------------------------

-- Broadcasts a freshly stored record and remembers its contentHash for LWW
-- tie-breaks. Having no channel (solo, no guild) is not an error: the record is
-- still kept locally.
local function broadcast(stored)
    local out = {}
    for k, v in pairs(stored) do
        out[k] = v
    end
    out.contentHash = nil
    local sent, hashOrReason = CommuniRaid.Comm.Broadcast(out)
    if sent then
        stored.contentHash = hashOrReason
    end
    return sent, hashOrReason
end

-- fields: raidName, difficulty, startTime, tankSlots, healSlots, dpsSlots,
-- description, recurring. Any leader/eventId in fields is ignored: the current
-- player is always the leader of an event they create.
--
-- startTime is epoch seconds from this client's own clock. Clients only know
-- their own local time, so players in different timezones (or with a skewed
-- clock) will see the event at the time their clock maps it to; true
-- cross-timezone sync is a known limitation.
--
-- Returns eventId, sent, broadcastErr on success; nil, reason on invalid input.
function Core:CreateEvent(fields)
    fields = fields or {}
    local leader = playerName()
    if not isNonEmptyString(leader) then
        return nil, "player name unavailable"
    end
    local now = time()
    local record = {
        recordType = "RaidEvent",
        eventId = leader .. "-" .. now .. "-" .. math.random(1000, 9999),
        raidName = fields.raidName,
        difficulty = fields.difficulty or "",
        startTime = fields.startTime,
        leader = leader,
        authorName = leader,
        tankSlots = fields.tankSlots,
        healSlots = fields.healSlots,
        dpsSlots = fields.dpsSlots,
        description = fields.description or "",
        recurring = fields.recurring and true or false,
        timestamp = now,
    }
    local ok, reason = validateEvent(record)
    if not ok then
        return nil, reason
    end
    if not storeEvent(record) then
        return nil, "eventId collision"
    end
    local stored = db().events[record.eventId]
    local sent, err = broadcast(stored)
    notify("RaidEvent", stored)
    return record.eventId, sent, (not sent) and err or nil
end

-- Signs the current player up for eventId. Signing up (SIGNED_UP) for a role
-- whose slots are all taken is refused; TENTATIVE and DECLINED are always allowed.
-- Returns true, sent, broadcastErr on success; nil, reason otherwise.
function Core:Signup(eventId, role, status)
    local player = playerName()
    if not isNonEmptyString(player) then
        return nil, "player name unavailable"
    end
    if not VALID_ROLES[role] then
        return nil, "invalid role " .. tostring(role)
    end
    if not VALID_STATUSES[status] then
        return nil, "invalid status " .. tostring(status)
    end
    if not db().events[eventId] then
        return nil, "unknown event"
    end
    if status == "SIGNED_UP" and Core:IsRoleFull(eventId, role, player) then
        return nil, "role full"
    end

    local forEvent = db().signups[eventId]
    local record = {
        recordType = "Signup",
        eventId = eventId,
        player = player,
        authorName = player,
        role = role,
        status = status,
        timestamp = nextTimestamp(forEvent and forEvent[player]),
    }
    storeSignup(record)
    local stored = db().signups[eventId][player]
    local sent, err = broadcast(stored)
    notify("Signup", stored)
    return true, sent, (not sent) and err or nil
end

---------------------------------------------------------------------------
-- Queries
---------------------------------------------------------------------------

-- Local midnight of the day containing ts.
function Core:DayStart(ts)
    local t = date("*t", ts)
    return time({ year = t.year, month = t.month, day = t.day, hour = 0, min = 0, sec = 0 })
end

-- Local midnight of the day after the one starting at dayStart (DST-safe, so
-- not always dayStart + 86400).
function Core:NextDayStart(dayStart)
    local t = date("*t", dayStart)
    return time({ year = t.year, month = t.month, day = t.day + 1, hour = 0, min = 0, sec = 0 })
end

local function byStartTime(a, b)
    if a.startTime ~= b.startTime then
        return a.startTime < b.startTime
    end
    return a.eventId < b.eventId
end

function Core:GetEvent(eventId)
    return db().events[eventId]
end

-- Events starting in [epochDayStart, next local midnight), sorted by start.
function Core:GetEventsForDay(epochDayStart)
    local dayEnd = Core:NextDayStart(epochDayStart)
    local out = {}
    for _, ev in pairs(db().events) do
        if ev.startTime >= epochDayStart and ev.startTime < dayEnd then
            out[#out + 1] = ev
        end
    end
    table.sort(out, byStartTime)
    return out
end

-- Events that have not started yet, soonest first, at most limit (default all).
function Core:GetUpcomingEvents(limit)
    local now = time()
    local out = {}
    for _, ev in pairs(db().events) do
        if ev.startTime >= now then
            out[#out + 1] = ev
        end
    end
    table.sort(out, byStartTime)
    if limit then
        for i = #out, limit + 1, -1 do
            out[i] = nil
        end
    end
    return out
end

local function bySignupTime(a, b)
    if a.timestamp ~= b.timestamp then
        return a.timestamp < b.timestamp
    end
    return a.player < b.player
end

-- Roster for an event:
-- {
--   event = RaidEvent or nil (signups may arrive before their event),
--   roles = { TANK = { filled, total, full, players = {Signup...} }, HEAL = ..., DPS = ... },
--   tentative = {Signup...}, declined = {Signup...},
--   byPlayer = { [player] = Signup },
-- }
-- Only SIGNED_UP counts toward filled. filled can exceed total when concurrent
-- signups cross in gossip; full is filled >= total.
function Core:GetSignupsForEvent(eventId)
    local ev = db().events[eventId]
    local roster = { event = ev, roles = {}, tentative = {}, declined = {}, byPlayer = {} }
    for _, role in ipairs(Core.ROLES) do
        local total = ev and ev[ROLE_SLOT_FIELD[role]] or 0
        roster.roles[role] = { filled = 0, total = total, full = false, players = {} }
    end
    for player, s in pairs(db().signups[eventId] or {}) do
        roster.byPlayer[player] = s
        if s.status == "SIGNED_UP" then
            local players = roster.roles[s.role].players
            players[#players + 1] = s
        elseif s.status == "TENTATIVE" then
            roster.tentative[#roster.tentative + 1] = s
        else
            roster.declined[#roster.declined + 1] = s
        end
    end
    for _, role in ipairs(Core.ROLES) do
        local r = roster.roles[role]
        table.sort(r.players, bySignupTime)
        r.filled = #r.players
        r.full = r.filled >= r.total
    end
    table.sort(roster.tentative, bySignupTime)
    table.sort(roster.declined, bySignupTime)
    return roster
end

-- True if role has no free slot for player. A player already SIGNED_UP for
-- that role is not blocked by their own slot.
function Core:IsRoleFull(eventId, role, player)
    local roster = Core:GetSignupsForEvent(eventId)
    local r = roster.roles[role]
    local filled = r.filled
    local mine = player and roster.byPlayer[player]
    if mine and mine.status == "SIGNED_UP" and mine.role == role then
        filled = filled - 1
    end
    return filled >= r.total
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------

local handlersRegistered = false

-- Comm.lua loads after this file (see the TOC), so handlers are registered on
-- ADDON_LOADED, by which point every file of the addon has run.
local function registerHandlers()
    if handlersRegistered or not (CommuniRaid.Comm and CommuniRaid.Comm.RegisterHandler) then
        return
    end
    CommuniRaid.Comm.RegisterHandler("RaidEvent", onRaidEvent)
    CommuniRaid.Comm.RegisterHandler("Signup", onSignup)
    handlersRegistered = true
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:SetScript("OnEvent", function(self, event, addonName)
    if event == "ADDON_LOADED" and addonName == "CommuniRaid" then
        db()
        registerHandlers()
    end
end)
