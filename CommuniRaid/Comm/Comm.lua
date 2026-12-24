-- CommuniRaid Comm.lua
-- Addon-message gossip + relay layer (Wuber-style). Placeholder for Phase 1.
-- Prefix, chunking/reassembly, record validation gate: see DESIGN.md section 3.

CommuniRaid = CommuniRaid or {}
CommuniRaid.Comm = {}

local PREFIX = "CRAID"
-- TODO Phase 1: RegisterAddonMessagePrefix(PREFIX), LibSerialize/LibDeflate chunking,
-- relay with dedup-by-hash and depth cap, author-signature validation per record type.
