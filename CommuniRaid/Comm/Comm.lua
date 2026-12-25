-- CommuniRaid Comm.lua
-- Addon-message gossip + relay layer (Wuber-style). See DESIGN.md section 3.
--
-- Pipeline:
--   Broadcast(record) -> stamp required fields + contentHash -> Serialize
--     -> split into <=255 byte chunks "msgId:index:total:payload" -> SendAddonMessage
--   CHAT_MSG_ADDON -> reassemble by (sender, msgId) with TTL -> Deserialize
--     -> validation gate -> dedup by contentHash -> relay (hopCount+1) -> handlers
--
-- Pure Lua, no libraries and no `bit` dependency, so the same file runs inside
-- the WoW client and under the standalone lua5.1 test harness (tests/).

CommuniRaid = CommuniRaid or {}
local Comm = {}
CommuniRaid.Comm = Comm

local PREFIX = "CRAID"
local ADDON_NAME = "CommuniRaid"

local MAX_MESSAGE_BYTES = 255   -- hard cap on a single addon message
local CHUNK_PAYLOAD_BYTES = 240 -- leaves room for the "msgId:idx:total:" header
local MAX_CHUNKS = 64           -- records larger than ~15 KB are refused both ways
local REASSEMBLY_TTL = 30       -- seconds before an incomplete chunk set is dropped
local MAX_HOPS = 5              -- records at this hopCount are accepted but not relayed
local SEEN_CAP = 500            -- recently-seen contentHash entries kept for dedup

local FORMAT_TAG = "CR1"        -- serializer format version, first field of every payload

-- Fields excluded from contentHash: the hash itself, and hopCount which changes per relay.
local UNHASHED_FIELDS = { contentHash = true, hopCount = true }

---------------------------------------------------------------------------
-- Serializer
--   payload := FORMAT_TAG ( "^" key "=" typecode value )*
--   typecode: s = string, n = number, T = true, F = false
-- Keys are emitted in sorted order so the same record always serializes to the
-- same bytes (required for contentHash). Control chars, "~", "^", "=", "|" and
-- DEL are escaped as "~XX" (hex), so payloads never contain NUL or chat escapes.
---------------------------------------------------------------------------

local function escape(s)
    return (s:gsub("[%c~^=|\127]", function(c)
        return string.format("~%02X", c:byte())
    end))
end

local function unescape(s)
    if s:gsub("~%x%x", ""):find("~", 1, true) then
        return nil -- stray escape char: malformed
    end
    return (s:gsub("~(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local function encodeNumber(n)
    if n ~= n or n == math.huge or n == -math.huge then
        return nil
    end
    if n == math.floor(n) and math.abs(n) < 2^53 then
        return string.format("%d", n)
    end
    return string.format("%.17g", n)
end

local function serialize(record, skip)
    local keys = {}
    for k, v in pairs(record) do
        if type(k) ~= "string" then
            return nil, "non-string key"
        end
        if not (skip and skip[k]) then
            local tv = type(v)
            if tv ~= "string" and tv ~= "number" and tv ~= "boolean" then
                return nil, "unsupported value type for '" .. k .. "': " .. tv
            end
            keys[#keys + 1] = k
        end
    end
    table.sort(keys)

    local parts = { FORMAT_TAG }
    for i = 1, #keys do
        local k = keys[i]
        local v = record[k]
        local encoded
        if type(v) == "string" then
            encoded = "s" .. escape(v)
        elseif type(v) == "number" then
            local num = encodeNumber(v)
            if not num then
                return nil, "non-finite number for '" .. k .. "'"
            end
            encoded = "n" .. num
        else
            encoded = v and "T" or "F"
        end
        parts[#parts + 1] = escape(k) .. "=" .. encoded
    end
    return table.concat(parts, "^")
end

-- Returns a record table, or nil + reason. Never raises on malformed input.
local function deserialize(payload)
    if type(payload) ~= "string" then
        return nil, "not a string"
    end
    local fields = {}
    for field in (payload .. "^"):gmatch("([^^]*)%^") do
        fields[#fields + 1] = field
    end
    if fields[1] ~= FORMAT_TAG then
        return nil, "unknown format"
    end

    local record = {}
    for i = 2, #fields do
        local rawKey, code, rawValue = fields[i]:match("^([^=]+)=(.)(.*)$")
        if not rawKey then
            return nil, "malformed field"
        end
        local key = unescape(rawKey)
        if not key or record[key] ~= nil then
            return nil, "bad or duplicate key"
        end
        local value
        if code == "s" then
            value = unescape(rawValue)
        elseif code == "n" then
            value = tonumber(rawValue)
        elseif code == "T" and rawValue == "" then
            value = true
        elseif code == "F" and rawValue == "" then
            value = false
        end
        if value == nil then
            return nil, "bad value for '" .. key .. "'"
        end
        record[key] = value
    end
    return record
end

---------------------------------------------------------------------------
-- Content hash
-- Two independent 32-bit polynomial hashes (plain arithmetic, exact in doubles).
-- This is a dedup key, not a cryptographic signature.
---------------------------------------------------------------------------

local function hashString(s)
    local h1, h2 = 5381, 2166136261
    for i = 1, #s do
        local b = s:byte(i)
        h1 = (h1 * 257 + b) % 4294967296
        h2 = (h2 * 65599 + b) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

local function computeContentHash(record)
    local body, err = serialize(record, UNHASHED_FIELDS)
    if not body then
        return nil, err
    end
    return hashString(body)
end

---------------------------------------------------------------------------
-- Validation gate (DESIGN.md section 3)
---------------------------------------------------------------------------

local function isNonEmptyString(v)
    return type(v) == "string" and v ~= ""
end

-- Per-recordType signer checks. Each returns true or false + reason.
-- These are stateless. The Review checks that need stored data (known event,
-- author on its roster, one per (author, subject, eventId), per-author rate
-- limit) live in Core, so a client that lacks the roster still relays a review
-- for peers that have it.
-- TODO later phases:
--   Signup: authorName must equal the signing player, and eventId must reference a known RaidEvent.
local signerRules = {
    RaidEvent = function(record)
        if record.authorName ~= record.leader then
            return false, "RaidEvent author is not the leader"
        end
        return true
    end,
    PlayerProfile = function(record)
        if record.authorName ~= record.playerName then
            return false, "PlayerProfile author is not the player"
        end
        return true
    end,
    RaidProgress = function(record)
        if record.authorName ~= record.player then
            return false, "RaidProgress author is not the player"
        end
        return true
    end,
    Review = function(record)
        if record.authorName ~= record.author then
            return false, "Review author is not the signer"
        end
        if record.author == record.subject then
            return false, "Review of oneself"
        end
        return true
    end,
}

local function validateRecord(record)
    if not isNonEmptyString(record.recordType) then
        return false, "missing recordType"
    end
    if type(record.schemaVersion) ~= "number" then
        return false, "missing schemaVersion"
    end
    if not isNonEmptyString(record.authorName) then
        return false, "missing authorName"
    end
    if type(record.timestamp) ~= "number" then
        return false, "missing timestamp"
    end
    if type(record.hopCount) ~= "number" or record.hopCount < 0 or record.hopCount > MAX_HOPS then
        return false, "bad hopCount"
    end
    if not isNonEmptyString(record.contentHash) or record.contentHash ~= computeContentHash(record) then
        return false, "contentHash mismatch"
    end
    local rule = signerRules[record.recordType]
    if rule then
        return rule(record)
    end
    return true
end

---------------------------------------------------------------------------
-- Dedup: bounded FIFO set of recently seen content hashes
---------------------------------------------------------------------------

local seenSet = {}
local seenRing = {}
local seenNext = 1

local function hasSeen(hash)
    return seenSet[hash] ~= nil
end

local function markSeen(hash)
    if seenSet[hash] then
        return
    end
    local evicted = seenRing[seenNext]
    if evicted then
        seenSet[evicted] = nil
    end
    seenRing[seenNext] = hash
    seenSet[hash] = true
    seenNext = seenNext % SEEN_CAP + 1
end

---------------------------------------------------------------------------
-- Channel selection
---------------------------------------------------------------------------

-- Returns the distribution channel to broadcast on, or nil when there is nobody
-- to talk to (we still listen). Raid is checked before party because
-- IsInGroup() is also true in a raid and "PARTY" would only reach our subgroup.
local function selectChannel()
    if IsInGuild and IsInGuild() then
        return "GUILD"
    end
    if IsInRaid and IsInRaid() then
        return "RAID"
    end
    if IsInGroup and IsInGroup() then
        return "PARTY"
    end
    return nil
end

---------------------------------------------------------------------------
-- Chunking + sending
---------------------------------------------------------------------------

local messageCounter = 0
local messageSalt = math.random(0, 2147483646)

local function nextMessageId()
    messageCounter = messageCounter + 1
    return string.format("%x", (messageSalt + messageCounter) % 4294967296)
end

local function splitPayload(payload)
    local chunks = {}
    for i = 1, #payload, CHUNK_PAYLOAD_BYTES do
        chunks[#chunks + 1] = payload:sub(i, i + CHUNK_PAYLOAD_BYTES - 1)
    end
    if #chunks == 0 then
        chunks[1] = ""
    end
    return chunks
end

local function sendPayload(payload)
    local channel = selectChannel()
    if not channel then
        return false, "no channel"
    end
    local chunks = splitPayload(payload)
    if #chunks > MAX_CHUNKS then
        return false, "record too large"
    end
    local id = nextMessageId()
    for i = 1, #chunks do
        local message = id .. ":" .. i .. ":" .. #chunks .. ":" .. chunks[i]
        assert(#message <= MAX_MESSAGE_BYTES, "chunk exceeds addon message limit")
        C_ChatInfo.SendAddonMessage(PREFIX, message, channel)
    end
    return true
end

---------------------------------------------------------------------------
-- Handlers
---------------------------------------------------------------------------

local handlers = {}

local function copyRecord(record)
    local copy = {}
    for k, v in pairs(record) do
        copy[k] = v
    end
    return copy
end

local function dispatch(record, sender)
    local list = handlers[record.recordType]
    if not list then
        return
    end
    for i = 1, #list do
        local ok, err = pcall(list[i], copyRecord(record), sender)
        if not ok then
            local onError = geterrorhandler and geterrorhandler() or print
            onError(err)
        end
    end
end

---------------------------------------------------------------------------
-- Receive path
---------------------------------------------------------------------------

local function processRecord(payload, sender)
    local record = deserialize(payload)
    if not record then
        return
    end
    if not validateRecord(record) then
        return -- drop, never relay
    end
    if hasSeen(record.contentHash) then
        return
    end
    markSeen(record.contentHash)

    if record.hopCount < MAX_HOPS then
        local relayed = copyRecord(record)
        relayed.hopCount = record.hopCount + 1
        local relayPayload = serialize(relayed)
        if relayPayload then
            sendPayload(relayPayload)
        end
    end

    dispatch(record, sender)
end

-- pending[sender .. "\31" .. msgId] = { total = n, received = k, parts = {} }
local pending = {}

local function onChunk(message, sender)
    local id, index, total, data = message:match("^(%x+):(%d+):(%d+):(.*)$")
    if not id then
        return
    end
    index, total = tonumber(index), tonumber(total)
    if total < 1 or total > MAX_CHUNKS or index < 1 or index > total then
        return
    end

    if total == 1 then
        processRecord(data, sender)
        return
    end

    local key = sender .. "\31" .. id
    local entry = pending[key]
    if not entry then
        entry = { total = total, received = 0, parts = {} }
        pending[key] = entry
        C_Timer.After(REASSEMBLY_TTL, function()
            if pending[key] == entry then
                pending[key] = nil
            end
        end)
    elseif entry.total ~= total then
        pending[key] = nil -- inconsistent header: discard the whole set
        return
    end

    if entry.parts[index] == nil then
        entry.parts[index] = data
        entry.received = entry.received + 1
    end
    if entry.received == entry.total then
        pending[key] = nil
        processRecord(table.concat(entry.parts), sender)
    end
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

-- Broadcast a new, locally-authored record. Missing authorName/timestamp/
-- schemaVersion are filled in; hopCount and contentHash are always set here.
-- Returns true, contentHash on send; false, reason otherwise.
function Comm.Broadcast(record)
    if type(record) ~= "table" then
        return false, "record must be a table"
    end
    local out = copyRecord(record)
    out.authorName = out.authorName or (UnitName and UnitName("player"))
    out.timestamp = out.timestamp or time()
    out.schemaVersion = out.schemaVersion or CommuniRaid.SCHEMA_VERSION or 1
    out.hopCount = 0
    out.contentHash = nil

    local hash, err = computeContentHash(out)
    if not hash then
        return false, err
    end
    out.contentHash = hash

    local ok, reason = validateRecord(out)
    if not ok then
        return false, reason
    end
    markSeen(hash) -- our own echo / relays of it are dropped as duplicates

    local sent, sendErr = sendPayload(serialize(out))
    if not sent then
        return false, sendErr
    end
    return true, hash
end

-- Subscribe to accepted records of one recordType. callbackFn(record, sender)
-- receives a copy of the record; errors in callbacks are isolated.
function Comm.RegisterHandler(recordType, callbackFn)
    assert(isNonEmptyString(recordType), "recordType must be a non-empty string")
    assert(type(callbackFn) == "function", "callbackFn must be a function")
    handlers[recordType] = handlers[recordType] or {}
    table.insert(handlers[recordType], callbackFn)
end

Comm.PREFIX = PREFIX
Comm.SelectChannel = selectChannel

-- Internals exposed for the standalone test harness only.
Comm._internal = {
    Serialize = serialize,
    Deserialize = deserialize,
    ComputeContentHash = computeContentHash,
    ValidateRecord = validateRecord,
    HasSeen = hasSeen,
    pending = pending,
    MAX_HOPS = MAX_HOPS,
    SEEN_CAP = SEEN_CAP,
    REASSEMBLY_TTL = REASSEMBLY_TTL,
    CHUNK_PAYLOAD_BYTES = CHUNK_PAYLOAD_BYTES,
}

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local prefixRegistered = false

local function registerPrefix()
    if prefixRegistered then
        return
    end
    if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
        prefixRegistered = C_ChatInfo.RegisterAddonMessagePrefix(PREFIX) ~= false
    elseif RegisterAddonMessagePrefix then
        prefixRegistered = RegisterAddonMessagePrefix(PREFIX) ~= false
    end
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")
frame:RegisterEvent("CHAT_MSG_ADDON")
frame:SetScript("OnEvent", function(self, event, ...)
    if event == "CHAT_MSG_ADDON" then
        local prefix, message, _, sender = ...
        if prefix == PREFIX and type(message) == "string" and type(sender) == "string" then
            onChunk(message, sender)
        end
    elseif event == "PLAYER_LOGIN" or (event == "ADDON_LOADED" and ... == ADDON_NAME) then
        registerPrefix()
    end
end)
