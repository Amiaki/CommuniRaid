-- CommuniRaid UILogic.lua
-- Pure presentation logic for UI.lua: no CreateFrame or widget calls, so it
-- runs under the standalone lua5.1 test harness (tests/run_core_tests.lua).

CommuniRaid = CommuniRaid or {}
local Logic = {}
CommuniRaid.UILogic = Logic

local ROLE_LABEL = { TANK = "Tank", HEAL = "Heal", DPS = "DPS" }
local ROLE_SHORT = { TANK = "T", HEAL = "H", DPS = "D" }
local STATUS_LABEL = { SIGNED_UP = "signed up", TENTATIVE = "tentative", DECLINED = "declined" }
Logic.ROLE_LABEL = ROLE_LABEL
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
