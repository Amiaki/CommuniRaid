-- CommuniRaid Core.lua
-- Addon lifecycle, SavedVariables schema/versioning + migration.
-- See DESIGN.md for data model.

CommuniRaid = CommuniRaid or {}
CommuniRaid.SCHEMA_VERSION = 1

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:SetScript("OnEvent", function(self, event, addonName)
    if event == "ADDON_LOADED" and addonName == "CommuniRaid" then
        CommuniRaidDB = CommuniRaidDB or { schemaVersion = CommuniRaid.SCHEMA_VERSION, profiles = {}, events = {}, signups = {}, progress = {}, reviews = {} }
    end
end)
