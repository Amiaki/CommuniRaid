-- CommuniRaid UILogic.lua
-- Pure presentation logic for UI.lua: no CreateFrame or widget calls, so it
-- runs under the standalone lua5.1 test harness (tests/run_core_tests.lua).

CommuniRaid = CommuniRaid or {}
local Logic = {}
CommuniRaid.UILogic = Logic

local ROLE_LABEL = { TANK = "Tank", HEAL = "Heal", DPS = "DPS", FLEX = "Flex" }
local ROLE_SHORT = { TANK = "T", HEAL = "H", DPS = "D", FLEX = "F" }
local STATUS_LABEL = { SIGNED_UP = "signed up", TENTATIVE = "tentative", DECLINED = "declined" }
Logic.ROLE_LABEL = ROLE_LABEL
Logic.ROLE_SHORT = ROLE_SHORT
Logic.STATUS_LABEL = STATUS_LABEL

-- Local-midnight epochs for `count` consecutive days starting with the day of `now`.
function Logic.WeekDayStarts(now, count)
    local Core = CommuniRaid.Core
    local days = {}
    local day = Core:DayStart(now)
    for i = 1, count or 7 do
        days[i] = day
        day = Core:NextDayStart(day)
    end
    return days
end

function Logic.FormatDayHeader(dayStart)
    return date("%a %d %b", dayStart)
end

function Logic.FormatTime(ts)
    return date("%H:%M", ts)
end

-- "T 1/2  H 3/8  D 10/30"
function Logic.FormatRoleCounts(roster)
    local parts = {}
    for _, role in ipairs(CommuniRaid.Core.ROLES) do
        local r = roster.roles[role]
        parts[#parts + 1] = ROLE_SHORT[role] .. " " .. r.filled .. "/" .. r.total
    end
    return table.concat(parts, "  ")
end

-- Multi-line label for an event cell in the week view.
function Logic.FormatEventCell(ev, roster)
    return Logic.FormatTime(ev.startTime) .. " " .. ev.raidName .. "\n"
        .. ev.leader .. "\n"
        .. Logic.FormatRoleCounts(roster)
end

-- What the action area should show for the selected event.
-- Returns {
--   mode = "none" | "leader" | "signedUp" | "choose",
--   myStatus, myRole,                         -- current player's signup, if any
--   roles = { TANK = { enabled = bool }, ... }, -- Sign Up buttons ("choose" mode)
--   tentative = bool, decline = bool,         -- extra status buttons
-- }
-- Leaders get the event form instead of signup buttons. A player already
-- SIGNED_UP sees their slot and can only drop to tentative/declined; anyone else
-- (no signup, tentative or declined) can pick a role whose slots are not full.
function Logic.SignupButtonState(roster, player)
    local state = { mode = "none", roles = {}, tentative = false, decline = false }
    for _, role in ipairs(CommuniRaid.Core.ROLES) do
        state.roles[role] = { enabled = false }
    end
    local ev = roster and roster.event
    if not ev then
        return state
    end
    if ev.leader == player then
        state.mode = "leader"
        return state
    end

    local mine = roster.byPlayer[player]
    state.myStatus = mine and mine.status
    state.myRole = mine and mine.role
    if mine and mine.status == "SIGNED_UP" then
        state.mode = "signedUp"
        state.tentative = true
        state.decline = true
        return state
    end

    state.mode = "choose"
    for _, role in ipairs(CommuniRaid.Core.ROLES) do
        state.roles[role].enabled = not roster.roles[role].full
    end
    state.tentative = state.myStatus ~= "TENTATIVE"
    state.decline = state.myStatus ~= "DECLINED"
    return state
end

-- Role to attach to a TENTATIVE/DECLINED signup: keep the one already on file,
-- otherwise default to DPS.
function Logic.RoleForStatusChange(state)
    return state.myRole or "DPS"
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end
Logic.Trim = trim

-- "YYYY-MM-DD", "HH:MM" (24h, local time) -> epoch seconds, or nil + reason.
function Logic.ParseDateTime(dateStr, timeStr)
    local y, mo, d = trim(dateStr):match("^(%d%d%d%d)%-(%d%d?)%-(%d%d?)$")
    if not y then
        return nil, "date must be YYYY-MM-DD"
    end
    local h, mi = trim(timeStr):match("^(%d%d?):(%d%d)$")
    if not h then
        return nil, "time must be HH:MM"
    end
    y, mo, d, h, mi = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi)
    if mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 then
        return nil, "date/time out of range"
    end
    local ts = time({ year = y, month = mo, day = d, hour = h, min = mi, sec = 0 })
    if not ts then
        return nil, "date/time out of range"
    end
    -- time() normalises 2026-02-31 to March 3rd; reject instead of surprising.
    local back = date("*t", ts)
    if back.year ~= y or back.month ~= mo or back.day ~= d then
        return nil, "no such date"
    end
    return ts
end

function Logic.ParseSlotCount(s)
    local n = tonumber(trim(s))
    if not n or n ~= math.floor(n) or n < 0 or n > CommuniRaid.Core.MAX_SLOTS then
        return nil
    end
    return n
end

-- Turn the Create Event form's raw strings into Core:CreateEvent fields.
-- form = { raidName, difficulty, date, time, tankSlots, healSlots, dpsSlots,
--          description (strings), recurring (bool) }
-- Returns fields, or nil + reason.
function Logic.BuildEventFields(form)
    local raidName = trim(form.raidName)
    if raidName == "" then
        return nil, "raid name is required"
    end
    local startTime, err = Logic.ParseDateTime(form.date, form.time)
    if not startTime then
        return nil, err
    end
    local fields = {
        raidName = raidName,
        difficulty = trim(form.difficulty),
        startTime = startTime,
        description = trim(form.description),
        recurring = form.recurring and true or false,
    }
    for _, key in ipairs({ "tankSlots", "healSlots", "dpsSlots" }) do
        local n = Logic.ParseSlotCount(form[key])
        if not n then
            return nil, key .. " must be a whole number 0-" .. CommuniRaid.Core.MAX_SLOTS
        end
        fields[key] = n
    end
    return fields
end

-- Initial form contents: a copy of `template` (an event the player leads) a
-- week later, or blank defaults for tomorrow evening.
function Logic.DefaultFormValues(now, template)
    local start = template and (template.startTime + 7 * 86400)
        or (CommuniRaid.Core:DayStart(now) + 86400 + 20 * 3600)
    return {
        raidName = template and template.raidName or "",
        difficulty = template and template.difficulty or "Normal",
        date = date("%Y-%m-%d", start),
        time = date("%H:%M", start),
        tankSlots = tostring(template and template.tankSlots or 2),
        healSlots = tostring(template and template.healSlots or 8),
        dpsSlots = tostring(template and template.dpsSlots or 30),
        description = template and template.description or "",
        recurring = template and template.recurring or false,
    }
end

-- Roster detail as lines of text, one block per role then tentative/declined.
function Logic.FormatRosterLines(roster)
    local lines = {}
    local ev = roster.event
    if ev then
        lines[#lines + 1] = ev.raidName .. (ev.difficulty ~= "" and (" (" .. ev.difficulty .. ")") or "")
        lines[#lines + 1] = date("%a %d %b %H:%M", ev.startTime) .. " - led by " .. ev.leader
            .. (ev.recurring and " - weekly" or "")
        if ev.description and ev.description ~= "" then
            lines[#lines + 1] = ev.description
        end
        lines[#lines + 1] = ""
    end
    for _, role in ipairs(CommuniRaid.Core.ROLES) do
        local r = roster.roles[role]
        local names = {}
        for i, s in ipairs(r.players) do names[i] = s.player end
        lines[#lines + 1] = ROLE_LABEL[role] .. " " .. r.filled .. "/" .. r.total .. ": "
            .. (#names > 0 and table.concat(names, ", ") or "-")
    end
    for _, group in ipairs({ { "Tentative", roster.tentative }, { "Declined", roster.declined } }) do
        if #group[2] > 0 then
            local names = {}
            for i, s in ipairs(group[2]) do names[i] = s.player .. " (" .. ROLE_SHORT[s.role] .. ")" end
            lines[#lines + 1] = group[1] .. ": " .. table.concat(names, ", ")
        end
    end
    return lines
end

-- Everyone on an event's roster in display order (SIGNED_UP by role, then
-- tentative, then declined): { { player, role, status }... }.
function Logic.RosterPlayers(roster)
    local out = {}
    local function add(s)
        out[#out + 1] = { player = s.player, role = s.role, status = s.status }
    end
    for _, role in ipairs(CommuniRaid.Core.ROLES) do
        for _, s in ipairs(roster.roles[role].players) do add(s) end
    end
    for _, s in ipairs(roster.tentative) do add(s) end
    for _, s in ipairs(roster.declined) do add(s) end
    return out
end

-- Items of `list` on 1-based `page`, with the page clamped into range.
-- Returns items, page, pageCount (pageCount is at least 1).
function Logic.Page(list, page, perPage)
    local pageCount = math.max(1, math.ceil(#list / perPage))
    page = math.max(1, math.min(page or 1, pageCount))
    local items = {}
    for i = (page - 1) * perPage + 1, math.min(#list, page * perPage) do
        items[#items + 1] = list[i]
    end
    return items, page, pageCount
end

---------------------------------------------------------------------------
-- Profiles
---------------------------------------------------------------------------

-- "/craid", "/craid profile", "/craid profile Bob" -> command, argument.
function Logic.ParseSlashCommand(msg)
    local cmd, rest = trim(msg):match("^(%S*)%s*(.-)$")
    cmd = cmd:lower()
    if cmd == "" then
        return "toggle"
    end
    return cmd, rest ~= "" and rest or nil
end

function Logic.ParseItemLevel(s)
    local n = tonumber(trim(s))
    if not n or n ~= math.floor(n) or n < 0 or n > CommuniRaid.Core.MAX_ITEM_LEVEL then
        return nil
    end
    return n
end

-- Turn the profile editor's raw values into Core:PublishProfile fields.
-- form = { class, spec, itemLevel, availabilityNote (strings), role, isMain (bool) }
-- Returns fields, or nil + reason. Stricter than Core, which silently clamps,
-- so the player sees why their input was not taken as typed.
function Logic.BuildProfileFields(form)
    local Core = CommuniRaid.Core
    local itemLevel = Logic.ParseItemLevel(form.itemLevel)
    if not itemLevel then
        return nil, "item level must be a whole number 0-" .. Core.MAX_ITEM_LEVEL
    end
    if not Core.VALID_PROFILE_ROLES[form.role] then
        return nil, "pick a role"
    end
    local fields = {
        class = trim(form.class),
        spec = trim(form.spec),
        itemLevel = itemLevel,
        role = form.role,
        isMain = form.isMain and true or false,
        availabilityNote = trim(form.availabilityNote),
    }
    for _, key in ipairs({ "class", "spec" }) do
        if #fields[key] > Core.MAX_PROFILE_TEXT_LEN then
            return nil, key .. " is limited to " .. Core.MAX_PROFILE_TEXT_LEN .. " characters"
        end
    end
    if #fields.availabilityNote > Core.MAX_NOTE_LEN then
        return nil, "availability note is limited to " .. Core.MAX_NOTE_LEN .. " characters"
    end
    return fields
end

-- Editor contents: the player's current profile, or blanks with `defaultClass`
-- (the client's own class name) filled in.
function Logic.ProfileFormValues(profile, defaultClass)
    if not profile then
        return { class = defaultClass or "", spec = "", itemLevel = "", role = "FLEX",
                 isMain = true, availabilityNote = "" }
    end
    return {
        class = profile.class,
        spec = profile.spec,
        itemLevel = tostring(profile.itemLevel),
        role = profile.role,
        isMain = profile.isMain,
        availabilityNote = profile.availabilityNote,
    }
end

-- "just now", "5 min ago", "3 h ago", "2 days ago".
function Logic.FormatAgo(ts, now)
    local d = math.max(0, now - ts)
    if d < 60 then
        return "just now"
    elseif d < 3600 then
        return math.floor(d / 60) .. " min ago"
    elseif d < 86400 then
        return math.floor(d / 3600) .. " h ago"
    end
    local days = math.floor(d / 86400)
    return days .. (days == 1 and " day ago" or " days ago")
end

-- Profile viewer / tooltip text; the first line is the player's name.
function Logic.FormatProfileLines(profile, name, now)
    if not profile then
        return { name, "No profile data yet." }
    end
    local classSpec = profile.spec ~= "" and (profile.spec .. " " .. profile.class) or profile.class
    local lines = {
        profile.playerName .. (profile.isMain and " (main)" or " (alt)"),
        (classSpec ~= "" and classSpec or "Unknown class") .. " - " .. ROLE_LABEL[profile.role],
        "Item level: " .. (profile.itemLevel > 0 and profile.itemLevel or "?"),
    }
    if profile.availabilityNote ~= "" then
        lines[#lines + 1] = "Availability: " .. profile.availabilityNote
    end
    lines[#lines + 1] = "Last seen: " .. Logic.FormatAgo(profile.lastSeen, now)
    return lines
end

---------------------------------------------------------------------------
-- Raid progress
-- Progress is self-reported. The "others recent" count is how many OTHER
-- players say they killed the same boss within the recent window; it is shown
-- as context next to a kill and must never be worded as verifying it.
---------------------------------------------------------------------------

Logic.PROGRESS_DISCLAIMER = "Self-reported, unverified."
Logic.RECENT_NOTE = "\"Others\" = other players who report killing the same boss in the last 7 days."
    .. " Context only: it does not confirm this kill."

-- Turn the checklist's raw strings into Core:ReportProgress arguments.
-- form = { raidName, difficulty, bossName }
-- Returns { raidName, difficulty, bossName }, or nil + reason.
function Logic.BuildProgressReport(form)
    local Core = CommuniRaid.Core
    local out = {
        raidName = trim(form.raidName),
        difficulty = trim(form.difficulty),
        bossName = trim(form.bossName),
    }
    for _, f in ipairs({
        { "raidName", "raid name", Core.MAX_RAID_NAME_LEN },
        { "difficulty", "difficulty", Core.MAX_DIFFICULTY_LEN },
        { "bossName", "boss name", Core.MAX_BOSS_NAME_LEN },
    }) do
        local v = out[f[1]]
        if v == "" then
            return nil, f[2] .. " is required"
        end
        if #v > f[3] then
            return nil, f[2] .. " is limited to " .. f[3] .. " characters"
        end
    end
    return out
end

-- Distinct { raidName, difficulty } pairs seen on RaidEvents and RaidProgress
-- records, sorted, for the checklist's raid picker. Events with no difficulty
-- are listed with "" so the player can type one.
function Logic.KnownRaids(events, progressList)
    local seen, out = {}, {}
    local function add(raidName, difficulty)
        if type(raidName) ~= "string" or raidName == "" then return end
        difficulty = difficulty or ""
        local key = raidName .. "\31" .. difficulty
        if not seen[key] then
            seen[key] = true
            out[#out + 1] = { raidName = raidName, difficulty = difficulty }
        end
    end
    for _, ev in ipairs(events or {}) do add(ev.raidName, ev.difficulty) end
    for _, rec in ipairs(progressList or {}) do add(rec.raidName, rec.difficulty) end
    table.sort(out, function(a, b)
        if a.raidName ~= b.raidName then return a.raidName < b.raidName end
        return a.difficulty < b.difficulty
    end)
    return out
end

local function othersRecent(raidName, difficulty, boss, player)
    local n = 0
    for _, name in ipairs((CommuniRaid.Core:GetRecentKillers(raidName, difficulty, boss))) do
        if name ~= player then n = n + 1 end
    end
    return n
end

-- Checklist rows for player in (raidName, difficulty): every boss anyone has
-- reported there, sorted by name, so bosses not yet killed show as unticked.
-- Rows: { boss, killed (bool), killedAt (or nil), othersRecent (number) }.
-- player must be the "name-realm" key progress is stored under.
function Logic.BossChecklist(raidName, difficulty, player)
    local Core = CommuniRaid.Core
    local bosses = {}
    for _, rec in ipairs(Core:GetAllProgress()) do
        if rec.raidName == raidName and rec.difficulty == difficulty then
            for boss in pairs(rec.kills) do bosses[boss] = true end
        end
    end
    local mine = Core:GetProgress(player, raidName, difficulty)
    local rows = {}
    for boss in pairs(bosses) do
        local killedAt = mine and mine.kills[boss]
        rows[#rows + 1] = {
            boss = boss,
            killed = killedAt ~= nil,
            killedAt = killedAt,
            othersRecent = othersRecent(raidName, difficulty, boss, player),
        }
    end
    table.sort(rows, function(a, b) return a.boss < b.boss end)
    return rows
end

local function othersText(n)
    return n .. (n == 1 and " other" or " others") .. " recent"
end

-- "[x] Ragnaros - 2 days ago (3 others recent)" / "[ ] Golemagg (0 others recent)"
function Logic.FormatChecklistRow(row, now)
    if row.killed then
        return "[x] " .. row.boss .. " - " .. Logic.FormatAgo(row.killedAt, now)
            .. " (" .. othersText(row.othersRecent) .. ")"
    end
    return "[ ] " .. row.boss .. " (" .. othersText(row.othersRecent) .. ")"
end

local function sortedKills(rec)
    local names = {}
    for boss in pairs(rec.kills) do names[#names + 1] = boss end
    table.sort(names)
    return names
end

local function raidLabel(rec)
    return rec.raidName .. " (" .. rec.difficulty .. ")"
end

-- Viewer text for name's progress. records = Core:GetProgressForPlayer(name).
-- The first line carries the self-reported/unverified label.
function Logic.FormatProgressLines(name, records, now)
    local lines = { name .. " - raid progress (" .. Logic.PROGRESS_DISCLAIMER .. ")" }
    if #records == 0 then
        lines[#lines + 1] = "No raid progress reported yet."
        return lines
    end
    for _, rec in ipairs(records) do
        local bosses = sortedKills(rec)
        lines[#lines + 1] = ""
        lines[#lines + 1] = raidLabel(rec) .. ": " .. #bosses .. (#bosses == 1 and " boss" or " bosses")
            .. ", updated " .. Logic.FormatAgo(rec.lastUpdated, now)
        for _, boss in ipairs(bosses) do
            lines[#lines + 1] = "  " .. boss .. " - reported " .. Logic.FormatAgo(rec.kills[boss], now)
                .. " (" .. othersText(othersRecent(rec.raidName, rec.difficulty, boss, rec.player)) .. ")"
        end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = Logic.RECENT_NOTE
    return lines
end

-- Short lines for the roster tooltip / profile viewer: a labelled header and
-- one "Raid (Difficulty): N bosses" line per record, at most `limit` (default 3).
function Logic.FormatProgressSummary(records, limit)
    limit = limit or 3
    if #records == 0 then
        return {}
    end
    local lines = { "Raid progress (" .. Logic.PROGRESS_DISCLAIMER .. "):" }
    for i = 1, math.min(#records, limit) do
        local n = #sortedKills(records[i])
        lines[#lines + 1] = raidLabel(records[i]) .. ": " .. n .. (n == 1 and " boss" or " bosses")
    end
    if #records > limit then
        lines[#lines + 1] = "+" .. (#records - limit) .. " more"
    end
    return lines
end

---------------------------------------------------------------------------
-- Reviews
-- Reviews are what other players say about someone. Core gates them (author
-- signed up for the event, one per author/subject/event, no self-reviews,
-- hourly limit per author) but nothing proves a review is true, and each
-- client only knows the reviews it heard. Every view carries REVIEW_DISCLAIMER
-- in its visible text, worded to match PROGRESS_DISCLAIMER.
---------------------------------------------------------------------------

Logic.REVIEW_DISCLAIMER = "Community-reported, unverified."
Logic.REVIEW_NOTE = "Only reviews this client has heard from players in gossip range who were"
    .. " signed up for that raid. Not a global reputation score; other players may see different numbers."

-- "Molten Core (Normal) - Thu 24 Dec 20:00"
function Logic.FormatEventLabel(ev)
    return ev.raidName .. (ev.difficulty ~= "" and (" (" .. ev.difficulty .. ")") or "")
        .. " - " .. date("%a %d %b %H:%M", ev.startTime)
end

-- Events from `events` that player can rate: already started and player is
-- SIGNED_UP for them. Most recent first.
function Logic.ReviewableEvents(events, player, now)
    local Core = CommuniRaid.Core
    local out = {}
    for _, ev in ipairs(events) do
        if ev.startTime <= now and Core:IsSignedUp(ev.eventId, player) then
            out[#out + 1] = ev
        end
    end
    table.sort(out, function(a, b)
        if a.startTime ~= b.startTime then return a.startTime > b.startTime end
        return a.eventId < b.eventId
    end)
    return out
end

-- Whether the calendar should offer "Rate this raid" for roster's event.
function Logic.CanRateEvent(roster, player, now)
    local ev = roster and roster.event
    return ev ~= nil and ev.startTime <= now and CommuniRaid.Core:IsSignedUp(ev.eventId, player)
end

-- Who player can review for roster's event: the leader, then every SIGNED_UP
-- player in roster order, never player themselves. Names are "name-realm".
-- Rows: { name, note ("Leader" or a role letter), rated (player's existing
-- rating for them in this event, or nil) }.
function Logic.ReviewSubjects(roster, player)
    local Core = CommuniRaid.Core
    local out = {}
    local ev = roster and roster.event
    if not ev then
        return out
    end
    local me = Core:GetFullName(player)
    local seen = { [me] = true }
    local function add(name, note)
        local full = Core:GetFullName(name)
        if seen[full] then return end
        seen[full] = true
        local rated
        for _, r in ipairs(Core:GetReviewsForPlayer(full)) do
            if r.author == me and r.raidEventId == ev.eventId then rated = r.rating end
        end
        out[#out + 1] = { name = full, note = note, rated = rated }
    end
    add(ev.leader, "Leader")
    for _, role in ipairs(Core.ROLES) do
        for _, s in ipairs(roster.roles[role].players) do add(s.player, ROLE_SHORT[role]) end
    end
    return out
end

-- Turn the rate form into Core:SubmitReview arguments.
-- form = { subject (string or nil), rating (number or nil), tag (string) }
-- Returns { subject, rating, tag }, or nil + reason. Stricter than Core, which
-- clamps the rating and truncates the tag, so the player sees why.
function Logic.BuildReview(form)
    local Core = CommuniRaid.Core
    if type(form.subject) ~= "string" or form.subject == "" then
        return nil, "pick a player to review"
    end
    local rating = form.rating
    if type(rating) ~= "number" or rating ~= math.floor(rating)
        or rating < Core.MIN_RATING or rating > Core.MAX_RATING then
        return nil, "pick a rating " .. Core.MIN_RATING .. "-" .. Core.MAX_RATING
    end
    local tag = trim(form.tag)
    if #tag > Core.MAX_TAG_LEN then
        return nil, "tag is limited to " .. Core.MAX_TAG_LEN .. " characters"
    end
    return { subject = form.subject, rating = rating, tag = tag }
end

-- "4.3/5 average from 6 reviews by 4 players" (agg = Core:GetReviewAggregate).
function Logic.FormatReviewAggregate(agg)
    if agg.count == 0 then
        return "No reviews heard yet."
    end
    return string.format("%.1f", agg.average) .. "/" .. CommuniRaid.Core.MAX_RATING .. " average from "
        .. agg.count .. (agg.count == 1 and " review" or " reviews") .. " by "
        .. agg.authors .. (agg.authors == 1 and " player" or " players")
end

local function reviewRaidLabel(r)
    local ev = CommuniRaid.Core:GetEvent(r.raidEventId)
    if not ev then
        return r.raidEventId
    end
    return ev.raidName .. (ev.difficulty ~= "" and (" (" .. ev.difficulty .. ")") or "")
        .. " " .. date("%d %b", ev.startTime)
end

-- 4/5 by Alice-Forever: "great tank" - Molten Core (Normal) 24 Dec, 2 h ago
function Logic.FormatReviewRow(r, now)
    return r.rating .. "/" .. CommuniRaid.Core.MAX_RATING .. " by " .. r.author
        .. (r.tag ~= "" and (": \"" .. r.tag .. "\"") or "")
        .. " - " .. reviewRaidLabel(r) .. ", " .. Logic.FormatAgo(r.timestamp, now)
end

-- Viewer text for name's reviews. aggregate = Core:GetReviewAggregate(name),
-- reviews = Core:GetReviewsForPlayer(name). The first line carries the
-- community-reported/unverified label.
function Logic.FormatReviewLines(name, aggregate, reviews, now)
    local lines = {
        name .. " - reviews (" .. Logic.REVIEW_DISCLAIMER .. ")",
        Logic.FormatReviewAggregate(aggregate),
    }
    if #reviews > 0 then
        lines[#lines + 1] = ""
        for _, r in ipairs(reviews) do
            lines[#lines + 1] = Logic.FormatReviewRow(r, now)
        end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = Logic.REVIEW_NOTE
    return lines
end

-- Short lines for the roster tooltip / profile viewer; empty if no reviews.
function Logic.FormatReviewSummary(aggregate)
    if aggregate.count == 0 then
        return {}
    end
    return { "Reviews (" .. Logic.REVIEW_DISCLAIMER .. "):", Logic.FormatReviewAggregate(aggregate) }
end
