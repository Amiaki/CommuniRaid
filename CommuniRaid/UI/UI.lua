-- CommuniRaid UI.lua
-- Main frame: 7-day calendar, roster detail + signup buttons, and the leader's
-- Create Event form. A separate Profile frame edits the player's own profile
-- or shows someone else's cached one. Hand-rolled CreateFrame widgets, no
-- libraries.
-- Decisions about what to show live in UILogic.lua so they can be tested
-- outside the client; this file only builds and fills widgets.
-- Later phases add Progress / Reviews tabs.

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
local ROSTER_TEXT_H = 150
local PLAYER_COLS, PLAYER_ROWS = 3, 4
local PLAYER_W, PLAYER_H = 124, 20

local main            -- created lazily on first toggle
local columns = {}    -- [i] = { header, cells = {button...}, more }
local selectedEventId
local newEventMode = false
local formFilledFor   -- eventId (or "new") the form was last populated for
local actionState     -- last Logic.SignupButtonState result
local playersPage = 1 -- page of the roster's player buttons

local profileFrame    -- created lazily
local profileMode     -- "edit", or the name of the player being viewed
local profileRole     -- role currently picked in the editor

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

local STATUS_COLOR = { SIGNED_UP = { 1, 1, 1 }, TENTATIVE = { 1, 0.82, 0 }, DECLINED = { 0.5, 0.5, 0.5 } }

local function refreshPlayers(roster)
    local p = main.players
    local items, page, pageCount = Logic.Page(Logic.RosterPlayers(roster), playersPage, #p.buttons)
    playersPage = page
    for i, b in ipairs(p.buttons) do
        local item = items[i]
        b.player = item and item.player
        if item then
            b.text:SetText(item.player .. " (" .. Logic.ROLE_SHORT[item.role] .. ")")
            b.text:SetTextColor(unpack(STATUS_COLOR[item.status]))
            b:Show()
        else
            b:Hide()
        end
    end
    p.pageText:SetText(pageCount > 1 and (page .. "/" .. pageCount) or "")
    p.prev:SetShown(pageCount > 1)
    p.next:SetShown(pageCount > 1)
    p:Show()
end

local function refreshDetail()
    if newEventMode then
        main.roster:SetText("New event. You will be its leader.")
        main.players:Hide()
        showForm(nil, "new")
        return
    end

    local roster = selectedEventId and Core:GetSignupsForEvent(selectedEventId)
    if not (roster and roster.event) then
        selectedEventId = nil
        main.roster:SetText("Select an event above, or click New Event.")
        main.players:Hide()
        main.actions:Hide()
        main.form:Hide()
        return
    end

    main.roster:SetText(table.concat(Logic.FormatRosterLines(roster), "\n"))
    refreshPlayers(roster)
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
    playersPage = 1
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

local function showProfileTooltip(owner, name)
    local lines = Logic.FormatProfileLines(Core:GetProfile(name), name, time())
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    GameTooltip:SetText(lines[1])
    for i = 2, #lines do
        GameTooltip:AddLine(lines[i], 0.9, 0.9, 0.9, true)
    end
    GameTooltip:Show()
end

-- Roster players as buttons under the roster text: hover for the cached
-- profile, click to open it in the Profile frame.
local function buildPlayers(parent)
    local top = DETAIL_TOP - ROSTER_TEXT_H - 4
    local p = CreateFrame("Frame", nil, parent)
    p:SetPoint("TOPLEFT", parent, "TOPLEFT", 14, top)
    p:SetSize(PLAYER_COLS * PLAYER_W, 18 + PLAYER_ROWS * PLAYER_H)

    local heading = label(p, "Players (hover for profile, click to open):", "GameFontNormalSmall")
    heading:SetPoint("TOPLEFT", 0, 0)
    p.prev = button(p, "<", 22, 16)
    p.next = button(p, ">", 22, 16)
    p.next:SetPoint("TOPRIGHT", 0, 0)
    p.pageText = label(p, "", "GameFontHighlightSmall")
    p.pageText:SetPoint("RIGHT", p.next, "LEFT", -4, 0)
    p.prev:SetPoint("RIGHT", p.pageText, "LEFT", -4, 0)
    p.prev:SetScript("OnClick", function() playersPage = playersPage - 1; Refresh() end)
    p.next:SetScript("OnClick", function() playersPage = playersPage + 1; Refresh() end)

    p.buttons = {}
    for i = 1, PLAYER_COLS * PLAYER_ROWS do
        local col, row = (i - 1) % PLAYER_COLS, math.floor((i - 1) / PLAYER_COLS)
        local b = CreateFrame("Button", nil, p)
        b:SetSize(PLAYER_W - 4, PLAYER_H - 2)
        b:SetPoint("TOPLEFT", col * PLAYER_W, -18 - row * PLAYER_H)
        b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("LEFT", 3, 0)
        b.text:SetPoint("RIGHT", -3, 0)
        b.text:SetJustifyH("LEFT")
        b:SetScript("OnEnter", function(self)
            if self.player then showProfileTooltip(self, self.player) end
        end)
        b:SetScript("OnLeave", function() GameTooltip:Hide() end)
        b:SetScript("OnClick", function(self)
            if self.player then UI.ShowProfile(self.player) end
        end)
        b:Hide()
        p.buttons[i] = b
    end
    p:Hide()
    return p
end

---------------------------------------------------------------------------
-- Profile frame
---------------------------------------------------------------------------

local function setProfileTitle(text)
    if profileFrame.TitleText then
        profileFrame.TitleText:SetText(text)
    else
        profileFrame.title:SetText(text)
    end
end

local function selectProfileRole(role)
    profileRole = role
    for r, b in pairs(profileFrame.edit.roleButtons) do
        if r == role then b:LockHighlight() else b:UnlockHighlight() end
    end
end

local function refreshProfileView()
    if not (profileFrame and profileFrame:IsShown()) or profileMode == "edit" then
        return
    end
    local lines = Logic.FormatProfileLines(Core:GetProfile(profileMode), profileMode, time())
    profileFrame.view:SetText(table.concat(lines, "\n"))
end

local function readProfileForm()
    local e = profileFrame.edit
    return {
        class = e.class:GetText(),
        spec = e.spec:GetText(),
        itemLevel = e.itemLevel:GetText(),
        role = profileRole,
        isMain = e.isMain:GetChecked() and true or false,
        availabilityNote = e.note:GetText(),
    }
end

local function doSaveProfile()
    local e = profileFrame.edit
    local fields, err = Logic.BuildProfileFields(readProfileForm())
    if not fields then
        e.error:SetText(err)
        return
    end
    local name, sentOrReason = Core:PublishProfile(fields)
    if not name then
        e.error:SetText(tostring(sentOrReason))
        return
    end
    if not sentOrReason then
        say("profile saved locally; not broadcast (no guild/group channel).")
    end
    UI.ShowProfile(name)
end

local function buildProfileEditor(parent)
    local e = CreateFrame("Frame", nil, parent)
    e:SetPoint("TOPLEFT", 14, -34)
    e:SetSize(330, 250)
    local LX = 80

    local function row(y, text)
        local l = label(e, text)
        l:SetPoint("TOPLEFT", 0, y - 4)
    end

    row(0, "Class")
    e.class = editBox(e, 160)
    e.class:SetMaxLetters(Core.MAX_PROFILE_TEXT_LEN)
    e.class:SetPoint("TOPLEFT", LX, 0)

    row(-26, "Spec")
    e.spec = editBox(e, 160)
    e.spec:SetMaxLetters(Core.MAX_PROFILE_TEXT_LEN)
    e.spec:SetPoint("TOPLEFT", LX, -26)

    row(-52, "Item level")
    e.itemLevel = editBox(e, 50, true)
    e.itemLevel:SetMaxLetters(#tostring(Core.MAX_ITEM_LEVEL))
    e.itemLevel:SetPoint("TOPLEFT", LX, -52)

    row(-80, "Role")
    e.roleButtons = {}
    for i, role in ipairs(Core.PROFILE_ROLES) do
        local b = button(e, Logic.ROLE_LABEL[role], 58)
        b:SetPoint("TOPLEFT", LX - 6 + (i - 1) * 62, -78)
        b:SetScript("OnClick", function() selectProfileRole(role) end)
        e.roleButtons[role] = b
    end

    e.isMain = CreateFrame("CheckButton", nil, e, "UICheckButtonTemplate")
    e.isMain:SetSize(24, 24)
    e.isMain:SetPoint("TOPLEFT", LX - 6, -104)
    local ml = label(e, "Main character (unchecked = alt)")
    ml:SetPoint("LEFT", e.isMain, "RIGHT", 2, 0)

    row(-134, "Availability")
    e.note = editBox(e, 240)
    e.note:SetMaxLetters(Core.MAX_NOTE_LEN)
    e.note:SetPoint("TOPLEFT", LX, -134)

    e.save = button(e, "Save + Share", 110)
    e.save:SetPoint("TOPLEFT", LX - 6, -164)
    e.save:SetScript("OnClick", doSaveProfile)

    e.error = label(e, "", "GameFontRedSmall")
    e.error:SetPoint("TOPLEFT", 0, -194)
    e.error:SetWidth(330)
    e.error:SetJustifyH("LEFT")
    return e
end

local function buildProfileFrame()
    local ok, frame = pcall(CreateFrame, "Frame", "CommuniRaidProfileFrame", UIParent, "BasicFrameTemplateWithInset")
    if not ok then
        frame = CreateFrame("Frame", "CommuniRaidProfileFrame", UIParent)
        local bg = frame:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        setColor(bg, 0, 0, 0, 0.85)
        frame.title = label(frame, "", "GameFontNormal")
        frame.title:SetPoint("TOP", 0, -6)
    end
    profileFrame = frame
    frame:SetSize(360, 270)
    frame:SetPoint("CENTER", 0, 40)
    frame:SetFrameStrata("DIALOG")
    frame:SetToplevel(true) -- in front of the main frame when both are open
    frame:SetFrameLevel(20)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
    frame:Hide()
    tinsert(UISpecialFrames, "CommuniRaidProfileFrame")

    frame.view = label(frame, "", "GameFontHighlight")
    frame.view:SetPoint("TOPLEFT", 14, -34)
    frame.view:SetSize(330, 220)
    frame.view:SetJustifyH("LEFT")
    frame.view:SetJustifyV("TOP")

    frame.edit = buildProfileEditor(frame)
end

-- Editor for the current player's own profile.
function UI.ShowProfileEditor()
    if not profileFrame then
        buildProfileFrame()
    end
    profileMode = "edit"
    local values = Logic.ProfileFormValues(Core:GetProfile(Core:GetPlayerFullName()),
        UnitClass and (UnitClass("player")))
    local e = profileFrame.edit
    e.class:SetText(values.class)
    e.spec:SetText(values.spec)
    e.itemLevel:SetText(values.itemLevel)
    e.isMain:SetChecked(values.isMain)
    e.note:SetText(values.availabilityNote)
    e.error:SetText("")
    selectProfileRole(values.role)
    setProfileTitle("My Profile")
    profileFrame.view:Hide()
    e:Show()
    profileFrame:Show()
end

-- Read-only view of the cached profile for name ("No profile data yet" if none).
function UI.ShowProfile(name)
    if not profileFrame then
        buildProfileFrame()
    end
    profileMode = name
    setProfileTitle("Profile - " .. name)
    profileFrame.edit:Hide()
    profileFrame.view:Show()
    profileFrame:Show()
    refreshProfileView()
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
    local myProfile = button(main, "My Profile", 100)
    myProfile:SetPoint("TOPRIGHT", -12, -30)
    myProfile:SetScript("OnClick", UI.ShowProfileEditor)

    buildWeek(main)

    main.roster = label(main, "", "GameFontHighlightSmall")
    main.roster:SetPoint("TOPLEFT", main, "TOPLEFT", 14, DETAIL_TOP)
    main.roster:SetSize(380, ROSTER_TEXT_H)
    main.roster:SetJustifyH("LEFT")
    main.roster:SetJustifyV("TOP")

    main.players = buildPlayers(main)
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

Core:OnChange(function(kind)
    Refresh()
    if kind == "PlayerProfile" then
        refreshProfileView()
    end
end)

SLASH_COMMUNIRAID1 = "/craid"
SLASH_COMMUNIRAID2 = "/communiraid"
SlashCmdList["COMMUNIRAID"] = function(msg)
    local cmd, arg = Logic.ParseSlashCommand(msg)
    if cmd == "toggle" then
        UI.Toggle()
    elseif cmd == "profile" then
        if arg then
            UI.ShowProfile(arg)
        else
            UI.ShowProfileEditor()
        end
    else
        say("usage: /craid (calendar), /craid profile (edit yours), /craid profile <name> (view)")
    end
end
