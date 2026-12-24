# CommuniRaid

LFG replacement for WoW: Forever — schedule raids on a calendar, sign up by role,
track raid progress, and review raids/players. Addon-only: no backend server,
data propagates via a Wuber-style addon-message gossip relay (see DESIGN.md).

**Status: pre-alpha / scaffold.** Phase 1 (Comm + Calendar + Signup) not yet implemented.

## Phases
1. Comm protocol + Calendar + Signup (core LFG replacement)
2. Player Profiles
3. Raid Progress tracking
4. Reviews (abuse-gated)

## Known limitation
No backend means no persistence beyond gossip range: profiles, signups, progress
and reviews only exist on a client if it heard (directly or via relay) a broadcast
while online. See DESIGN.md for the full data model and protocol.

## License
GPL-3.0 (matches the Wuber precedent this design is modeled on).
