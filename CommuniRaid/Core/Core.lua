-- CommuniRaid Core.lua
-- Addon lifecycle, SavedVariables schema/versioning + migration, and the
-- RaidEvent / Signup / PlayerProfile / RaidProgress data layer. See DESIGN.md for data model.

CommuniRaid = CommuniRaid or {}
CommuniRaid.SCHEMA_VERSION = 1

local Core = {}
CommuniRaid.Core = Core

local VALID_ROLES = { TANK = true, HEAL = true, DPS = true }
local VALID_STATUSES = { SIGNED_UP = true, TENTATIVE = true, DECLINED = true }
local ROLE_SLOT_FIELD = { TANK = "tankSlots", HEAL = "healSlots", DPS = "dpsSlots" }
local MAX_SLOTS = 40
-- PlayerProfile roles are a preference, so FLEX is allowed on top of the signup roles.
local VALID_PROFILE_ROLES = { TANK = true, HEAL = true, DPS = true, FLEX = true }
local MAX_NOTE_LEN = 100        -- availabilityNote, in bytes
local MAX_PROFILE_TEXT_LEN = 32 -- class, spec
local MAX_ITEM_LEVEL = 1000
local MAX_RAID_NAME_LEN = 64    -- RaidProgress raidName, in bytes
local MAX_DIFFICULTY_LEN = 32
local MAX_BOSS_NAME_LEN = 64
local MAX_BOSSES = 40           -- bosses per (player, raid, difficulty)
local MAX_CLOCK_SKEW = 300      -- kills this far in the future still count as recent
local RECENT_KILL_WINDOW = 7 * 86400 -- roughly one raid lockout

Core.ROLES = { "TANK", "HEAL", "DPS" }
Core.VALID_ROLES = VALID_ROLES
Core.VALID_STATUSES = VALID_STATUSES
Core.ROLE_SLOT_FIELD = ROLE_SLOT_FIELD
Core.MAX_SLOTS = MAX_SLOTS
Core.PROFILE_ROLES = { "TANK", "HEAL", "DPS", "FLEX" }
Core.VALID_PROFILE_ROLES = VALID_PROFILE_ROLES
Core.MAX_NOTE_LEN = MAX_NOTE_LEN
Core.MAX_PROFILE_TEXT_LEN = MAX_PROFILE_TEXT_LEN
Core.MAX_ITEM_LEVEL = MAX_ITEM_LEVEL
Core.MAX_RAID_NAME_LEN = MAX_RAID_NAME_LEN
Core.MAX_DIFFICULTY_LEN = MAX_DIFFICULTY_LEN
Core.MAX_BOSS_NAME_LEN = MAX_BOSS_NAME_LEN
Core.MAX_BOSSES = MAX_BOSSES
Core.MAX_CLOCK_SKEW = MAX_CLOCK_SKEW
Core.RECENT_KILL_WINDOW = RECENT_KILL_WINDOW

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
--   CommuniRaidDB.profiles["name-realm"]    = PlayerProfile
--   CommuniRaidDB.progress["name-realm"][raidName][difficulty] = RaidProgress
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

-- Our realm the way it appears in "name-realm" sender names (no spaces).
local function localRealm()
    local realm = GetRealmName and GetRealmName()
    if not isNonEmptyString(realm) then
        return nil
    end
    return (realm:gsub("%s", ""))
end

-- "name-realm" key for the current player's PlayerProfile. UnitName("player")
-- normally returns the short name, so the realm is appended; if the realm is
-- unknown the short name is used as-is.
local function playerFullName()
    local name, realm = UnitName("player")
    if not isNonEmptyString(name) or name:find("-", 1, true) then
        return name
    end
    realm = isNonEmptyString(realm) and (realm:gsub("%s", "")) or localRealm()
    if not realm then
        return name
    end
    return name .. "-" .. realm
end

-- Cut s to at most maxLen bytes without leaving half a UTF-8 character.
local function clampText(s, maxLen)
    if #s <= maxLen then
        return s
    end
    s = s:sub(1, maxLen)
    local lead = s:find("[\192-\255][\128-\191]*$")
    if lead then
        local b = s:byte(lead)
        local need = b >= 240 and 4 or b >= 224 and 3 or 2
        if #s - lead + 1 < need then
            s = s:sub(1, lead - 1)
        end
    end
    return s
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

-- callbackFn(kind, record) where kind is "RaidEvent", "Signup", "PlayerProfile"
-- or "RaidProgress".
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

local function isShortString(v, maxLen)
    return type(v) == "string" and #v <= maxLen
end

local function validateProfile(r)
    if not isNonEmptyString(r.playerName) then return false, "missing playerName" end
    if not isShortString(r.class, MAX_PROFILE_TEXT_LEN) then return false, "bad class" end
    if not isShortString(r.spec, MAX_PROFILE_TEXT_LEN) then return false, "bad spec" end
    local il = r.itemLevel
    if type(il) ~= "number" or il < 0 or il > MAX_ITEM_LEVEL or il ~= math.floor(il) then
        return false, "bad itemLevel"
    end
    if not VALID_PROFILE_ROLES[r.role] then return false, "invalid role " .. tostring(r.role) end
    if type(r.isMain) ~= "boolean" then return false, "bad isMain" end
    if not isShortString(r.availabilityNote, MAX_NOTE_LEN) then return false, "bad availabilityNote" end
    if type(r.lastSeen) ~= "number" then return false, "missing lastSeen" end
    if type(r.timestamp) ~= "number" then return false, "missing timestamp" end
    return true
end

---------------------------------------------------------------------------
-- RaidProgress bossesKilled encoding
-- Comm's serializer only carries flat string/number/boolean fields, so the
-- kill list travels as one string field:
--   bossesKilled := entry ( ";" entry )*      entry := bossName "@" killedAt
-- sorted by boss name so the same kills always encode to the same bytes.
-- "%", ";" and "@" inside a boss name are written as "%XX" (hex). Comm then
-- applies its own escaping on top, so the wire protocol itself is unchanged.
-- killedAt is per boss (not just the record's lastUpdated) so a kill from last
-- month is not counted as recent just because another boss was added today.
---------------------------------------------------------------------------

local function isBossName(v)
    return isNonEmptyString(v) and #v <= MAX_BOSS_NAME_LEN
end

local function isKillTime(v)
    return type(v) == "number" and v >= 0 and v == math.floor(v)
end

local function escapeBoss(name)
    return (name:gsub("[%%;@]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function unescapeBoss(s)
    if s:gsub("%%%x%x", ""):find("%", 1, true) then
        return nil -- stray escape char: malformed
    end
    return (s:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

-- kills = { [bossName] = killedAt } -> bossesKilled string.
local function encodeKills(kills)
    local names = {}
    for name in pairs(kills) do
        names[#names + 1] = name
    end
    table.sort(names)
    local parts = {}
    for i, name in ipairs(names) do
        parts[i] = escapeBoss(name) .. "@" .. string.format("%d", kills[name])
    end
    return table.concat(parts, ";")
end

-- bossesKilled string -> kills table, or nil + reason. Never raises.
local function decodeKills(s)
    if type(s) ~= "string" or s == "" then
        return nil, "missing bossesKilled"
    end
    local kills, count = {}, 0
    for entry in (s .. ";"):gmatch("([^;]*);") do
        local rawName, t = entry:match("^([^@]+)@(%d+)$")
        local name = rawName and unescapeBoss(rawName)
        if not name or kills[name] ~= nil then
            return nil, "malformed bossesKilled"
        end
        kills[name] = tonumber(t)
        count = count + 1
        if count > MAX_BOSSES then
            return nil, "too many bosses"
        end
    end
    return kills
end

-- Validates a RaidProgress in its stored shape (kills table, not the string).
local function validateProgress(r)
    if not isNonEmptyString(r.player) then return false, "missing player" end
    if not (isNonEmptyString(r.raidName) and #r.raidName <= MAX_RAID_NAME_LEN) then
        return false, "bad raidName"
    end
    if not (isNonEmptyString(r.difficulty) and #r.difficulty <= MAX_DIFFICULTY_LEN) then
        return false, "bad difficulty"
    end
    if type(r.kills) ~= "table" then return false, "missing bossesKilled" end
    local count = 0
    for name, t in pairs(r.kills) do
        if not isBossName(name) then return false, "bad boss name" end
        if not isKillTime(t) then return false, "bad kill time for " .. name end
        count = count + 1
    end
    if count == 0 then return false, "no bosses" end
    if count > MAX_BOSSES then return false, "too many bosses" end
    if type(r.lastUpdated) ~= "number" then return false, "missing lastUpdated" end
    if type(r.timestamp) ~= "number" then return false, "missing timestamp" end
    return true
end

-- Flat wire record for Comm.Broadcast. contentHash is left to Comm.
local function progressWire(stored)
    return {
        recordType = "RaidProgress",
        player = stored.player,
        authorName = stored.authorName,
        raidName = stored.raidName,
        difficulty = stored.difficulty,
        bossesKilled = encodeKills(stored.kills),
        lastUpdated = stored.lastUpdated,
        timestamp = stored.timestamp,
    }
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

local function storeProfile(record)
    local profiles = db().profiles
    if not isNewer(record, profiles[record.playerName]) then
        return false
    end
    profiles[record.playerName] = storedCopy(record)
    return true
end

local function countKeys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

-- RaidProgress is merged additively rather than last-write-wins: the stored
-- kill list is the union of every version heard, and for a boss present in
-- both the later killedAt wins. Union + max gives the same result in any
-- arrival order, so all clients converge. Kills are never removed (a player
-- cannot un-report a boss); bosses past MAX_BOSSES are not added.
-- record must already be validated and carry a kills table.
-- Returns true if the store changed.
local function storeProgress(record)
    local progress = db().progress
    local byRaid = progress[record.player] and progress[record.player][record.raidName]
    local existing = byRaid and byRaid[record.difficulty]
    if not existing then
        local copy = storedCopy(record)
        copy.kills = {}
        for name, t in pairs(record.kills) do copy.kills[name] = t end
        copy.bossesKilled = nil
        copy.contentHash = nil -- a merged record has no single wire hash
        progress[record.player] = progress[record.player] or {}
        progress[record.player][record.raidName] = progress[record.player][record.raidName] or {}
        progress[record.player][record.raidName][record.difficulty] = copy
        return true
    end

    local changed = false
    local count = countKeys(existing.kills)
    for name, t in pairs(record.kills) do
        local mine = existing.kills[name]
        if mine == nil and count < MAX_BOSSES then
            existing.kills[name] = t
            count = count + 1
            changed = true
        elseif mine ~= nil and t > mine then
            existing.kills[name] = t
            changed = true
        end
    end
    if record.lastUpdated > existing.lastUpdated then
        existing.lastUpdated = record.lastUpdated
        changed = true
    end
    existing.timestamp = existing.lastUpdated
    return changed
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

-- Profiles are self-published only (DESIGN.md section 2): the author must be
-- the player the profile describes. Comm checks this too.
local function onPlayerProfile(record)
    if record.authorName ~= record.playerName then
        log("dropped PlayerProfile: author " .. tostring(record.authorName)
            .. " is not " .. tostring(record.playerName))
        return
    end
    local ok, reason = validateProfile(record)
    if not ok then
        log("dropped PlayerProfile from " .. tostring(record.authorName) .. ": " .. reason)
        return
    end
    if storeProfile(record) then
        notify("PlayerProfile", db().profiles[record.playerName])
    end
end

-- Progress is self-reported (DESIGN.md section 2): the author must be the
-- player whose kills it lists. Comm checks this too. Nothing here proves the
-- kills happened; see Core:GetRecentKillers for the only supporting signal.
local function onRaidProgress(record)
    if record.authorName ~= record.player then
        log("dropped RaidProgress: author " .. tostring(record.authorName)
            .. " is not " .. tostring(record.player))
        return
    end
    local kills, reason = decodeKills(record.bossesKilled)
    if not kills then
        log("dropped RaidProgress from " .. tostring(record.authorName) .. ": " .. reason)
        return
    end
    record.kills = kills
    record.bossesKilled = nil
    local ok
    ok, reason = validateProgress(record)
    if not ok then
        log("dropped RaidProgress from " .. tostring(record.authorName) .. ": " .. reason)
        return
    end
    if storeProgress(record) then
        notify("RaidProgress", db().progress[record.player][record.raidName][record.difficulty])
    end
end

Core._OnRaidEvent = onRaidEvent
Core._OnSignup = onSignup
Core._OnPlayerProfile = onPlayerProfile
Core._OnRaidProgress = onRaidProgress
Core._EncodeKills = encodeKills
Core._DecodeKills = decodeKills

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

-- Profile field sanitisers: return the cleaned value, or nil to keep the value
-- already on file. Bad input is ignored or clamped, never an error.
local function profileText(maxLen)
    return function(v)
        if type(v) ~= "string" then return nil end
        return clampText(v, maxLen)
    end
end

local PROFILE_FIELDS = {
    { key = "class", default = "", clean = profileText(MAX_PROFILE_TEXT_LEN) },
    { key = "spec", default = "", clean = profileText(MAX_PROFILE_TEXT_LEN) },
    { key = "itemLevel", default = 0, clean = function(v)
        if type(v) ~= "number" or v ~= v then return nil end
        return math.max(0, math.min(MAX_ITEM_LEVEL, math.floor(v)))
    end },
    { key = "role", default = "FLEX", clean = function(v)
        return VALID_PROFILE_ROLES[v] and v or nil
    end },
    { key = "isMain", default = true, clean = function(v)
        if type(v) ~= "boolean" then return nil end
        return v
    end },
    { key = "availabilityNote", default = "", clean = profileText(MAX_NOTE_LEN) },
}

-- Creates or updates the current player's own PlayerProfile, stores it and
-- broadcasts it. fields: class, spec, itemLevel, role, isMain, availabilityNote.
-- Missing or invalid values keep what is already on file (or a default),
-- over-long text is truncated and itemLevel is clamped to 0..MAX_ITEM_LEVEL.
-- Any playerName in fields is ignored: you can only publish your own profile.
-- Returns playerName, sent, broadcastErr; nil, reason if no player name.
function Core:PublishProfile(fields)
    fields = fields or {}
    local name = playerFullName()
    if not isNonEmptyString(name) then
        return nil, "player name unavailable"
    end
    local existing = db().profiles[name]
    local record = {
        recordType = "PlayerProfile",
        playerName = name,
        authorName = name,
        lastSeen = time(),
        timestamp = nextTimestamp(existing),
    }
    for _, f in ipairs(PROFILE_FIELDS) do
        local v = f.clean(fields[f.key])
        if v == nil and existing then v = existing[f.key] end
        if v == nil then v = f.default end
        record[f.key] = v
    end
    local ok, reason = validateProfile(record)
    if not ok then
        return nil, reason
    end
    storeProfile(record)
    local stored = db().profiles[name]
    local sent, err = broadcast(stored)
    notify("PlayerProfile", stored)
    return name, sent, (not sent) and err or nil
end

-- Self-reports one boss kill for the current player in (raidName, difficulty).
-- The kill is added to whatever progress is already on file for that raid and
-- difficulty (never replacing the list), then the full merged record is stored
-- and broadcast. Reporting a boss again moves its killedAt to now (a kill in a
-- new lockout). Strings must be non-empty and within MAX_RAID_NAME_LEN /
-- MAX_DIFFICULTY_LEN / MAX_BOSS_NAME_LEN bytes; at most MAX_BOSSES per raid.
-- Returns playerName, sent, broadcastErr; nil, reason on invalid input.
function Core:ReportProgress(raidName, difficulty, bossName)
    local name = playerFullName()
    if not isNonEmptyString(name) then
        return nil, "player name unavailable"
    end
    if not (isNonEmptyString(raidName) and #raidName <= MAX_RAID_NAME_LEN) then
        return nil, "raid name must be 1-" .. MAX_RAID_NAME_LEN .. " characters"
    end
    if not (isNonEmptyString(difficulty) and #difficulty <= MAX_DIFFICULTY_LEN) then
        return nil, "difficulty must be 1-" .. MAX_DIFFICULTY_LEN .. " characters"
    end
    if not isBossName(bossName) then
        return nil, "boss name must be 1-" .. MAX_BOSS_NAME_LEN .. " characters"
    end
    local existing = Core:GetProgress(name, raidName, difficulty)
    if existing and existing.kills[bossName] == nil and countKeys(existing.kills) >= MAX_BOSSES then
        return nil, "at most " .. MAX_BOSSES .. " bosses per raid"
    end

    local now = time()
    local record = {
        recordType = "RaidProgress",
        player = name,
        authorName = name,
        raidName = raidName,
        difficulty = difficulty,
        kills = { [bossName] = now },
        lastUpdated = now,
        timestamp = now,
    }
    storeProgress(record)
    local stored = db().progress[name][raidName][difficulty]
    local sent, err = CommuniRaid.Comm.Broadcast(progressWire(stored))
    notify("RaidProgress", stored)
    return name, sent, (not sent) and err or nil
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

function Core:GetPlayerFullName()
    return playerFullName()
end

-- map[name], where a name without a realm (as stored on Signups) is also
-- looked up as "name-<our realm>".
local function lookupByName(map, name)
    if not isNonEmptyString(name) then
        return nil
    end
    if map[name] then
        return map[name]
    end
    local realm = not name:find("-", 1, true) and localRealm()
    return realm and map[name .. "-" .. realm] or nil
end

-- Cached PlayerProfile, or nil if we have never heard one. A name without a
-- realm (as stored on Signups) is looked up on our own realm.
function Core:GetProfile(name)
    return lookupByName(db().profiles, name)
end

-- RaidProgress records carry:
--   player, raidName, difficulty,
--   kills = { [bossName] = killedAt }  -- the deduplicated boss set
--   lastUpdated
-- Everything in them is self-reported by `player` and unverified.

-- RaidProgress for (playerName, raidName, difficulty), or nil if none heard.
-- Short names resolve on our own realm, as in GetProfile.
function Core:GetProgress(playerName, raidName, difficulty)
    local byRaid = lookupByName(db().progress, playerName)
    local byDifficulty = byRaid and byRaid[raidName]
    return byDifficulty and byDifficulty[difficulty] or nil
end

local function byRaidThenDifficulty(a, b)
    if a.raidName ~= b.raidName then
        return a.raidName < b.raidName
    end
    if a.difficulty ~= b.difficulty then
        return a.difficulty < b.difficulty
    end
    return a.player < b.player
end

-- Every RaidProgress known for playerName, sorted by raid then difficulty.
function Core:GetProgressForPlayer(playerName)
    local out = {}
    for _, byDifficulty in pairs(lookupByName(db().progress, playerName) or {}) do
        for _, rec in pairs(byDifficulty) do
            out[#out + 1] = rec
        end
    end
    table.sort(out, byRaidThenDifficulty)
    return out
end

-- Every RaidProgress known for anyone, sorted by raid, difficulty, player.
function Core:GetAllProgress()
    local out = {}
    for _, byRaid in pairs(db().progress) do
        for _, byDifficulty in pairs(byRaid) do
            for _, rec in pairs(byDifficulty) do
                out[#out + 1] = rec
            end
        end
    end
    table.sort(out, byRaidThenDifficulty)
    return out
end

-- Distinct players who self-reported killing bossName in (raidName,
-- difficulty) with a killedAt in [now - withinSeconds, now + MAX_CLOCK_SKEW].
-- withinSeconds defaults to RECENT_KILL_WINDOW (about one lockout week).
-- Returns a sorted list of player names and its length.
--
-- LIMITATION: this is weak supporting context, not verification. RaidProgress
-- has no witness field, so all it shows is "other people also say they killed
-- this boss recently", not "someone saw this player kill it". A stronger check
-- would need a per-kill witness record (e.g. raid members co-signing a kill),
-- which the data model does not have. The UI must keep labelling progress as
-- self-reported and unverified and show this count only as separate context.
function Core:GetRecentKillers(raidName, difficulty, bossName, withinSeconds)
    local now = time()
    local from = now - (withinSeconds or RECENT_KILL_WINDOW)
    local to = now + MAX_CLOCK_SKEW
    local out = {}
    for player, byRaid in pairs(db().progress) do
        local rec = byRaid[raidName] and byRaid[raidName][difficulty]
        local t = rec and rec.kills[bossName]
        if t and t >= from and t <= to then
            out[#out + 1] = player
        end
    end
    table.sort(out)
    return out, #out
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
    CommuniRaid.Comm.RegisterHandler("PlayerProfile", onPlayerProfile)
    CommuniRaid.Comm.RegisterHandler("RaidProgress", onRaidProgress)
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
