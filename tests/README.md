# CommuniRaid tests

## Comm layer logic tests

From the repo root:

```sh
lua5.1 tests/run_comm_tests.lua
```

The script exits 0 when every test passes and 1 when any test fails.

`run_comm_tests.lua` loads `CommuniRaid/Comm/Comm.lua` once for each simulated
client, each in its own globals environment. It mocks `CreateFrame`, the event
loop, `C_ChatInfo.RegisterAddonMessagePrefix` / `SendAddonMessage`,
`C_Timer.After` (driven by a fake clock), `IsInGuild` / `IsInGroup` / `IsInRaid`,
`UnitName` and `time`. A fake network sends each addon message to every client
on the same channel, including the sender, the way GUILD messages echo back.

What it covers:
- serializer round-trip (including delimiter and control characters), deterministic output, and rejection of malformed input
- chunking and reassembly, including records that need 3+ chunks, out-of-order chunks, and dropping incomplete sets after the TTL
- channel selection, and Broadcast skipping the send when the player has no channel
- the validation gate: required fields, contentHash integrity, and the RaidEvent `authorName == leader` rule
- dedup by contentHash, the bounded seen-hash table, the relay hop cap, and gossip that stops on its own

**This is a logic-only harness.** It does not show that the addon works in game.
No real WoW: Forever client is available in this environment, so the following
are untested and need a separate in-client check:
- real `CHAT_MSG_ADDON` sender name formats
- server-side addon message throttling and dropped chunks
- prefix registration limits
- TOC loading on interface 16001
