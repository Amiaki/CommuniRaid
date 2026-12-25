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
- the validation gate: required fields, contentHash integrity, the RaidEvent `authorName == leader` rule, the PlayerProfile `authorName == playerName` rule, the RaidProgress `authorName == player` rule, and the Review `authorName == author` / no-self-review rules (roster checks are left to Core, so well-formed reviews are still relayed)
- dedup by contentHash, the bounded seen-hash table, the relay hop cap, and gossip that stops on its own

## Core + UI logic tests

```sh
lua5.1 tests/run_core_tests.lua
```

`run_core_tests.lua` loads `CommuniRaid/Core/Core.lua` and
`CommuniRaid/UI/UILogic.lua` with a mock Comm that records `Broadcast` calls and
lets a test push fake incoming records into the registered handlers. Five
integration tests load the real `Comm.lua` on several clients in a fake guild.
Dates are built with `os.time` tables, so results do not depend on the
machine's timezone.

What it covers:
- `CreateEvent` / `Signup` local storage and broadcast, and input validation
- roster slot counts (only `SIGNED_UP` fills a slot) and refusing sign-ups for a full role
- last-write-wins merge, including equal-timestamp tie-breaks and stale updates
- rejecting invalid incoming role/status/author, and RaidEvent eventId hijacking
- `GetEventsForDay` day boundaries and `GetUpcomingEvents` ordering/limit
- `OnChange` firing for local and network changes, and not for no-op merges
- `PublishProfile`: stored under "name-realm" and broadcast, partial updates keep other fields, a quick second update wins LWW, and bad input is clamped or ignored (including UTF-8-safe note truncation)
- incoming PlayerProfile: rejected when the author is not the player, rejected when fields are invalid, LWW merge
- `GetProfile`: nil when not cached, short names resolve on the player's own realm
- `ReportProgress`: separate reports for different bosses add up instead of replacing each other, repeat reports dedupe, input validation and the per-raid boss cap, and boss names containing the `;` `@` `%` delimiters survive the `bossesKilled` string encoding
- incoming RaidProgress: rejected when the author is not the player or fields are invalid; merged as a union (later kill time wins per boss) that gives the same result in any arrival order and never shrinks
- `GetProgress` / `GetProgressForPlayer` / `GetAllProgress`, and `GetRecentKillers` window edges (inclusive start, future clock-skew bound, distinct players)
- `SubmitReview`: stored under "name-realm" and broadcast without local-only fields, rating clamped, tag truncated, kept locally with no channel
- each review abuse gate on its own, for both local and incoming reviews: unknown eventId, author not `SIGNED_UP` for the event (including tentative/declined, another realm's same-named player, and an author who later declines), self-review, one review per (author, subject, event) with last-write-wins replacement, the per-author hourly rate limit (trips after 10, ignores back-dated timestamps, resets after the window, per author), and failing closed when the event has no roster data yet
- invalid incoming Review fields, `GetReviewsForPlayer` ordering and author tagging, `GetReviewAggregate` average / count / distinct-author count
- UILogic helpers: which signup buttons are enabled, event, profile and progress form parsing, date helpers, profile viewer text, roster player list + paging, slash command parsing, known-raid picker, boss checklist rows, the progress viewer/summary text (checks it is labelled self-reported/unverified), rateable events, review subjects, the rate form, and the review viewer/summary text (checks it is labelled community-reported/unverified)

`UI.lua` (the CreateFrame widgets) is not loaded. Only a real client can
exercise it.

## Limits

**These are logic-only harnesses.** They do not show that the addon works in game.
No real WoW: Forever client is available in this environment, so the following
are untested and need a separate in-client check:
- real `CHAT_MSG_ADDON` sender name formats
- server-side addon message throttling and dropped chunks
- prefix registration limits
- TOC loading on interface 16001
