-- CommuniRaid UI.lua
-- Main frame: 7-day calendar, roster detail + signup buttons, and the leader's
-- Create Event form. Hand-rolled CreateFrame widgets, no libraries.
-- Decisions about what to show live in UILogic.lua so they can be tested
-- outside the client; this file only builds and fills widgets.
-- Later phases add Profiles / Progress / Reviews tabs.

CommuniRaid = CommuniRaid or {}
local UI = {}
CommuniRaid.UI = UI

local Logic = CommuniRaid.UILogic
local Core = CommuniRaid.Core

local FRAME_W, FRAME_H = 800, 580
local DAYS = 7
local COL_W, COL_GAP = 106, 4
local CELL_H, CELL_GAP = 44, 2
local CELLS_PER_DAY = 4
local DETAIL_TOP = -300

local main            -- created lazily on first toggle
local columns = {}    -- [i] = { header, cells = {button...}, more }
local selectedEventId
local newEventMode = false
local formFilledFor   -- eventId (or "new") the form was last populated for
local actionState     -- last Logic.SignupButtonState result

local function say(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99CommuniRaid|r: " .. msg)
end

local function setColor(tex, r, g, b, a)
    if tex.SetColorTexture then
        tex:SetColorTexture(r, g, b, a)
    else
        tex:SetTexture(r, g, b, a)
    end
end

local function label(parent, text, template)
    local fs = parent:CreateFontString(nil, "OVERLAY", template or "GameFontNormalSmall")
    fs:SetText(text or "")
    return fs
end

local function button(parent, text, w, h)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, h or 22)
    b:SetText(text)
    return b
end

local function editBox(parent, w, numeric)
    local e = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    e:SetSize(w, 20)
    e:SetAutoFocus(false)
    if numeric then
        e:SetNumeric(true)
        e:SetMaxLetters(2)
    end
    e:SetScript("OnEscapePressed", e.ClearFocus)
    e:SetScript("OnEnterPressed", e.ClearFocus)
    return e
end

---------------------------------------------------------------------------
-- Refresh
---------------------------------------------------------------------------

local Refresh

local function refreshWeek()
    local days = Logic.WeekDayStarts(time(), DAYS)
    for i, dayStart in ipairs(days) do
        local col = columns[i]
        col.header:SetText(Logic.FormatDayHeader(dayStart))
        local events = Core:GetEventsForDay(dayStart)
        for j, cell in ipairs(col.cells) do
            local ev = events[j]
            if ev then
                cell.eventId = ev.eventId
                cell.text:SetText(Logic.FormatEventCell(ev, Core:GetSignupsForEvent(ev.eventId)))
                if ev.eventId == selectedEventId then
                    setColor(cell.bg, 0.15, 0.35, 0.6, 0.8)
                else
                    setColor(cell.bg, 0.15, 0.15, 0.15, 0.7)
                end
                cell:Show()
            else
                cell.eventId = nil
                cell:Hide()
            end
        end
        local extra = #events - CELLS_PER_DAY
        col.more:SetText(extra > 0 and ("+" .. extra .. " more") or "")
    end
end

local function fillForm(values)
    local f = main.form
    f.raidName:SetText(values.raidName)
    f.difficulty:SetText(values.difficulty)
    f.date:SetText(values.date)
    f.time:SetText(values.time)
    f.tankSlots:SetText(values.tankSlots)
    f.healSlots:SetText(values.healSlots)
    f.dpsSlots:SetText(values.dpsSlots)
    f.description:SetText(values.description)
    f.recurring:SetChecked(values.recurring)
    f.error:SetText("")
end

local function showForm(template, key)
    if formFilledFor ~= key then
        fillForm(Logic.DefaultFormValues(time(), template))
        formFilledFor = key
    end
    main.form.heading:SetText(template and "Create Event (copy of this one, next week)" or "Create Event")
    main.actions:Hide()
    main.form:Show()
end

local function refreshActions(state)
    local a = main.actions
    if state.mode == "signedUp" then
        a.status:SetText("You are signed up as " .. Logic.ROLE_LABEL[state.myRole] .. ".")
    elseif state.myStatus then
        a.status:SetText("You are " .. Logic.STATUS_LABEL[state.myStatus]
            .. " (" .. Logic.ROLE_LABEL[state.myRole] .. "). Sign up for a role:")
    else
        a.status:SetText("Sign up for a role:")
    end
    for _, role in ipairs(Core.ROLES) do
        local b = a.roleButtons[role]
        if state.mode == "choose" then
            local enabled = state.roles[role].enabled
            b:SetText(enabled and ("Sign Up " .. Logic.ROLE_LABEL[role]) or (Logic.ROLE_LABEL[role] .. " (full)"))
            b:SetEnabled(enabled)
            b:Show()
        else
            b:Hide()
        end
    end
    a.tentative:SetEnabled(state.tentative)
    a.decline:SetEnabled(state.decline)
    main.form:Hide()
    a:Show()
end

local function refreshDetail()
    if newEventMode then
        main.roster:SetText("New event. You will be its leader.")
        showForm(nil, "new")
        return
    end

    local roster = selectedEventId and Core:GetSignupsForEvent(selectedEventId)
    if not (roster and roster.event) then
        selectedEventId = nil
        main.roster:SetText("Select an event above, or click New Event.")
        main.actions:Hide()
        main.form:Hide()
        return
    end

    main.roster:SetText(table.concat(Logic.FormatRosterLines(roster), "\n"))
    actionState = Logic.SignupButtonState(roster, UnitName("player"))
    if actionState.mode == "leader" then
        showForm(roster.event, selectedEventId)
    else
        refreshActions(actionState)
    end
end

Refresh = function()
    if not (main and main:IsShown()) then
        return
    end
    refreshWeek()
    refreshDetail()
end
UI.Refresh = Refresh

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

local function selectEvent(eventId)
    selectedEventId = eventId
    newEventMode = false
    Refresh()
end

local function doSignup(role, status)
    if not selectedEventId then
        return
    end
    local ok, sentOrReason = Core:Signup(selectedEventId, role, status)
    if not ok then
        say("could not sign up: " .. tostring(sentOrReason))
    elseif not sentOrReason then
        say("saved locally; not broadcast (no guild/group channel).")
    end
end

local function readForm()
    local f = main.form
    return {
        raidName = f.raidName:GetText(),
        difficulty = f.difficulty:GetText(),
        date = f.date:GetText(),
        time = f.time:GetText(),
        tankSlots = f.tankSlots:GetText(),
        healSlots = f.healSlots:GetText(),
        dpsSlots = f.dpsSlots:GetText(),
        description = f.description:GetText(),
        recurring = f.recurring:GetChecked() and true or false,
    }
end

local function doCreate()
    local fields, err = Logic.BuildEventFields(readForm())
    if not fields then
        main.form.error:SetText(err)
        return
    end
    local eventId, sentOrReason = Core:CreateEvent(fields)
    if not eventId then
        main.form.error:SetText(tostring(sentOrReason))
        return
    end
    if not sentOrReason then
        say("event saved locally; not broadcast (no guild/group channel).")
    end
    formFilledFor = nil
    selectEvent(eventId)
end

---------------------------------------------------------------------------
-- Construction
---------------------------------------------------------------------------

local function buildWeek(parent)
    for i = 1, DAYS do
        local x = 12 + (i - 1) * (COL_W + COL_GAP)
        local col = { cells = {} }
        col.header = label(parent, "", "GameFontNormal")
        col.header:SetPoint("TOPLEFT", parent, "TOPLEFT", x, -62)
        col.header:SetWidth(COL_W)
        for j = 1, CELLS_PER_DAY do
            local cell = CreateFrame("Button", nil, parent)
            cell:SetSize(COL_W, CELL_H)
            cell:SetPoint("TOPLEFT", parent, "TOPLEFT", x, -80 - (j - 1) * (CELL_H + CELL_GAP))
            cell.bg = cell:CreateTexture(nil, "BACKGROUND")
            cell.bg:SetAllPoints()
            cell:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
            cell.text = cell:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            cell.text:SetPoint("TOPLEFT", 3, -3)
            cell.text:SetPoint("BOTTOMRIGHT", -3, 3)
            cell.text:SetJustifyH("LEFT")
            cell.text:SetJustifyV("TOP")
            cell:SetScript("OnClick", function(self)
                if self.eventId then
                    selectEvent(self.eventId)
                end
            end)
            cell:Hide()
            col.cells[j] = cell
        end
        col.more = label(parent, "", "GameFontDisableSmall")
        col.more:SetPoint("TOPLEFT", parent, "TOPLEFT", x, -82 - CELLS_PER_DAY * (CELL_H + CELL_GAP))
        columns[i] = col
    end
end

local function buildActions(parent)
    local a = CreateFrame("Frame", nil, parent)
    a:SetPoint("TOPLEFT", parent, "TOPLEFT", 410, DETAIL_TOP)
    a:SetSize(370, 200)
    a.status = label(a, "", "GameFontHighlight")
    a.status:SetPoint("TOPLEFT", 0, 0)
    a.status:SetWidth(370)
    a.status:SetJustifyH("LEFT")
    a.roleButtons = {}
    for i, role in ipairs(Core.ROLES) do
        local b = button(a, "Sign Up " .. Logic.ROLE_LABEL[role], 118)
        b:SetPoint("TOPLEFT", (i - 1) * 124, -24)
        b:SetScript("OnClick", function() doSignup(role, "SIGNED_UP") end)
        a.roleButtons[role] = b
    end
    -- Tentative/Decline keep the role already on file (DPS if none).
    a.tentative = button(a, "Tentative", 118)
    a.tentative:SetPoint("TOPLEFT", 0, -54)
    a.tentative:SetScript("OnClick", function()
        doSignup(Logic.RoleForStatusChange(actionState), "TENTATIVE")
    end)
    a.decline = button(a, "Decline", 118)
    a.decline:SetPoint("TOPLEFT", 124, -54)
    a.decline:SetScript("OnClick", function()
        doSignup(Logic.RoleForStatusChange(actionState), "DECLINED")
    end)
    a:Hide()
    return a
end

local function buildForm(parent)
    local f = CreateFrame("Frame", nil, parent)
    f:SetPoint("TOPLEFT", parent, "TOPLEFT", 410, DETAIL_TOP)
    f:SetSize(370, 260)

    f.heading = label(f, "Create Event", "GameFontNormal")
    f.heading:SetPoint("TOPLEFT", 0, 0)

    local function row(y, text)
        local l = label(f, text)
        l:SetPoint("TOPLEFT", 0, y - 4)
        return l
    end
    local LX = 80 -- edit boxes start here; InputBoxTemplate draws its border ~5px left

    row(-22, "Raid")
    f.raidName = editBox(f, 180)
    f.raidName:SetPoint("TOPLEFT", LX, -22)

    row(-48, "Difficulty")
    f.difficulty = editBox(f, 100)
    f.difficulty:SetPoint("TOPLEFT", LX, -48)

    row(-74, "Date / time")
    f.date = editBox(f, 90)
    f.date:SetPoint("TOPLEFT", LX, -74)
    f.time = editBox(f, 50)
    f.time:SetPoint("LEFT", f.date, "RIGHT", 10, 0)
    local hint = label(f, "YYYY-MM-DD HH:MM", "GameFontDisableSmall")
    hint:SetPoint("LEFT", f.time, "RIGHT", 8, 0)

    row(-100, "Slots T/H/D")
    f.tankSlots = editBox(f, 28, true)
    f.tankSlots:SetPoint("TOPLEFT", LX, -100)
    f.healSlots = editBox(f, 28, true)
    f.healSlots:SetPoint("LEFT", f.tankSlots, "RIGHT", 10, 0)
    f.dpsSlots = editBox(f, 28, true)
    f.dpsSlots:SetPoint("LEFT", f.healSlots, "RIGHT", 10, 0)

    row(-126, "Description")
    f.description = editBox(f, 280)
    f.description:SetMaxLetters(200)
    f.description:SetPoint("TOPLEFT", LX, -126)

    f.recurring = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    f.recurring:SetSize(24, 24)
    f.recurring:SetPoint("TOPLEFT", LX - 6, -148)
    local rl = label(f, "Weekly")
    rl:SetPoint("LEFT", f.recurring, "RIGHT", 2, 0)

    f.create = button(f, "Create", 100)
    f.create:SetPoint("TOPLEFT", LX - 6, -178)
    f.create:SetScript("OnClick", doCreate)

    f.error = label(f, "", "GameFontRedSmall")
    f.error:SetPoint("TOPLEFT", 0, -208)
    f.error:SetWidth(370)
    f.error:SetJustifyH("LEFT")

    f:Hide()
    return f
end

local function build()
    local ok, frame = pcall(CreateFrame, "Frame", "CommuniRaidMainFrame", UIParent, "BasicFrameTemplateWithInset")
    if not ok then
        frame = CreateFrame("Frame", "CommuniRaidMainFrame", UIParent)
        local bg = frame:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        setColor(bg, 0, 0, 0, 0.85)
    end
    main = frame
    main:SetSize(FRAME_W, FRAME_H)
    main:SetPoint("CENTER")
    main:SetFrameStrata("DIALOG")
    main:SetMovable(true)
    main:EnableMouse(true)
    main:RegisterForDrag("LeftButton")
    main:SetScript("OnDragStart", main.StartMoving)
    main:SetScript("OnDragStop", main.StopMovingOrSizing)
    main:SetScript("OnShow", function() Refresh() end)
    main:Hide()
    tinsert(UISpecialFrames, "CommuniRaidMainFrame") -- close on Escape

    if main.TitleText then
        main.TitleText:SetText("CommuniRaid - Calendar")
    else
        local title = label(main, "CommuniRaid - Calendar", "GameFontNormal")
        title:SetPoint("TOP", 0, -6)
    end

    local new = button(main, "New Event", 100)
    new:SetPoint("TOPLEFT", 12, -30)
    new:SetScript("OnClick", function()
        selectedEventId = nil
        newEventMode = true
        Refresh()
    end)
    local note = label(main, "Times are shown in your local clock.", "GameFontDisableSmall")
    note:SetPoint("LEFT", new, "RIGHT", 12, 0)

    buildWeek(main)

    main.roster = label(main, "", "GameFontHighlightSmall")
    main.roster:SetPoint("TOPLEFT", main, "TOPLEFT", 14, DETAIL_TOP)
    main.roster:SetSize(380, FRAME_H + DETAIL_TOP - 16)
    main.roster:SetJustifyH("LEFT")
    main.roster:SetJustifyV("TOP")

    main.actions = buildActions(main)
    main.form = buildForm(main)
end

function UI.Toggle()
    if not main then
        build()
    end
    if main:IsShown() then
        main:Hide()
    else
        main:Show()
    end
end

Core:OnChange(function()
    Refresh()
end)

SLASH_COMMUNIRAID1 = "/craid"
SLASH_COMMUNIRAID2 = "/communiraid"
SlashCmdList["COMMUNIRAID"] = UI.Toggle
