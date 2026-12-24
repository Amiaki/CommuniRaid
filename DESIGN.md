# CommuniRaid — Raid Scheduling & LFG Addon (WoW: Forever)
Design doc v0.1 — addon-only, no backend, gossip-propagated (Wuber-style)

## 1. Constraints from the chosen architecture
- No server. All data lives in `SavedVariables` + whatever gets gossiped to you over addon messages while you're online.
- Nothing is authoritative. Any client can lie (fake reviews, fake progress, fake signups). Mitigate with corroboration, not trust.
- Addon messages cap at ~255 bytes and only reach players sharing a channel/zone with you — need relay to cross WoW Forever's hidden layers, same trick Wuber uses.
- Calendar events, profiles, progress, reviews you haven't personally witnessed a broadcast for simply don't exist locally until you hear one. First login after a long break = stale/empty state until gossip catches up.

## 2. Data model (all structs versioned, all gossiped + cached in SavedVariables)

**PlayerProfile**
- `name-realm`, class/spec, item level, main/alt flag, roles (tank/heal/dps), availability note (free text, short), last-seen timestamp.
- Self-published only (you broadcast your own profile). Others cache what they've heard.

**RaidEvent**
- `eventId` (GUID: creator-name + epoch), raidName (instance), difficulty, day/time (server time, epoch-based not "Tuesday" to survive timezone/DST drift), leader, roster slots (tank/heal/dps counts), description, recurring flag (weekly template id).
- Published/updated only by the leader (`leader == author` check on receipt, else drop/flag as spoofed).

**Signup**
- `eventId`, player, role, status (signed up / tentative / declined), timestamp.
- Published by the signing player, referencing an eventId they hold. Leader's own gossiped roster snapshot is the tie-breaker display if conflicting signups arrive.

**RaidProgress**
- player (or guild/group), raidName, difficulty, bossesKilled[], lastUpdated.
- Self-published ("I killed X"). Flag entries with no corroborating witness broadcast as unverified in UI.

**Review**
- subject (player), author, raidEventId (ties review to a specific event — no event ref = reject), rating, short tag (e.g. "no-show", "great tank"), timestamp.
- Highest-abuse surface. Mitigations:
  - Only accept a review if the author shows up in that event's gossiped roster/signup set.
  - One review per (author, subject, eventId).
  - Display aggregate + corroboration count, never a single anonymous rating; surface reviewer identity, never anonymize.
  - Rate-limit locally: ignore >N reviews/hour from one author.

## 3. Comm layer (Core of the whole addon)
- `RegisterAddonMessagePrefix("MUSTER")`, chunked serialization via LibSerialize + LibDeflate (standard Ace stack) to fit the 255-byte cap, reassembled by message id + chunk index, with a short TTL to drop incomplete sets.
- Broadcast channel: same approach as Wuber — default to a channel that's actually populated (GUILD when in one, else a joined custom channel), plus **mandatory relay**: every client rebroadcasts every *valid, newly-seen* record it receives (dedup by content hash) so data hops across layers/zones the way Wuber's driver list does. Relay depth cap + per-record cooldown to avoid storms.
- Every record carries: `recordType, schemaVersion, authorName, contentHash, timestamp`. Receiver validates author == required signer for that record type (leader for RaidEvent, self for Profile/Progress, participant for Signup/Review) before accepting or relaying.
- Conflict resolution: last-write-wins by timestamp per (recordId, field-set), never merge partial edits blindly.

## 4. Modules
- **Core.lua** — addon lifecycle, SavedVariables schema/versioning + migration.
- **Comm.lua** — prefix registration, chunking/reassembly, relay logic, record validation gate.
- **Calendar.lua** — month/week calendar view, create/edit RaidEvent (leader only), recurring templates.
- **Signup.lua** — roster view per event, role-slot counts, bench/waitlist.
- **Profile.lua** — self profile editor, cached-profile viewer/tooltip.
- **Progress.lua** — per-raid boss checklist, self-report UI, corroboration display.
- **Reviews.lua** — post-raid review prompt (leader can trigger "rate this raid" to attendees), aggregate display, abuse gates from §2.
- **UI/** — LibDBIcon minimap button, main frame with tabs (Calendar / Profiles / Progress / Reviews), tooltip hooks on unit frames showing cached profile+rating.
- **Config.lua** — AceConfig options (channel choice, relay on/off, notification settings).

## 5. Phased milestones
1. **Comm + Calendar + Signup** — core gossip protocol, create/view/signup for raid events. This alone is a usable LFG replacement.
2. **Profiles** — self-publish profile, cached viewer, unit-frame tooltip integration.
3. **Raid Progress** — self-report boss kills, corroboration counter.
4. **Reviews** — post-raid rating flow + abuse mitigations, aggregate display.

Each phase: interface 16001, `CommuniRaid_Forever.toc`, package test opens the ZIP and checks TOC+version, ship to CurseForge/Wago/WoWInterface per the addon-hosts workflow pattern already proven on Wuber.

## 6. Open risks to flag to the owner before/while building
- Reviews are gossip-only and spoofable in principle (fake accounts, collusion with a fake "event"). The corroboration gate reduces but doesn't eliminate this — worth a clear in-UI disclaimer ("community-reported, unverified").
- No cross-session durability: a player who reinstalls or has an addon outage loses their local cache; it's rebuilt from gossip, not restored.
- Naming: "CommuniRaid" is a placeholder — confirm before scaffolding the repo/TOC/CurseForge listing.
