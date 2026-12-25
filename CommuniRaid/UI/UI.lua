-- CommuniRaid UI.lua
-- Main frame: 7-day calendar, roster detail + signup buttons, and the leader's
-- Create Event form. A separate Profile frame edits the player's own profile
-- or shows someone else's cached one. A Progress frame holds the player's own
-- boss checklist or a read-only view of someone else's self-reported progress.
-- A Reviews frame holds the "rate this raid" form or a read-only view of the
-- community-reported reviews about a player.
-- Hand-rolled CreateFrame widgets, no libraries.
-- Decisions about what to show live in UILogic.lua so they can be tested
-- outside the client; this file only builds and fills widgets.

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

local progressFrame   -- created lazily
local progressMode    -- "mine", or the name of the player being viewed
local progressPage = 1
local knownRaidIndex = 0 -- position in Logic.KnownRaids for the < > picker
local CHECKLIST_ROWS = 10
local PROGRESS_VIEW_LINES = 20

local reviewsFrame    -- created lazily
local reviewsMode     -- "rate", or the name of the player being viewed
local reviewsPage = 1 -- page of the viewer text, or of the subject buttons
local rateEventId     -- event picked in the rate form
local rateSubject     -- "name-realm" picked in the rate form
local rateRating      -- 1..5 picked in the rate form
local SUBJECT_COLS, SUBJECT_ROWS = 2, 6
local REVIEW_VIEW_LINES = 20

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
        main.actions.rate:SetShown(Logic.CanRateEvent(roster, Core:GetPlayerFullName(), time()))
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
    -- Shown once the event has started, to players signed up for it.
    a.rate = button(a, "Rate this raid", 118)
    a.rate:SetPoint("TOPLEFT", 248, -54)
    a.rate:SetScript("OnClick", function()
        if selectedEventId then UI.ShowRateRaid(selectedEventId) end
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
    for _, line in ipairs(Logic.FormatProgressSummary(Core:GetProgressForPlayer(name))) do
        GameTooltip:AddLine(line, 1, 0.82, 0, true)
    end
    for _, line in ipairs(Logic.FormatReviewSummary(Core:GetReviewAggregate(name))) do
        GameTooltip:AddLine(line, 0.6, 0.8, 1, true)
    end
    GameTooltip:Show()
end

-- Roster players as buttons under the roster text: hover for the cached
-- profile and progress summary, click to open the profile in the Profile frame.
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
    for _, summary in ipairs({
        Logic.FormatProgressSummary(Core:GetProgressForPlayer(profileMode)),
        Logic.FormatReviewSummary(Core:GetReviewAggregate(profileMode)),
    }) do
        if #summary > 0 then
            lines[#lines + 1] = ""
            for _, line in ipairs(summary) do lines[#lines + 1] = line end
        end
    end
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
    frame:SetSize(360, 300)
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
    frame.view:SetSize(330, 226)
    frame.view:SetJustifyH("LEFT")
    frame.view:SetJustifyV("TOP")

    frame.progress = button(frame, "Raid Progress", 120)
    frame.progress:SetPoint("BOTTOMLEFT", 12, 10)
    frame.progress:SetScript("OnClick", function()
        if profileMode ~= "edit" then UI.ShowProgress(profileMode) end
    end)
    frame.reviews = button(frame, "Reviews", 120)
    frame.reviews:SetPoint("LEFT", frame.progress, "RIGHT", 6, 0)
    frame.reviews:SetScript("OnClick", function()
        if profileMode ~= "edit" then UI.ShowReviews(profileMode) end
    end)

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
    profileFrame.progress:Hide()
    profileFrame.reviews:Hide()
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
    profileFrame.progress:Show()
    profileFrame.reviews:Show()
    profileFrame:Show()
    refreshProfileView()
end

---------------------------------------------------------------------------
-- Progress frame
---------------------------------------------------------------------------

local function setProgressTitle(text)
    if progressFrame.TitleText then
        progressFrame.TitleText:SetText(text)
    else
        progressFrame.title:SetText(text)
    end
end

local function readProgressForm()
    local m = progressFrame.mine
    return { raidName = m.raidName:GetText(), difficulty = m.difficulty:GetText(), bossName = m.boss:GetText() }
end

local function refreshChecklist()
    local m = progressFrame.mine
    local form = readProgressForm()
    local raidName, difficulty = Logic.Trim(form.raidName), Logic.Trim(form.difficulty)
    local rows = {}
    if raidName ~= "" and difficulty ~= "" then
        rows = Logic.BossChecklist(raidName, difficulty, Core:GetPlayerFullName())
    end
    local items, page, pageCount = Logic.Page(rows, progressPage, CHECKLIST_ROWS)
    progressPage = page
    local now = time()
    for i, b in ipairs(m.rows) do
        local row = items[i]
        b.row = row
        if row then
            b.text:SetText(Logic.FormatChecklistRow(row, now))
            if row.killed then b.text:SetTextColor(0.5, 1, 0.5) else b.text:SetTextColor(1, 1, 1) end
            b:Show()
        else
            b:Hide()
        end
    end
    m.empty:SetText(#rows == 0 and "No bosses reported for this raid yet. Type a boss below to add one." or "")
    m.pageText:SetText(pageCount > 1 and (page .. "/" .. pageCount) or "")
    m.prev:SetShown(pageCount > 1)
    m.next:SetShown(pageCount > 1)
end

local function refreshProgressView()
    local v = progressFrame.view
    local lines = Logic.FormatProgressLines(progressMode, Core:GetProgressForPlayer(progressMode), time())
    local items, page, pageCount = Logic.Page(lines, progressPage, PROGRESS_VIEW_LINES)
    progressPage = page
    v.text:SetText(table.concat(items, "\n"))
    v.pageText:SetText(pageCount > 1 and (page .. "/" .. pageCount) or "")
    v.prev:SetShown(pageCount > 1)
    v.next:SetShown(pageCount > 1)
end

local function refreshProgress()
    if not (progressFrame and progressFrame:IsShown()) then
        return
    end
    if progressMode == "mine" then
        refreshChecklist()
    else
        refreshProgressView()
    end
end

local function doReportProgress(bossName)
    local m = progressFrame.mine
    local form = readProgressForm()
    form.bossName = bossName or form.bossName
    local report, err = Logic.BuildProgressReport(form)
    if not report then
        m.error:SetText(err)
        return
    end
    local name, sentOrReason = Core:ReportProgress(report.raidName, report.difficulty, report.bossName)
    if not name then
        m.error:SetText(tostring(sentOrReason))
        return
    end
    m.error:SetText("")
    if not bossName then m.boss:SetText("") end
    if not sentOrReason then
        say("progress saved locally; not broadcast (no guild/group channel).")
    end
    refreshProgress()
end

local function pickKnownRaid(delta)
    local raids = Logic.KnownRaids(Core:GetUpcomingEvents(), Core:GetAllProgress())
    if #raids == 0 then
        progressFrame.mine.error:SetText("No raids known yet from events or progress; type one.")
        return
    end
    knownRaidIndex = (knownRaidIndex + delta - 1) % #raids + 1
    local r = raids[knownRaidIndex]
    local m = progressFrame.mine
    m.raidName:SetText(r.raidName)
    m.difficulty:SetText(r.difficulty)
    m.picked:SetText(knownRaidIndex .. "/" .. #raids)
    m.error:SetText("")
    progressPage = 1
    refreshChecklist()
end

local function pager(parent, onPrev, onNext)
    local nextBtn = button(parent, ">", 22, 16)
    nextBtn:SetPoint("BOTTOMRIGHT", 0, 0)
    local text = label(parent, "", "GameFontHighlightSmall")
    text:SetPoint("RIGHT", nextBtn, "LEFT", -4, 0)
    local prev = button(parent, "<", 22, 16)
    prev:SetPoint("RIGHT", text, "LEFT", -4, 0)
    prev:SetScript("OnClick", onPrev)
    nextBtn:SetScript("OnClick", onNext)
    parent.prev, parent.next, parent.pageText = prev, nextBtn, text
end

local function buildChecklist(parent)
    local m = CreateFrame("Frame", nil, parent)
    m:SetPoint("TOPLEFT", 14, -34)
    m:SetSize(412, 400)
    local LX = 70

    local function row(y, text)
        local l = label(m, text)
        l:SetPoint("TOPLEFT", 0, y - 4)
    end

    local function onFormChanged(_, userInput)
        if userInput then
            progressPage = 1
            refreshChecklist()
        end
    end

    row(0, "Raid")
    m.raidName = editBox(m, 180)
    m.raidName:SetMaxLetters(Core.MAX_RAID_NAME_LEN)
    m.raidName:SetPoint("TOPLEFT", LX, 0)
    m.raidName:SetScript("OnTextChanged", onFormChanged)
    local prevRaid = button(m, "<", 22, 20)
    prevRaid:SetPoint("LEFT", m.raidName, "RIGHT", 6, 0)
    prevRaid:SetScript("OnClick", function() pickKnownRaid(-1) end)
    local nextRaid = button(m, ">", 22, 20)
    nextRaid:SetPoint("LEFT", prevRaid, "RIGHT", 2, 0)
    nextRaid:SetScript("OnClick", function() pickKnownRaid(1) end)
    m.picked = label(m, "known raids", "GameFontDisableSmall")
    m.picked:SetPoint("LEFT", nextRaid, "RIGHT", 6, 0)

    row(-26, "Difficulty")
    m.difficulty = editBox(m, 100)
    m.difficulty:SetMaxLetters(Core.MAX_DIFFICULTY_LEN)
    m.difficulty:SetPoint("TOPLEFT", LX, -26)
    m.difficulty:SetScript("OnTextChanged", onFormChanged)

    local heading = label(m, "Your kills (click an unticked boss to report it):", "GameFontNormalSmall")
    heading:SetPoint("TOPLEFT", 0, -56)

    m.rows = {}
    for i = 1, CHECKLIST_ROWS do
        local b = CreateFrame("Button", nil, m)
        b:SetSize(412, 18)
        b:SetPoint("TOPLEFT", 0, -72 - (i - 1) * 19)
        b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("LEFT", 3, 0)
        b.text:SetPoint("RIGHT", -3, 0)
        b.text:SetJustifyH("LEFT")
        b:SetScript("OnClick", function(self)
            if self.row and not self.row.killed then doReportProgress(self.row.boss) end
        end)
        b:Hide()
        m.rows[i] = b
    end
    m.empty = label(m, "", "GameFontDisableSmall")
    m.empty:SetPoint("TOPLEFT", 0, -76)

    local pageHolder = CreateFrame("Frame", nil, m)
    pageHolder:SetPoint("TOPRIGHT", 0, -56)
    pageHolder:SetSize(90, 16)
    pager(pageHolder,
        function() progressPage = progressPage - 1; refreshChecklist() end,
        function() progressPage = progressPage + 1; refreshChecklist() end)
    m.prev, m.next, m.pageText = pageHolder.prev, pageHolder.next, pageHolder.pageText

    local addY = -72 - CHECKLIST_ROWS * 19 - 8
    row(addY, "Boss")
    m.boss = editBox(m, 180)
    m.boss:SetMaxLetters(Core.MAX_BOSS_NAME_LEN)
    m.boss:SetPoint("TOPLEFT", LX, addY)
    m.boss:SetScript("OnEnterPressed", function(self) self:ClearFocus(); doReportProgress() end)
    local add = button(m, "Mark Killed", 100)
    add:SetPoint("LEFT", m.boss, "RIGHT", 8, 0)
    add:SetScript("OnClick", function() doReportProgress() end)

    m.error = label(m, "", "GameFontRedSmall")
    m.error:SetPoint("TOPLEFT", 0, addY - 26)
    m.error:SetWidth(412)
    m.error:SetJustifyH("LEFT")

    local note = label(m, "Your kills are shared as " .. Logic.PROGRESS_DISCLAIMER:lower() .. " "
        .. Logic.RECENT_NOTE, "GameFontDisableSmall")
    note:SetPoint("TOPLEFT", 0, addY - 44)
    note:SetWidth(412)
    note:SetJustifyH("LEFT")
    return m
end

local function buildProgressView(parent)
    local v = CreateFrame("Frame", nil, parent)
    v:SetPoint("TOPLEFT", 14, -34)
    v:SetSize(412, 400)
    v.text = label(v, "", "GameFontHighlightSmall")
    v.text:SetPoint("TOPLEFT", 0, 0)
    v.text:SetSize(412, 376)
    v.text:SetJustifyH("LEFT")
    v.text:SetJustifyV("TOP")
    pager(v,
        function() progressPage = progressPage - 1; refreshProgressView() end,
        function() progressPage = progressPage + 1; refreshProgressView() end)
    return v
end

local function buildProgressFrame()
    local ok, frame = pcall(CreateFrame, "Frame", "CommuniRaidProgressFrame", UIParent, "BasicFrameTemplateWithInset")
    if not ok then
        frame = CreateFrame("Frame", "CommuniRaidProgressFrame", UIParent)
        local bg = frame:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        setColor(bg, 0, 0, 0, 0.85)
        frame.title = label(frame, "", "GameFontNormal")
        frame.title:SetPoint("TOP", 0, -6)
    end
    progressFrame = frame
    frame:SetSize(440, 450)
    frame:SetPoint("CENTER", 60, 20)
    frame:SetFrameStrata("DIALOG")
    frame:SetToplevel(true)
    frame:SetFrameLevel(20)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
    frame:Hide()
    tinsert(UISpecialFrames, "CommuniRaidProgressFrame")

    frame.mine = buildChecklist(frame)
    frame.view = buildProgressView(frame)
end

-- The current player's boss checklist.
function UI.ShowProgressEditor()
    if not progressFrame then
        buildProgressFrame()
    end
    progressMode = "mine"
    progressPage = 1
    progressFrame.mine.error:SetText("")
    setProgressTitle("My Raid Progress")
    progressFrame.view:Hide()
    progressFrame.mine:Show()
    progressFrame:Show()
    if progressFrame.mine.raidName:GetText() == "" then
        pickKnownRaid(1) -- prefill from events/progress when any are known
        progressFrame.mine.error:SetText("")
    end
    refreshProgress()
end

-- Read-only view of name's self-reported progress.
function UI.ShowProgress(name)
    if not progressFrame then
        buildProgressFrame()
    end
    progressMode = name
    progressPage = 1
    setProgressTitle("Raid Progress - " .. name .. " (self-reported)")
    progressFrame.mine:Hide()
    progressFrame.view:Show()
    progressFrame:Show()
    refreshProgress()
end

---------------------------------------------------------------------------
-- Reviews frame
---------------------------------------------------------------------------

local function setReviewsTitle(text)
    if reviewsFrame.TitleText then
        reviewsFrame.TitleText:SetText(text)
    else
        reviewsFrame.title:SetText(text)
    end
end

local function selectRating(n)
    rateRating = n
    for i, b in ipairs(reviewsFrame.rate.ratingButtons) do
        if i == n then b:LockHighlight() else b:UnlockHighlight() end
    end
end

-- Events the player can rate, and the index of rateEventId among them (the
-- first one if it is not there).
local function reviewableEvents()
    local events = Logic.ReviewableEvents(Core:GetAllEvents(), Core:GetPlayerFullName(), time())
    for i, ev in ipairs(events) do
        if ev.eventId == rateEventId then return events, i end
    end
    rateEventId = events[1] and events[1].eventId
    return events, 1
end

local function refreshRate()
    local r = reviewsFrame.rate
    local events, index = reviewableEvents()
    local subjects = {}
    if rateEventId then
        r.event:SetText(Logic.FormatEventLabel(events[index]))
        r.picked:SetText(index .. "/" .. #events)
        subjects = Logic.ReviewSubjects(Core:GetSignupsForEvent(rateEventId), Core:GetPlayerFullName())
    else
        r.event:SetText("No raid to rate yet: you need to be signed up for a raid that has started.")
        r.picked:SetText("")
    end
    local stillListed = false
    for _, s in ipairs(subjects) do
        if s.name == rateSubject then stillListed = true end
    end
    if not stillListed then rateSubject = nil end

    local items, page, pageCount = Logic.Page(subjects, reviewsPage, #r.subjects)
    reviewsPage = page
    for i, b in ipairs(r.subjects) do
        local s = items[i]
        b.subject = s and s.name
        if s then
            b.text:SetText(s.name .. " (" .. s.note .. ")" .. (s.rated and (" - you: " .. s.rated) or ""))
            if s.name == rateSubject then b:LockHighlight() else b:UnlockHighlight() end
            b:Show()
        else
            b:Hide()
        end
    end
    r.empty:SetText(rateEventId and #subjects == 0 and "Nobody else is signed up for this raid." or "")
    r.pageText:SetText(pageCount > 1 and (page .. "/" .. pageCount) or "")
    r.prev:SetShown(pageCount > 1)
    r.next:SetShown(pageCount > 1)
    r.submit:SetEnabled(rateEventId ~= nil)
end

local function refreshReviewsView()
    local v = reviewsFrame.view
    local lines = Logic.FormatReviewLines(reviewsMode, Core:GetReviewAggregate(reviewsMode),
        Core:GetReviewsForPlayer(reviewsMode), time())
    local items, page, pageCount = Logic.Page(lines, reviewsPage, REVIEW_VIEW_LINES)
    reviewsPage = page
    v.text:SetText(table.concat(items, "\n"))
    v.pageText:SetText(pageCount > 1 and (page .. "/" .. pageCount) or "")
    v.prev:SetShown(pageCount > 1)
    v.next:SetShown(pageCount > 1)
end

local function refreshReviews()
    if not (reviewsFrame and reviewsFrame:IsShown()) then
        return
    end
    if reviewsMode == "rate" then
        refreshRate()
    else
        refreshReviewsView()
    end
end

local function doSubmitReview()
    local r = reviewsFrame.rate
    local review, err = Logic.BuildReview({ subject = rateSubject, rating = rateRating, tag = r.tag:GetText() })
    if not (review and rateEventId) then
        r.error:SetText(err or "pick a raid")
        return
    end
    local done, sentOrReason = Core:SubmitReview(review.subject, rateEventId, review.rating, review.tag)
    if not done then
        r.error:SetText(tostring(sentOrReason))
        return
    end
    r.error:SetText("")
    r.tag:SetText("")
    selectRating(nil)
    if not sentOrReason then
        say("review saved locally; not broadcast (no guild/group channel).")
    end
    refreshRate()
end

local function pickRateEvent(delta)
    local events, index = reviewableEvents()
    if #events == 0 then
        return
    end
    rateEventId = events[(index + delta - 1) % #events + 1].eventId
    rateSubject = nil
    reviewsPage = 1
    reviewsFrame.rate.error:SetText("")
    refreshRate()
end

local function buildRateForm(parent)
    local r = CreateFrame("Frame", nil, parent)
    r:SetPoint("TOPLEFT", 14, -34)
    r:SetSize(412, 400)
    local LX = 70

    local function row(y, text)
        local l = label(r, text)
        l:SetPoint("TOPLEFT", 0, y - 4)
    end

    row(0, "Raid")
    local prevEvent = button(r, "<", 22, 20)
    prevEvent:SetPoint("TOPLEFT", LX - 6, 0)
    prevEvent:SetScript("OnClick", function() pickRateEvent(-1) end)
    local nextEvent = button(r, ">", 22, 20)
    nextEvent:SetPoint("LEFT", prevEvent, "RIGHT", 2, 0)
    nextEvent:SetScript("OnClick", function() pickRateEvent(1) end)
    r.picked = label(r, "", "GameFontDisableSmall")
    r.picked:SetPoint("LEFT", nextEvent, "RIGHT", 6, 0)
    r.event = label(r, "", "GameFontHighlightSmall")
    r.event:SetPoint("TOPLEFT", 0, -24)
    r.event:SetWidth(412)
    r.event:SetJustifyH("LEFT")

    local heading = label(r, "Who (the leader and players signed up):", "GameFontNormalSmall")
    heading:SetPoint("TOPLEFT", 0, -46)
    local pageHolder = CreateFrame("Frame", nil, r)
    pageHolder:SetPoint("TOPRIGHT", 0, -46)
    pageHolder:SetSize(90, 16)
    pager(pageHolder,
        function() reviewsPage = reviewsPage - 1; refreshRate() end,
        function() reviewsPage = reviewsPage + 1; refreshRate() end)
    r.prev, r.next, r.pageText = pageHolder.prev, pageHolder.next, pageHolder.pageText

    local subjectW = 412 / SUBJECT_COLS
    r.subjects = {}
    for i = 1, SUBJECT_COLS * SUBJECT_ROWS do
        local col, rowN = (i - 1) % SUBJECT_COLS, math.floor((i - 1) / SUBJECT_COLS)
        local b = CreateFrame("Button", nil, r)
        b:SetSize(subjectW - 4, 18)
        b:SetPoint("TOPLEFT", col * subjectW, -64 - rowN * 20)
        b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("LEFT", 3, 0)
        b.text:SetPoint("RIGHT", -3, 0)
        b.text:SetJustifyH("LEFT")
        b:SetScript("OnClick", function(self)
            rateSubject = self.subject
            r.error:SetText("")
            refreshRate()
        end)
        b:Hide()
        r.subjects[i] = b
    end
    r.empty = label(r, "", "GameFontDisableSmall")
    r.empty:SetPoint("TOPLEFT", 0, -68)

    local y = -64 - SUBJECT_ROWS * 20 - 8
    row(y, "Rating")
    r.ratingButtons = {}
    for i = Core.MIN_RATING, Core.MAX_RATING do
        local b = button(r, tostring(i), 30)
        b:SetPoint("TOPLEFT", LX - 6 + (i - 1) * 34, y)
        b:SetScript("OnClick", function() selectRating(i) end)
        r.ratingButtons[i] = b
    end

    row(y - 28, "Tag")
    r.tag = editBox(r, 240)
    r.tag:SetMaxLetters(Core.MAX_TAG_LEN)
    r.tag:SetPoint("TOPLEFT", LX, y - 28)
    local hint = label(r, "optional", "GameFontDisableSmall")
    hint:SetPoint("LEFT", r.tag, "RIGHT", 6, 0)

    r.submit = button(r, "Submit Review", 120)
    r.submit:SetPoint("TOPLEFT", LX - 6, y - 56)
    r.submit:SetScript("OnClick", doSubmitReview)

    r.error = label(r, "", "GameFontRedSmall")
    r.error:SetPoint("TOPLEFT", 0, y - 84)
    r.error:SetWidth(412)
    r.error:SetJustifyH("LEFT")

    local note = label(r, "Your review is shared with your name on it. Reviewing the same player for the"
        .. " same raid again replaces your earlier review. Reviews are " .. Logic.REVIEW_DISCLAIMER:lower(),
        "GameFontDisableSmall")
    note:SetPoint("TOPLEFT", 0, y - 104)
    note:SetWidth(412)
    note:SetJustifyH("LEFT")
    return r
end

local function buildReviewsView(parent)
    local v = CreateFrame("Frame", nil, parent)
    v:SetPoint("TOPLEFT", 14, -34)
    v:SetSize(412, 400)
    v.text = label(v, "", "GameFontHighlightSmall")
    v.text:SetPoint("TOPLEFT", 0, 0)
    v.text:SetSize(412, 376)
    v.text:SetJustifyH("LEFT")
    v.text:SetJustifyV("TOP")
    pager(v,
        function() reviewsPage = reviewsPage - 1; refreshReviewsView() end,
        function() reviewsPage = reviewsPage + 1; refreshReviewsView() end)
    return v
end

local function buildReviewsFrame()
    local ok, frame = pcall(CreateFrame, "Frame", "CommuniRaidReviewsFrame", UIParent, "BasicFrameTemplateWithInset")
    if not ok then
        frame = CreateFrame("Frame", "CommuniRaidReviewsFrame", UIParent)
        local bg = frame:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        setColor(bg, 0, 0, 0, 0.85)
        frame.title = label(frame, "", "GameFontNormal")
        frame.title:SetPoint("TOP", 0, -6)
    end
    reviewsFrame = frame
    frame:SetSize(440, 450)
    frame:SetPoint("CENTER", 100, 0)
    frame:SetFrameStrata("DIALOG")
    frame:SetToplevel(true)
    frame:SetFrameLevel(20)
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
    frame:Hide()
    tinsert(UISpecialFrames, "CommuniRaidReviewsFrame")

    frame.rate = buildRateForm(frame)
    frame.view = buildReviewsView(frame)
end

-- "Rate this raid": review another participant of a raid the player was
-- signed up for. eventId preselects that raid if it can be rated.
function UI.ShowRateRaid(eventId)
    if not reviewsFrame then
        buildReviewsFrame()
    end
    if eventId and eventId ~= rateEventId then
        rateEventId = eventId
        rateSubject = nil
    end
    reviewsMode = "rate"
    reviewsPage = 1
    reviewsFrame.rate.error:SetText("")
    selectRating(rateRating)
    setReviewsTitle("Rate a Raid")
    reviewsFrame.view:Hide()
    reviewsFrame.rate:Show()
    reviewsFrame:Show()
    refreshReviews()
end

-- Read-only view of the community-reported reviews about name.
function UI.ShowReviews(name)
    if not reviewsFrame then
        buildReviewsFrame()
    end
    reviewsMode = name
    reviewsPage = 1
    setReviewsTitle("Reviews - " .. name .. " (community-reported)")
    reviewsFrame.rate:Hide()
    reviewsFrame.view:Show()
    reviewsFrame:Show()
    refreshReviews()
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
    local myProgress = button(main, "My Progress", 100)
    myProgress:SetPoint("RIGHT", myProfile, "LEFT", -6, 0)
    myProgress:SetScript("OnClick", UI.ShowProgressEditor)
    local rateRaid = button(main, "Rate a Raid", 100)
    rateRaid:SetPoint("RIGHT", myProgress, "LEFT", -6, 0)
    rateRaid:SetScript("OnClick", function() UI.ShowRateRaid() end)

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
    if kind == "PlayerProfile" or kind == "RaidProgress" or kind == "Review" then
        refreshProfileView()
    end
    if kind == "RaidProgress" then
        refreshProgress()
    end
    if kind == "Review" or kind == "RaidEvent" or kind == "Signup" then
        refreshReviews() -- the rate form depends on events and rosters too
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
    elseif cmd == "progress" then
        if arg then
            UI.ShowProgress(arg)
        else
            UI.ShowProgressEditor()
        end
    elseif cmd == "rate" then
        UI.ShowRateRaid()
    elseif cmd == "reviews" then
        UI.ShowReviews(arg or Core:GetPlayerFullName())
    else
        say("usage: /craid (calendar), /craid profile [name], /craid progress [name] (yours, or view),"
            .. " /craid rate, /craid reviews [name]")
    end
end
