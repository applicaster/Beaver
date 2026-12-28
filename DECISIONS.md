# Beaver — Design Decisions

Running log of architecture and feature decisions made during the
project's lifetime. Each entry: decision, reasoning, alternatives
considered, status.

> **Note on names.** Decisions D1–D37 were written when the
> codebase was still under the codename `LoggerNext`; references
> to it inside those historical entries are preserved as the
> record-of-the-time. From D38 onward, the source tree is named
> `Beaver` while the bundle ID + on-disk path stay
> `com.applicaster.LoggerNext` / `~/Library/Application Support/LoggerNext/`
> for backwards compatibility — see D38 itself for the full
> rationale.

---

## D1. Event storage: persist to disk with per-session history

**Status:** Accepted (2026-05-15)

**Decision.** Every event received over the WebSocket is written to an on-disk
SQLite database via GRDB. Each client connection starts a new session row;
the UI exposes a sidebar of past sessions that can be re-opened. The live
table view loads a virtualized window over the store (≈500 rows around the
scroll position), not the full event set.

**Why.**
- Fixes the root cause of the freeze at 3k+ events. The current
  implementation re-runs three linear `.filter()` passes on every keystroke
  and recomputes `highlightedText` occurrence indices per cell, which is
  O(events²) on the main thread. A `WHERE` query against an indexed SQLite
  table runs in milliseconds at 100k+ rows.
- Memory stays flat regardless of session size — the windowed table view
  bounds the working set.
- Session history is essentially free once persistence exists, and is
  directly useful ("what did the crash look like yesterday?").

**Alternatives considered.**
- *In-memory rolling buffer (cap at N).* Simpler, no disk I/O, but doesn't
  fix the per-keystroke filter scan and loses cross-session replay.
- *SwiftData.* Newer and more native, but less predictable performance for
  high-throughput append workloads and weaker query story than GRDB.

**Implications.**
- Adds GRDB as the only third-party dependency.
- Introduces a `LogStore` actor that owns the DB connection and exposes
  `AsyncStream` updates to view models.
- Schema migrations are a `LogStore` concern; wire format is fixed so the
  decode → row mapping is the only surface.

---

## D2. Connections: one client at a time

**Status:** Superseded by D73 (2026-09-28)

**Decision.** The WebSocket listener accepts a single active client. While a
client is connected, additional connection attempts are rejected with a
clean close code so the second client knows it's a duplicate (not a crash).
Each accepted connection starts a new session row.

**Why.** Matches the current mental model and the way developers actually
use it (one device under test at a time). Removes ambiguity in commands sent
back to the client (`storage.list`, `cmdlist`) — they always target a known
recipient. Simpler concurrency: no per-connection queues to merge.

**Alternatives considered.**
- *Multi-client with per-session tabs.* Useful for iPhone + Apple TV
  side-by-side debugging, but adds UI complexity and command-routing
  ambiguity. Can be revisited later if the workflow emerges.
- *Multi-client merged feed.* Cheapest to implement but makes commands
  ambiguous and confuses event provenance.

**Implications.**
- Listener tracks current `NWConnection?` and refuses new connections while
  it's non-nil.
- Connection-lost UI shows a clear state; rejected duplicate gets a distinct
  close-code message ("another client is already connected").

---

## D3. Scroll behavior: auto-pause on scroll-up

**Status:** Accepted (2026-05-15)

**Decision.** The live feed auto-scrolls to the tail while the user is at
(or within a few rows of) the bottom. Once the user scrolls up, auto-scroll
suspends and a floating button appears showing "N new events ↓" — clicking
it resumes follow-tail.

**Why.**
- Matches the established pattern in Console.app, Xcode console, Chrome
  DevTools, Sentry, Datadog — users already know it.
- Implicit intent detection: scrolling away means "I want to read this",
  shoving the viewport on new events would defeat that.
- The badge count is information the user wants anyway (how busy is the
  stream right now).

**Alternatives considered.**
- *Always follow tail* (today's behavior): unreadable at high event rates.
- *Explicit pause button only*: predictable but loses the row the user was
  reaching for, since events arrive while they reach for the toolbar.

**Implications.**
- Need a "scrolled-to-tail" predicate (within ≤3 rows of bottom).
- Floating button overlay over the table.
- Counter increments while paused, resets to zero when follow-tail resumes.

**Implemented (2026-09-23).** Until then, following was split across an
"Auto-scroll" toggle (off by default) and a Pause button, and the
"N new" pill only showed while paused. Now:
- `TailFollow` holds the state. `ScrollWatcher` reports whether a user
  scroll ended within three rows of the bottom, and that decides
  following. Programmatic scrolls don't report.
- Off the tail, a floating pill over the table reads "N new ↓", or
  "Latest ↓" when nothing has arrived. Clicking it unpauses, follows
  and scrolls to the newest row.
- Jumps (match, bookmark, time, `j`/`k`/`e` off the last row, a
  restored selection) stop following instead of pausing.
- The Auto-scroll toggle is gone; being at the bottom now does that
  job. Pause stays as the explicit "stop new rows arriving" switch.
  Scrolling to the bottom doesn't unpause.
- A fresh feed follows from the start, so it opens on the newest rows.

---

## D4. Search and filtering: substring + level + regex toggle + saved filters

**Status:** Accepted (2026-05-15)

**Decision.** Keep today's two-textbox UX (search / exclude) plus level
dropdown. Add: a regex toggle on each text box, and a saved-filters
dropdown for re-using common filter combinations by name.

**Why.**
- Substring search is the muscle-memory pattern for debug tools; don't
  break it.
- Regex is a high-leverage power-user feature that's cheap to add now that
  filtering runs as a query, not as in-Swift `.filter()`.
- Saved filters codify the repeated-workflow pattern ("auth errors", "my
  feature flag", "network only") with minimal UI cost.
- Filtering itself becomes a SQL `WHERE`/FTS5 query against the indexed
  store, making it instant at 100k+ rows.

**Alternatives considered.**
- *Today's UX unchanged.* Wastes the opportunity the rewrite creates.
- *Chip-based structured query builder.* High UI cost; in practice most
  users just want to type a substring and see results.

**Implications.**
- Search/exclude inputs gain a small "rx" toggle button.
- A new `saved_filters` table (name + filter spec JSON).
- Filter UI gets a "Save as…" action and a dropdown of saved filters.

---

## D5. Match highlighting: yes; Prev/Next occurrence navigation: dropped

**Status:** Accepted (2026-05-15)

**Decision.** Search matches are visually highlighted in the message,
subsystem, and category columns. The current app's Prev/Next occurrence
buttons and the underlying global-occurrence-index machinery are removed.

**Why.**
- Highlighting is cheap and high-value: makes filtered results scannable.
  Implementation is precomputed `AttributedString` per row, cached when
  the search term changes.
- Prev/Next navigation in the current app walks `filteredEvents` per cell
  render to compute global occurrence indices. It is one of the direct
  causes of the freeze at 3k+ events.
- With FTS-backed filtering narrowing the visible rows, intra-table
  occurrence navigation is redundant — scrolling does the same thing
  faster.

**Alternatives considered.**
- *Keep Prev/Next.* Preserves a feature, but at significant perf cost and
  ~80 LOC of fragile occurrence-counting code.
- *No highlighting at all.* Simpler still, but scannability suffers when
  the result set is non-trivial.

**Implications.**
- Removes `getGlobalOccurrenceIndex`, `eventIdForOccurrenceIndex`,
  `getTotalOccurrences`, `navigateToOccurrence`, and related state.
- Adds a `highlightedAttributedString(for:term:)` helper that runs once per
  row on filter change.
- Detail pane gets a Cmd-F / Cmd-G text search later if intra-message
  navigation is ever requested. → Done in D84 (⌥⌘F, Return / ⇧Return).

---

## D6. Storages: auto-refresh on focus + edit-and-push-back

**Status:** Accepted (2026-05-15), one dependency pending verification.

**Decision.** Keep the three-tab storages browser (session / local /
keychain). Two new behaviors:

1. **Auto-refresh on focus.** Switching to the Storages tab triggers a
   `storage.list` command automatically; the user shouldn't have to click
   reload. A manual reload button remains for explicit re-fetch.
2. **Edit and push back to client.** Each leaf value can be inline-edited.
   On commit, the app sends a command back to the client (presumed
   `storage.set` with the namespace + key + new value) to apply the change.
   Useful for testing edge cases without rebuilding the mobile app.

**Why.** Auto-refresh removes a friction point during active debugging.
Edit-push-back is the highest-leverage debug feature: it turns the inspector
into a writeable surface so you can poke the device into specific states.

**Dependency / open question.**
- The mobile SDK must support a `storage.set` (or equivalent) command. Need
  to confirm with the SDK team:
  - Command name and exact payload shape
  - Per-namespace support (can you write to keychain? session?)
  - Error responses (what does the client send back on failure?)
- If the command doesn't exist yet, this becomes a coordinated SDK +
  LoggerNext change rather than a LoggerNext-only feature.

**Alternatives considered.**
- *Keep as-is, polished only.* Doesn't justify the rewrite for this screen.
- *Diff between snapshots.* Useful but secondary; can layer on later once
  history is in place. Done in D80.

**Implications.**
- `StoragesViewModel` issues `storage.list` on tab activation, debounced
  if the user toggles back and forth.
- A small edit affordance per leaf row, with optimistic UI + revert on
  error response from client.
- Need an audit log so the user can see "you wrote 'foo' to local.user.id".

---

## D7. JSON I/O: import as new session, export filtered vs full

**Status:** Accepted (2026-05-15)

**Decision.** Dragging in a `.json` file (built 2026-09-28: a `.json` or
`.har` dropped anywhere on the window, same path as Import) creates a new session row rather
than destroying the current one. Export has two options: "Export filtered
view" (what's currently visible after filters/search) and "Export full
session" (every event in the session, regardless of filter).

**Why.**
- The current `parseLoadedData` calls `clearLoggerData()` first, which
  loses an in-progress live session. Sessions-as-first-class makes that
  obviously wrong.
- The split between filtered-export and full-export disambiguates what
  "export" means once sessions can be large and filtered views narrow.

**Alternatives considered.**
- *Keep as-is.* Inconsistent with the session model from D1.
- *Always export full.* Loses the common workflow of "show me only these
  errors and send the result to a colleague".

**Implications.**
- Imported sessions carry a `source: imported` flag (vs `live`) so the
  sidebar can render them differently.
- Original event timestamps are preserved on import; we don't re-stamp.
- Export menu has two entries; default keyboard shortcut goes to filtered.

---

## D8. Collapse repeated events (new feature)

**Status:** Accepted (2026-05-15)

**Decision.** Add a toolbar toggle for "Collapse repeats." When on,
consecutive events with the same `(subsystem, category, message, level)`
are visually grouped into a single row showing a count and the first/last
timestamps. Every event is still stored individually; this is a
display-time operation only.

**Why.** Noisy clients (loops, polling, retry-on-failure) make the live
feed unreadable. Collapse-while-streaming makes a busy session scannable
without losing the underlying data — expanding a collapsed row reveals
each individual event with its full timestamp and payload.

**Alternatives considered.**
- *Group at the query level (`GROUP BY`).* Cheaper, but loses per-event
  data and complicates the detail pane.
- *Auto-collapse always.* Surprises users who want a strict chronological
  trace; behind a toggle is clearer.

**Implications.**
- Grouping logic lives in the view model layer over a query result, not in
  SQL. Keeps the underlying row structure intact.
- Expanded/collapsed state persists per-session in memory but not on disk.
- A small UI affordance: a chevron + count badge on collapsed rows.

---

## D9. Command bar: history + autocomplete

**Status:** Accepted (2026-05-15)

**Decision.** Free-form command input remains (one of the things the
current app does well). Add: persistent command history (up/down arrows
scroll through past commands), and autocomplete from the command list
returned by the client's `cmdlist` response.

**Why.**
- History is the smallest possible workflow win — you debug the same
  thing repeatedly, and re-typing `storage.list` is annoying.
- Autocomplete from `cmdlist` keeps the UI in sync with whatever the
  current mobile SDK actually supports, without us hard-coding command
  names.

**Alternatives considered.**
- *Keep as-is.* Functional but a missed cheap upgrade.
- *Add response-display pane.* Useful but adds a second log area in the
  bottom strip; defer until command/response volume justifies it.

**Implications.**
- New `command_history` storage (small table, capped at ~200 entries).
  *Built 2026-09-28:* the newest 50, each command once, shared by every
  session; `LogStore.recordCommand` / `commandHistory`.
- Command bar consumes `cmdlist` response from the connected client and
  refreshes the autocomplete source.
- Up/Down keys navigate history, with the typed prefix preserved as a
  filter.

---

## D10. Minimum macOS target: macOS 26 (Tahoe)

**Status:** Accepted (2026-05-15)

**Decision.** LoggerNext targets macOS 26.0 or later. This is the unified
version-numbering release (formerly the "macOS 16" slot) introduced at
WWDC 2025.

**Why.**
- Internal debug tool — we control which Macs run it.
- Unlocks Swift 6 strict concurrency as the language baseline, full
  Observation framework, the Liquid Glass design system, and any new
  SwiftUI table/navigation polish from this release.
- Avoids carrying `if #available` checks throughout the codebase for
  features that are core to the architecture (e.g., `@Observable`).

**Trade-offs.**
- Team members on Macs that can't run macOS 26 can't run dev/debug builds.
- Distribution audience is limited, but the audience is internal so this
  is acceptable.

**Implications.**
- `Package.swift` `platforms: [.macOS(.v26)]` (or Xcode target deployment
  set to 26.0).
- Swift language mode set to 6.
- Free to use `@Observable`, `Observable` macro, `@Bindable`, the new
  `Group`/`ViewBuilder` improvements without availability shims.

---

## D11. Dependency management: SPM only

**Status:** Accepted (2026-05-15)

**Decision.** LoggerNext uses Swift Package Manager exclusively. No
Podfile, no Pods/, no Gemfile. Project structure is either a plain Xcode
project consuming SPM packages, or (later) a Tuist-managed project if the
codebase grows multi-target.

**Why.**
- Today's Podfile is empty (zero pods), and the `Pods/SwiftUIIntrospect`
  folder is stale and unreferenced. CocoaPods carries cost (Ruby toolchain,
  `bundle exec pod install`, post-install hacks for Xcode 15 DT_TOOLCHAIN
  rewrites) for zero benefit.
- SPM is the standard for new Swift projects, integrates natively with
  Xcode, and resolves transparently in CI.
- GRDB (D1's only dep) ships SPM support as primary.

**Alternatives considered.**
- *Keep CocoaPods* for parity. Rejected — pure carrying cost.
- *Tuist + SPM* for declarative project generation. Worth it later if the
  project grows multi-target; overkill for the rewrite's first cut.

**Implications.**
- `Package.swift` at the project root, declaring the app target and GRDB.
- No `Podfile`, `Podfile.lock`, `Pods/`, or `Gemfile`.
- Migration script for `Logger/`'s `Pods/` is not needed — we start clean.

---

## D12. Testing: Swift Testing for unit, XCTest for UI

**Status:** Accepted (2026-05-15)

**Decision.** Unit tests use Swift Testing (`@Test`, `#expect`,
parameterized tests). UI tests use XCTest / XCUITest, since Swift Testing
doesn't cover UI testing. Both frameworks coexist in the same Xcode
project.

**Why.**
- Swift Testing is the standard for new Swift code in 2026 — cleaner
  syntax, less boilerplate, async-first, parameterized tests built in.
- XCUITest is still the only path for UI automation on Apple platforms.
- The current project's empty `XCTestCase` stubs and empty UI test class
  are zero loss to walk away from.

**Implications.**
- `LoggerNextTests/` target uses Swift Testing.
- `LoggerNextUITests/` target uses XCTest/XCUITest.
- No coverage target enforced initially; aim for the core store,
  filtering, and protocol-decode logic first.

---

## D13. Distribution: scripted .app.zip with Sparkle auto-updates

**Status:** Accepted (2026-05-15), **revised 2026-05-17 from .pkg to
.app.zip**. Phase 1 (signed + notarized .app.zip) shipped; Phase 2
(Sparkle auto-updates) deferred until manual updates become annoying.

**Decision.** Ship LoggerNext as a signed + notarized `LoggerNext.app`
packaged as a `.zip`. A single `make release` (calling
`scripts/release.sh`) runs `xcodebuild archive` → `codesign` →
`notarytool submit --wait` → `stapler` → `ditto -c -k` end-to-end.
Credentials read from `.envrc.local` (gitignored). Phase 2 will layer
Sparkle on top so users get auto-updates from an HTTPS appcast feed.

**Why the .pkg → .app.zip pivot.**
- Internal audience is the Applicaster dev team — technical users for
  whom drag-to-Applications is muscle memory; .pkg's installer wizard
  adds zero value.
- .app.zip needs only the **Developer ID Application** certificate.
  .pkg additionally needs **Developer ID Installer** + `productsign` +
  `pkgutil --check-signature`. Half the moving parts to break.
- The old Logger's 12-step README depended on the 3rd-party
  Packages.app GUI tool to build .pkg from a .pkgproj. We avoid that
  whole dependency.
- `notarytool submit --wait` (the modern replacement for `altool`)
  blocks until Apple finishes notarization, so we don't have the
  "check email, then come back to staple" two-phase manual flow.

**Why.**
- The current README is manual toil, not a format problem. Scripting it
  removes the toil while preserving the user-facing install experience.
- `notarytool` is the supported replacement for the deprecated `altool`
  used today; switching now avoids a forced migration later.
- Internal audience doesn't justify Sparkle's added dependency + update
  feed hosting yet. Auto-updates can be layered on later additively.

**Alternatives considered.**
- *DMG + Sparkle.* Best long-term UX (auto-updates), but adds a dep and
  infrastructure. Revisit when release cadence justifies it.
- *Bare .app on shared drive.* Simplest, but loses code signing/install
  affordances and Gatekeeper quarantine handling.

**Implications.**
- `scripts/release.sh` + `Makefile` checked into the repo.
- Credentials loaded from `.envrc.local` (gitignored);
  `scripts/.envrc.example` documents the four required vars
  (`APPLE_ID`, `APPLE_APP_PASSWORD`, `APPLE_TEAM_ID`,
  `DEVELOPER_ID_APPLICATION`).
- Output: `build/LoggerNext-<version>.zip`. Uploaded manually to a
  shared location for Phase 1; Phase 2 adds Sparkle + an HTTPS
  appcast for auto-updates.
- CI-friendly — same script runs on a macOS GitHub Actions runner with
  cert imported from a base64-encoded secret. Tag-triggered release
  is Phase 3.

---

## D14. Regex search via SQLite `REGEXP` custom function

**Status:** Accepted (2026-05-16)

**Decision.** Register a custom `REGEXP(pattern, value)` SQL function on
every GRDB database connection, backed by `NSRegularExpression`. SQL
queries can then use `column REGEXP ?` to filter rows by pattern. The UI
exposes a per-field regex toggle (`.*` chip inside each of Filter,
Exclude, and Search & highlight pills); each field independently
controls whether its term is treated as regex or substring (D4).

**Why.**
- D4 committed to per-field regex toggles. SQLite supports the
  `REGEXP` operator natively but ships no implementation — registering
  our own is the canonical way to add it via GRDB.
- `NSRegularExpression` patterns follow ICU syntax, which matches what
  developers expect from `grep -E` and most other tools.
- Registered on every connection via
  `Configuration.prepareDatabase { db in db.add(function:) }`.

**Implications.**
- `LogStore.regexpFunction` is a `nonisolated static let` so it's
  Sendable for use from the `prepareDatabase` closure.
- Invalid patterns return `false` (no match) rather than throwing — a
  half-typed pattern doesn't kill the query, just produces zero rows.
- Regex queries are row-by-row (no index can satisfy them). At ~100k
  rows complex patterns are still <100ms; at multi-million-row scale
  this would need rethinking.

---

## D15. Filter substring uses `LIKE`, not FTS5

**Status:** Accepted (2026-05-16). **Reverses the original intent of
D1 and ARCHITECTURE.md §4.** The kept-for-later `event_fts` table and
triggers were dropped by migration v7 — see D40.

**Decision.** Substring filter / exclude / highlight queries use plain
`LIKE '%term%'` across message, subsystem, and category. The FTS5
`event_fts` virtual table and its sync triggers stay in the schema but
are not consulted by any query. Regex paths use `REGEXP` (see D14).

**Why.**
- FTS5 prefix-match semantics are wrong for the user's mental model of
  substring search: `'l*'` matches *words starting with `l`*, not
  strings containing `l`. Users typing `load` expect "any row whose
  message contains the substring `load`" — `LIKE` gives that exactly,
  FTS5 gives something subtly different.
- For short prefixes (`'l*'`, `'lo*'`), FTS5 returns enormous candidate
  sets — every distinct token starting with that prefix, joined to
  every row that contains any such token. `NOT IN (...)` against a
  huge set for exclude queries became pathological: typing or
  backspacing through `load` froze the app at intermediate
  single-character states.
- `LIKE` on `WHERE session_id = ?` narrowed rows is a bounded linear
  scan — predictable, fast (<10ms at our row counts), and correct.

**Alternatives considered.**
- *Min-length skip + FTS5* (only filter when term ≥ 3 chars). Fixes
  the freeze but inconsistent — users sometimes wonder why `l` matches
  nothing. Also doesn't help backspace-through-the-term flow.
- *FTS5 with `unicode61` tokenizer + post-filter*. More complex,
  marginal benefit at our scale.

**Implications.**
- FTS5 schema (`event_fts` + `event_ai` / `event_ad` triggers) kept —
  insertion cost is one extra index update per row, negligible.
  Re-introduce when we genuinely need full-text search at much larger
  scale.
- Performance is bounded by row count and average column length per
  session. At ~100k events expect single-digit-ms filter queries.
- `LogStore.where` is materially simpler — no `IN (SELECT rowid FROM
  event_fts WHERE event_fts MATCH ?)` plumbing for substring paths.

---

## D16. Coalesced reload debouncing

**Status:** Accepted (2026-05-16)

**Decision.** All `LogFeedViewModel` reload triggers route through a
single `requestReload()` helper that schedules a 150 ms debounced
reload. Cancellation of an outstanding debounce on every new call
ensures only the final trigger in a burst hits the store.

Triggers covered: initial mount, `filter` `didSet`, scroll overscan
(`didReachEnd`), `.appended` change broadcasts, `.cleared` change
broadcasts.

Not covered (direct `await reload(...)` retained): jump-to-match
navigation, which is a one-shot user action where latency matters.

**Why.**
- Each keystroke in a filter pill changes `filter`, which previously
  triggered an immediate `eventCount` + `events()` SQL pair. Typing
  `load` (four characters) ran four pairs serialized on the store
  actor — even with task cancellation, each in-flight SQL completed
  before any cancellation check ran.
- Live event broadcasts in a busy session can fire dozens of times per
  second; without coalescing, each one queued its own reload behind
  the previous, freezing the UI under load.
- 150 ms is below human perception for "did my keystroke do
  something?" but well above the inter-keystroke interval for a fast
  typist — most typing bursts coalesce to a single query.

**Implications.**
- `reloadDebounce` is a `nonisolated(unsafe)` `Task<Void, Never>?` on
  the view model (the same pattern as `matchTask` from D14).
- One-shot user actions (Next/Previous match) bypass the debouncer to
  feel snappy.
- Tunable in one place if 150 ms turns out to be the wrong knob value.

---

## D17. Command-help registry as temporary scaffold

**Status:** Accepted (2026-05-16). **Scheduled for removal** when the
SDK protocol upgrades — see PROTOCOL.md §3.2.1.

**Decision.** Ship a hard-coded `CommandRegistry` mapping each known
SDK command name to `{ syntax, description }`. On client connect,
LoggerNext sends `cmdlist` automatically; when the SDK's response
arrives (a log event with subsystem
`DebugFeatures/ConsoleCommands/GeneralHandler` and a known message
prefix), we parse out the command names and merge them with the
registry. The command-help popover displays:

- **Mapped commands** with full syntax + description, grouped by
  prefix (Storage, Debug, Layout, General).
- **Unmapped commands** in a separate "Unknown to LoggerNext"
  section so the user can still discover and run them.

**Why.**
- The current SDK's `cmdlist` returns names only, no syntax. Without
  a mapping the popover would just show a flat name list and the user
  would have to read SDK docs to know argument shapes.
- The mapping captures *today's* iOS SDK. Cross-platform (tvOS,
  Android, Web) clients will likely return the same names with the
  same syntax — but where they don't, the merge falls through and the
  unmapped commands still work.
- Self-deleting: when the SDK extends `cmdlist`'s response to return
  structured `{name, syntax, description}` (proposed shape in
  PROTOCOL.md §3.2.1), we delete `CommandRegistry.swift` and have
  `CommandHints.merge` read syntax directly from the response.

**Alternatives considered.**
- *Names-only popover.* Simpler but unhelpful — users still need to
  consult SDK docs for arg shapes.
- *Embed full command spec in LoggerNext per-platform.* More accurate
  but contradicts the "no LoggerNext-side ownership of SDK contracts"
  principle. The registry-as-scaffold is the minimum viable
  shortcut while the SDK catches up.

**Implications.**
- `CommandRegistry.swift` carries a prominent TODO header marking it
  as temporary and pointing at PROTOCOL.md §3.2.1.
- `cmdlist` is sent automatically 500 ms after `.clientConnected` so
  the popover is pre-populated by the time the user opens it.
- The cmdlist response event still appears in the log feed
  (discovery is a pure side-channel; we don't suppress it). When the
  SDK adopts a typed response message, we can stop polluting the feed.
  *Superseded by D78:* the reply to Beaver's own `cmdlist` is kept out.

---

## D18. JSON detail pane: typed kind + manual recursive tree

**Status:** Accepted (2026-05-18)

**Decision.** Replace `OutlineGroup`-based JSON rendering with a manual
recursive view (`JSONTree` for log events, `StorageTree` for storages)
that owns its own disclosure chevrons and applies an explicit
`depth × 14pt` indent per nesting level. Each node carries a
`JSONKind` enum (`.string`, `.number`, `.bool`, `.null`,
`.object(count:)`, `.array(count:)`) instead of a stringified
`valueText`. A shared `JSONSyntax` Text builder renders one row per
node with inline colour: quoted purple keys, orange strings, blue
numbers, magenta bools, muted `null` / container summaries.

**Why.**
- `OutlineGroup` only indents children visually when it's nested
  inside a `List`. Used directly inside a `VStack` the children render
  flat — the tree didn't read as a tree. The screenshot review caught
  this immediately.
- The stringified `valueText` approach couldn't distinguish a JSON
  string `"42"` from the number `42` once formatted, breaking the
  copy-as-JSON path (a leaf was always emitted unquoted). A typed
  `JSONKind` makes the copy serialiser straightforward and the
  syntax-colouring trivial.
- Sharing `JSONSyntax.row(key:isArrayIndex:kind:)` between the
  log-event detail pane and the Storages detail pane keeps the two
  visually identical with zero duplication.

**Alternatives considered.**
- *Stick with OutlineGroup, wrap in a List.* Would re-introduce a
  full `List` row chrome (selection highlight, hover background) that
  the detail pane doesn't want.
- *Compute depth via SwiftUI preference keys.* More cleverness, same
  outcome; the manual recursive view is half the code.

**Implications.**
- New file `Domain/JSONKind.swift` (model) + `Features/Shared/JSONSyntaxText.swift`
  (SwiftUI Text builder).
- `JSONTreeNode.build` no longer appends `{ N }` / `[ N ]` to labels —
  the container summary is rendered as its own coloured segment.
- `StorageRecord` gained a `kind: JSONKind` field; `jsonLiteral` now
  switches on `kind` instead of guessing from `valueText`.

---

## D19. Storages tab: explicit subscription bootstrap before refresh

**Status:** Accepted (2026-05-18)

**Decision.** Move the Storages view-model's "subscribe to store
changes" step out of the fire-and-forget Task pair in `init` into an
explicit `bootstrap()` async method. `StoragesView.task(id:)` must
`await fresh.bootstrap()` before publishing the VM and before sending
the first `storage.list`. Also add a 400 ms delayed `reloadFromStore()`
inside `requestRefresh` as a belt-and-braces fallback.

**Why.**
- Two `Task { await … }` blocks fired from `init` have no guaranteed
  scheduling order relative to each other or to the request Task that
  `StoragesView.task` kicked off immediately after. The SDK could
  respond and broadcast `.storageUpdated` before the subscription Task
  had even reached `await store.changes()`, leaving the UI showing the
  empty state even after a manual Reload. This was the user-reported
  bug ("storage not loaded also reload not help").
- Awaiting `bootstrap()` makes the ordering explicit: subscription
  registered, cached snapshots read, only then does the request go
  out. The belt-and-braces delayed reload catches any remaining race
  if a future broadcast slips through.

**Alternatives considered.**
- *Poll the store on a timer.* Heavier and still racy at the edges.
- *Make `store.changes()` a multicast subject with replay.* Larger
  change to the store actor; the explicit-bootstrap fix is local to
  the view model.

**Implications.**
- `StoragesViewModel.init` no longer self-starts any Tasks. Callers
  must `await vm.bootstrap()` before treating the VM as live.
- Same pattern should apply to any future VM that combines a store
  subscription with an outbound request — see D19 when refactoring.

---

## D20. Sessions: delete + click-to-open

**Status:** Accepted (2026-05-18)

**Decision.** The Sessions tab now supports three actions:

1. *Click a row* → switches the selected tab to Log feed (showing
   that session's events) and updates `viewingSessionId`.
2. *Hover a row* → red trash icon appears on the right; clicking it
   opens a confirmation dialog and, on confirm, deletes the session.
   Same dialog is reachable via right-click → "Delete session…".
3. *Footer "Delete all sessions…"* (red) → confirmation dialog;
   wipes every session, every event, every storage snapshot, every
   bookmark via `ON DELETE CASCADE` on the FK constraints.

The currently-live session (matching `currentSessionId`) is tagged
with a green "LIVE" capsule in the row and cannot be deleted while
the device is connected.

**Why.**
- Without a delete, sessions accumulate forever — even short-lived
  reconnect sessions clutter the sidebar.
- Tab-switch on click matches the user expectation that picking a
  past session means "show me its logs", not "highlight it in the
  sidebar".
- Cascading deletes via SQLite FKs keep the implementation tiny
  (one DELETE per call) and atomic (no dangling rows).

**Alternatives considered.**
- *Edit-mode list with bulk checkbox selection.* Heavier UI for a
  tool that's mostly used one session at a time.
- *Soft-delete with hide/restore.* Adds a column, an "Archived"
  filter, and a "Show archived" toggle — not worth it for a debug
  tool.

**Implications.**
- New `LogStore.deleteSession(id:)` and `LogStore.deleteAllSessions()`
  + two new `Change` cases: `.sessionDeleted(id:)` and
  `.sessionsCleared`. All existing consumers had `default:` arms, so
  the addition is backwards-compatible.
- `LoggerNextApp` bootstrap subscriber clears `viewingSessionId` /
  `currentSessionId` on deletion and, if a device is still connected,
  immediately spins up a fresh live session so its events have
  somewhere to go.
- **Known limitation.** macOS `.contextMenu` items don't respect
  SwiftUI's `role: .destructive` tint or per-element `.foregroundColor`
  in this version — the right-click "Delete session…" stays in the
  system menu colour even though the matching hover/footer affordances
  are explicitly red. The primary delete path is the hover trash
  button; the context menu is a secondary shortcut. A future change
  could replace `.contextMenu` with a custom `.popover` driven by an
  `NSViewRepresentable` right-click catcher, which would give us full
  styling control.

---

## D21. Rebrand to "Beaver" — display only, internals unchanged

**Status:** Accepted (2026-05-18)

**Decision.** Change every *user-facing* surface to read "Beaver"
while leaving the internal Xcode project, target name, bundle
identifier, executable name, entitlements file, on-disk store
directory, and Git history alone (all still "LoggerNext"). The
rebrand is implemented as:

- `INFOPLIST_KEY_CFBundleDisplayName = Beaver` and
  `INFOPLIST_KEY_CFBundleName = Beaver` in both Debug + Release build
  configs of the app target.
- `MainWindow.navigationTitle("Beaver")`.
- `scripts/release.sh` renames the exported `LoggerNext.app` →
  `Beaver.app` *after* notarization, and packages it into
  `build/Beaver-<version>.zip`.
- README header rebranded with a note explaining the split.

**Why.**
- The brand only needs to live where users see it — Finder, Apple
  menu, About dialog, window title, distribution zip. Everywhere
  else the codename `LoggerNext` is fine and changing it would carry
  real cost.
- Renaming the bundle identifier would invalidate every existing
  user's Application Support data directory (named after
  `com.applicaster.LoggerNext`) and require re-issuing the Developer
  ID-signed builds with a new identifier. Both are wasteful for a
  cosmetic rebrand.
- Renaming the Xcode target / scheme / group paths is a 100+ line
  pbxproj edit, with high risk of breaking the project file or the
  test target's `TEST_HOST` / `TEST_TARGET_NAME` references. Display
  keys give us 95% of the rebrand for 1% of the risk.

**Alternatives considered.**
- *Full rename.* Folders, target, scheme, bundle id all → Beaver.
  Cleaner long-term, but breaks installed user data (bundle id move),
  forces a new signed cert, and demands a careful pbxproj surgery
  pass that's hard to verify without a successful Xcode build.
- *Keep "LoggerNext" everywhere.* Avoids the work but means the user
  sees the internal codename — the whole point of picking a brand.

**Implications.**
- The .app on disk inside the distribution zip is `Beaver.app`.
- The .app's Mach-O executable inside the bundle is still
  `LoggerNext` (matches PRODUCT_NAME = $(TARGET_NAME)). Users never
  see this; Finder uses CFBundleDisplayName.
- Application Support directory remains
  `~/Library/Application Support/LoggerNext/store.sqlite`. Stable
  across the rebrand, so existing users keep their session history.
- If we ever do want a full rename (e.g., to fully decouple from the
  old Logger trademark), the path is documented here and is a
  one-time migration project rather than something to do reactively.

---

## D23. CI decides the version from commit messages

**Status:** Accepted (2026-05-19)

**Decision.** Stop bumping `MARKETING_VERSION` locally. Every push to
`main` triggers CI, which scans the commit messages since the last
release tag and computes the next version:

| Prefix on any commit in the range  | Bump | 1.0.3 →   |
|------------------------------------|------|-----------|
| `release:` (or `release(scope):`)  | major | 2.0.0    |
| `feat:`    (or `feat(scope):`)     | minor | 1.1.0    |
| anything else (`fix:`, `chore:`, …) | patch | 1.0.4   |

Highest-impact prefix wins. CI then bumps the pbxproj, runs
`make release`, commits the bump with `[skip ci]` so it doesn't
re-trigger the workflow, tags the commit, publishes the GitHub
Release, and appends a signed `<item>` to the Sparkle appcast.

The escape hatch — `make bump VERSION=X.Y.Z` followed by a push —
still works: `scripts/compute-next-version.sh` detects that the
pbxproj is already ahead of the last tag and respects the manual
value rather than auto-bumping past it.

**Why.**
- Removes "did you remember to bump?" friction. The only thing
  contributors do is commit + push. Everything else is automated.
- Conventional Commits is the broadest convention in the ecosystem —
  almost every engineer already recognises `feat:` / `fix:`. Adopting
  it doesn't force learning anything new.
- Couples version bumps to actual content. A typo fix that gets
  merged shouldn't accidentally cut a `1.1.0` if the contributor
  reflexively named the commit "feat" — but accepting that risk is
  cheaper than the cost of forgetting to release at all.
- Patch-by-default means low-churn PRs (`fix:`, `chore:`, `ci:`,
  `docs:`) still ship as a new patch release. Combined with Sparkle,
  every push gets to users automatically.

**Alternatives considered.**
- *Tag-triggered releases.* CI runs only on `git push --tags`. Cleaner
  semantically but reintroduces the "I forgot to bump" problem and
  makes hot-fix releases require local CLI steps.
- *Manual version field in PR template.* Cleaner intent capture, but
  requires every contributor to think about semver explicitly — the
  whole point is to avoid that.
- *No automation — keep `make ship` as the canonical path.* What we
  had until D23. Works fine for a small team where one person ships
  everything; doesn't scale.

**Implications.**
- New script `scripts/compute-next-version.sh` — pure function from
  the git history + pbxproj to a version string. Importable into the
  CI config or runnable from a developer's Mac for "what would the
  next release be?" forecasting.
- `.circleci/config.yml` adds a "Compute next version" step before
  the existing "Skip if release already exists" idempotency gate, and
  a "Apply version bump to pbxproj" step right before `make release`.
- The bump commit lives on `main`, not on a release branch. It has
  `[skip ci]` in the message; CircleCI honours that to avoid an
  infinite re-trigger loop.
- `make bump` and `make ship` remain — they're now emergency tooling
  for the day CI is down or someone needs to cut an out-of-band patch
  without going through main. Documented as the escape hatch in the
  README.
- Branch protection on `main`, if ever enabled, must allow the
  `GITHUB_TOKEN` to push. Otherwise CI's bump commit + appcast push
  will fail.
- **Prefixes (2026-09-24):** fixes use `fix:` (patch), features `feat:`
  (minor) — also a step of a larger feature. `release:` (major) only
  when the user asks for it; an agent may recommend one for something
  big. Agent Access steps 2 and 3 were merged as `release:` and became
  3.0.0 and 4.0.0 instead of 2.1.0 and 2.2.0.

---

## D24. Saved filter presets

**Status:** Accepted (2026-05-19)

**Decision.** The `saved_filter` table (schema v1, unused until now)
backs a named list of `Filter` combinations the user can apply with
one click. The log-feed filter bar gains a `★` button as its leading
control: clicking opens a SwiftUI popover that lists every saved
preset (name + 1-line summary), highlights the one matching the
current active filter, and provides a "Save current filter…" action
that opens a sheet for naming. Each row has a hover-revealed red
trash icon for deletion.

Apply semantics: clicking a preset overwrites `vm.filter` wholesale.
`vm.highlight` is *not* affected — it's a session-local visual aid,
not part of the persisted preset.

**Why.**
- Every engineer has 3-5 filter combos they re-type daily ("errors
  only, no analytics", "this feature flag's subsystem", etc.). The
  schema was provisioned for this on day one; it just never got UI.
- Upsert-by-name (UNIQUE index on `name`) gives "save as / overwrite"
  for free without a separate "rename" flow.
- Putting the button at the *leading* edge of the filter bar keeps
  the existing visual grammar — level menu, then filter pills, then
  highlight — intact; the ★ slots in as "preset selector before the
  individual fields."

**Alternatives considered.**
- *Recent-filter history (no save action).* Simpler but doesn't match
  how users actually work — they recall a *name* like "the auth
  filter," not a position in time.
- *Per-session presets.* Saved filters scoped to one session. Wrong
  scope; the value is cross-session re-use.
- *App-wide hot-keys (⌘1, ⌘2, …) per preset.* Nice future addition
  but requires a stable order — punting until presets stabilize.

**Implications.**
- New `Domain/SavedFilter.swift` value type.
- `LogStore` gains `savedFilters()`, `upsertSavedFilter(name:filter:)`,
  `deleteSavedFilter(id:)`, plus `.savedFiltersChanged` broadcast.
- `LogFeedViewModel` gains `savedFilters`, `applySavedFilter(_:)`,
  `saveCurrentFilter(as:)`, `deleteSavedFilter(id:)`. Subscription
  reloads the list on `.savedFiltersChanged`.
- `LogFeedView` adds the `★` button + popover + save-sheet at the
  leading edge of the filter bar.
- `SessionsViewModel`'s exhaustive switch over `Change` gains the
  new case in its no-op arm (storage / bookmarks / saved filters
  don't affect the sessions sidebar).

**Future work.**
- ⌘1…⌘9 keyboard shortcuts per preset for power users. Done in D82.
- Sync presets across teammates via a shared JSON export (would
  need `Filter`-to-JSON Codable on top of the existing struct).

---

## D26. Export respects the active Log-feed filter

**Status:** Accepted (2026-05-19)

**Decision.** The toolbar's Export action emits only the events
matching the currently-active Log-feed filter. If no filter is set
the behavior is identical to before (whole session). The button
label flips between `Export` and `Export (filtered)` so the user
sees what they're about to ship.

**Why.**
- The realistic export use case is "narrowed to N relevant rows,
  want to share THOSE with a colleague" — never "give me 50,000
  events in one zip". Filter-aware export turns the common case
  from a copy/paste workflow into one click.
- The store's `events(sessionId:filter:offset:limit:)` query already
  takes a filter; piping `vm.filter` through is mechanical.
- D7 specifically noted this as a "follow-up" — the time was now.

**Alternatives considered.**
- *Two separate buttons* (Export all / Export filtered). More
  discoverable but doubles the toolbar surface; rejected.
- *Confirmation dialog asking "filtered or all?"*. Friction tax on
  every export; rejected.
- *Implicit always-filtered behavior with no UI hint*. Surprising
  if the user forgot they had a filter set. Adding the label flip
  is the cheapest way to make the behavior visible.

**Implications.**
- `AppEnvironment.activeFilter: Filter` — new state, mirror of
  `LogFeedViewModel.filter`. The Log-feed view syncs it via
  `.onAppear` / `.onChange` / `.onDisappear` so the env always
  reflects the visible feed (or `.none` when the feed isn't shown).
- `MainWindow.prepareExport` reads `env.activeFilter` instead of
  passing `.none` to the store query.
- `MainWindow.hasFilter` drives the button label + tooltip swap.
- Bookmarks, Storages, and the Clear action are unaffected —
  Clear still wipes the whole session (a destructive op shouldn't
  silently inherit a filter).

---

## D27. Jump-to-Time toolbar action

**Status:** Accepted (2026-05-19)

**Decision.** A new "Jump To Time" toolbar button opens a popover
with a `DatePicker` and a Jump action. On Jump, the active
`LogFeedViewModel` finds the event whose `timestamp_ms` is closest
to the target (respecting the current filter) and scrolls to it.
Pause is set during the jump so the destination isn't immediately
yanked away by streaming events.

**Why.**
- Crash investigations have a recurring shape — "the app died at
  14:13:42; what was Beaver showing right then?" Today the answer
  is scroll-by-feel through hundreds of rows. A scoped jump is the
  shortest path from question to context.
- Respecting the active filter is the right default: if the user
  has already narrowed to a subsystem, they're saying "show me what
  THIS subsystem was doing around then." Clearing the filter
  before jumping is a one-click escape if they want the broader
  view.

**Alternatives considered.**
- *Time-range filter (hide events outside a window).* More
  powerful but heavier UI; the common case is a point query, not a
  range. Range-filtering can be added later as a separate D entry.
- *Scrubber along the table edge.* Visual but vague — "scroll to
  14:13:42" is precise, "scroll to ~3/4 of the way through" isn't.
- *Cmd-G with time syntax.* Tempting (typed `14:13:42` in the
  highlight field jumps), but conflates two distinct user
  intents (highlight matching text vs scroll to a time).

**Implications.**
- New `LogStore.nearestEventId(sessionId:targetMillis:filter:)` —
  single SELECT ordered by `ABS(timestamp_ms - target)`. O(N) per
  query but with N capped by the session's event count and
  short-circuited by `LIMIT 1`.
- New `LogFeedViewModel.jumpToTime(_:)` — wraps the store query,
  pauses the feed, and routes through the existing `jumpTo(eventId:)`
  scroll path.
- New `loggerNextJumpToTime` `NotificationCenter` name + listener
  in `LogFeedContent` — same pattern as `loggerNextJumpToBookmark`.
- New `JumpToTimePopover` view + toolbar item in `MainWindow`.
  The picker seeds to "now" each time the popover opens so the
  user typically just adjusts hours/minutes.

---

## D28. Storage edit-and-push-back via existing SDK console commands

**Status:** Accepted (2026-05-19)

**Decision.** Wire the Storages detail pane's Edit / Delete / Add
buttons to the `storage.<namespace>.set` and
`storage.<namespace>.delete` console commands the SDK already exposes
(cataloged in `CommandRegistry.swift` since D17). No SDK change
needed — Beaver constructs and sends the command string over the
existing `command` channel, then issues `storage.list` ~400 ms later
to refresh the table.

UI scope for v1:
- Detail-pane header gains Edit + Delete buttons, only enabled for
  top-level **leaf** records (id == key, no children). Container
  records (objects / arrays) and nested leaves are skipped — the
  current SDK command doesn't accept dotted paths or whole-tree
  payloads, and replacing them by sending the whole JSON value is a
  Phase 2 concern (Edit-as-JSON sheet).
- Top bar gains "Add key" — opens a sheet with a segmented namespace
  picker + key/value fields + a live preview of the command being
  sent.
- Delete uses a confirmation dialog (matches the rest of the
  destructive actions in the app).
- All three buttons are disabled when no client is connected — the
  SDK can't apply anything if the device isn't on the wire.

**Why.**
- The SDK's `storage.<ns>.set` / `.delete` were verified live by
  typing them in Beaver's command bar; both return success log
  events from `DebugFeatures/ConsoleCommands/StorageCommandsHandler`.
  Nothing to ask for from the SDK team.
- This is the #2 must-have feature ("flip a feature flag from the
  desktop") and we already had every piece of plumbing except the
  buttons. Half-day delivery.
- Keeping the protocol opaque-string (rather than the typed JSON
  payload we'd ideally want — see prior D6 discussion) limits us:
  values containing spaces, quoting rules, complex objects are all
  TBD. Surfaced in the UI as a yellow inline warning when the user
  types a value with a space.

**Alternatives considered.**
- *Wait for the SDK team to ship a typed payload variant of
  `storage.set`.* Indefinite timeline; we'd be sitting on a feature
  the SDK already supports.
- *Inline-edit inside the detail-pane tree rows.* Tighter UX but
  conflicts with the recursive tree's hover-copy / disclosure
  triangle affordances. A separate sheet keeps the tree read-only
  for browsing and isolates the editing semantics.

**Implications.**
- `StoragesViewModel` gains `setValue(in:key:value:via:)` and
  `deleteValue(in:key:via:)`. Both fire-and-forget — they don't
  wait for the SDK's reply, they just refresh after a short delay.
- `StoragesDetail` takes `onEdit` / `onDelete` callbacks; the parent
  view owns the sheet state.
- Two new sheets: `EditStorageValueSheet` and `AddStorageKeySheet`,
  both with command-preview text so the power user always sees
  exactly what's about to fly over the wire.
- Phase 2 candidates (later, if anyone asks):
  - JSON-editor for containers
  - Quote-handling for values with spaces
  - Per-namespace permission introspection (cmdlist could tell us
    which namespaces are read-only on a given platform)

---

## D29. Storages — outline layout instead of namespace tabs

**Status:** Accepted (2026-05-19)

**Decision.** Replace the tab-style namespace chip row + per-namespace
table with a single outline view that shows all three namespaces as
collapsible sections. Each row gets its own hover-revealed Edit +
Delete buttons. Detail pane on the right is unchanged — it still
renders the selected key's value tree.

**Why.**
- User mental model is "the left column IS the namespace, rows are
  keys inside it." Splitting across three tabs hid that
  relationship and forced an extra click to find a key in an
  unfamiliar namespace.
- Per-row actions (Edit/Delete) want to live close to the row, not
  in the detail pane header. The outline view makes per-row
  affordances the obvious place for them — matches the Sessions
  list pattern.
- Collapsible sections let power users hide noisy namespaces (e.g.,
  Local with 100 SDK-internal keys) when they're debugging
  Session/Keychain.

**Alternatives considered.**
- *Keep tabs, add per-row affordances inside each table.* Works
  but reinforces the wrong mental model and triples the affordance
  surface (one Edit per tab × 3).
- *Master/detail with a NavigationSplitView third pane.* Too
  heavy — adds a fourth visual area when three (outline + detail)
  already do the job.

**Implications.**
- `StoragesViewModel`:
  - `selectedRecordId: String?` becomes
    `selection: SelectionKey?` (composite `{namespace, recordId}`)
    so two namespaces with the same key name don't collide.
  - `records` / `filteredRecords` become parameterised by
    namespace (`records(in:)`, `filteredRecords(in:)`).
  - New `expandedNamespaces: Set<Namespace>` drives the collapse
    state (default: all open).
- `StoragesView`:
  - `StoragesTopBar` loses the namespace chips; "Add key" sits on
    the leading edge of the top bar.
  - `StoragesTable` deleted, replaced by `StoragesOutline` ⇒
    `NamespaceSection` ⇒ `StorageOutlineRow`.
  - `StoragesDetail` loses its in-header Edit/Delete buttons —
    those affordances now live on the row that owns the value.
- `NamespaceChip` view deleted (no callers).

The wire protocol is unchanged. Edit/Delete still pipe through
`storage.<wireKey>.set / .delete` (D28).

---

## D30. Storages — tabs back + expandable namespaces

**Status:** Accepted (2026-05-19), revises D29

**Decision.** Restructure the Storages screen one more time:

1. **Layer tabs at the top** (Session / Local / Keychain), back the
   way they were in the old Logger app. One layer is visible at a
   time. This restores the original mental model where the chip
   colour tells you instantly what storage you're looking at.
2. **One namespace per row** in the layer's outline. Each row is
   expandable: click the chevron to reveal its inner `key: value`
   children inline. The detail pane on the right still drives full
   recursive browsing for arbitrarily nested values.
3. **Per-row actions, two flavours:**
   - **Namespace (container) row**: `[copy-all-as-JSON]`
     `[add-key-inside]` `[trash]` — copy serializes the whole
     subtree, add-inside opens the sheet with parent pre-filled,
     trash removes the entire namespace.
   - **Namespace (scalar) row**: `[copy-value]` `[pencil-edit]`
     `[trash]` — same as before (D28).
   - **Inner key row**: `[copy-value]` `[trash]` — copies the
     child's literal value (or its JSON subtree), trash deletes
     just that one key from inside the parent namespace.

**Why.** Pure response to user feedback after living with D29 for an
afternoon: *"Session/Local/Keychain should go to tabs like was
before. Namespaces (`applicaster.v2`, `continue-watching`, etc.)
must be expandable with items inside."* The D29 all-three-at-once
outline was useful for power users debugging cross-layer state but
got in the way of the common case — *"show me my flags in the local
namespace and let me flip one."*

**Why expandable inner rows (and not just the detail pane)?** Two
clicks vs. one. With one click on the chevron the user can see
*every* key/value inside the namespace at a glance — no need to
click into each one to inspect. The detail pane is still there for
nested-JSON browsing, but the common "I just want to see my five
feature flags" case is one click.

**Wire protocol.** Unchanged from D28. The SDK's
`storage.<wireKey>.set/delete` already accepts an optional 3rd-arg
subscope, which is exactly what "the parent namespace" means in
this UI. So `[add-key-inside]` on `applicaster.v2` builds
`storage.local.set premium true applicaster.v2`. We just hand the
parent key to `vm.setValue(in:parent:key:value:via:)`.

**Implications.**
- `StoragesViewModel`:
  - Restored `selectedNamespace` as the active layer tab.
  - Added `expandedRecordKeys: Set<String>` keyed by
    `"<wireKey>:<recordId>"` so expand state survives tab
    switches without leaking across layers.
  - `setValue` and `deleteValue` gained an optional
    `parent: String?` parameter — appended as the SDK's 3rd-arg
    subscope when non-nil.
- `StoragesView`:
  - `StoragesTopBar` restored `NamespaceTab` chip row.
  - `StoragesOutline` rewritten to show only the current layer's
    top-level records, with four callbacks (edit, delete,
    add-inside, delete-inside).
  - New `NamespaceRow` view (top-level key + actions + expanded
    inline children) + `InnerKeyRow` view (one-level child with
    hover-revealed copy/delete).
  - `AddStorageKeySheet` now takes `initialParent: String?` and
    runs in two modes: "Add key" (parent = nil, user picks layer)
    or "Add key inside &lt;parent&gt;" (parent + layer locked,
    user types key + value only).
  - New `pendingInnerDelete: InnerDeleteTarget?` state +
    confirmation dialog for inner-row deletes.
- D29's `NamespaceSection` + `StorageOutlineRow` views deleted
  (no longer used).

**Trade-offs.**
- We lose D29's "see all three layers at once" affordance. The
  three-tab pattern means a power user looking for a key across
  layers has to switch tabs. Considered acceptable because the
  search filter still spans the current tab, and the new design
  optimises for the common case (working inside one layer) over
  the rare one.
- Expand state lives in the VM, not on disk. So which namespaces
  are expanded resets on app relaunch. Acceptable until anyone
  complains.

---

## D31. Storages — drop namespace-delete and right-side detail pane

**Status:** Accepted (2026-05-19), follows D30

**Decision.** Two simplifications, both driven by user feedback the
same afternoon D30 landed:

1. **Container (namespace) rows can no longer be deleted from the
   UI.** Only `[copy-all-as-JSON]` and `[add-key-inside]` show on
   namespace rows. Top-level scalar rows still get `[copy] [delete]`.
   Inner key:value rows still get `[copy] [delete]`.
2. **The right-side detail pane is gone.** Every value is visible
   by expanding the namespace row inline; deeper structures are
   surfaced via the row's copy-as-JSON button.

**Why drop namespace-delete?** The Applicaster iOS SDK doesn't
expose a "wipe a whole namespace" command. `storage.local.delete
<key>` removes one key at a time; there's no
`storage.local.delete-all <namespace>`. Surfacing a trash icon that
silently fails (or that requires N round-trips to clear N keys)
is a worse UX than not surfacing it at all. Users who really want
to clear a namespace can do it via the inner-row trash on each
child, one at a time — which is the SDK's actual model.

**Why drop the detail pane?** Once every namespace row expands
inline to show its `key: value` children, the detail pane is
redundant for the 99% case. For the rare deep-nesting case
(stringified JSON several levels deep), the namespace row's
copy-as-JSON button still gets the full subtree into the user's
clipboard. Removing the pane reclaims ~30% of horizontal screen
space for the actual content.

**Implications.**
- `StoragesViewModel` loses `SelectionKey`, `selection`,
  `selectedRecord`, and `selectedRecordNamespace`. `clearLocalCache`
  also clears `expandedRecordKeys` so a re-imported snapshot
  starts collapsed.
- `StoragesView` loses `StoragesDetail`, `StorageTree`,
  `StorageTreeRow`, and `EditStorageValueSheet` (no more edit
  affordance; user deletes + re-adds to change a value).
- `StoragesOutline` and `NamespaceRow` lose their `onEdit`
  callback; only `onDelete`, `onAddInside`, and `onDeleteInside`
  remain.
- `EditTarget` renamed `DeleteTarget` (since edit is gone, the
  struct only carries the row for delete confirmation).
- The `HSplitView` is gone; the outline gets the full viewport.

**Trade-offs.**
- **No inline edit.** Changing a value now means delete + add (two
  confirmations, two SDK calls). Acceptable because the common
  case is "flip a feature flag" — a binary change where
  delete+add is fine — and because keeping edit would re-introduce
  a sheet for what the user wants to be a peek-and-poke flow.
  If complaints come in, we can re-add edit on inner rows behind
  a `pencil` icon without un-doing the rest of D31.
  **Update 2026-09-23:** done — `pencil` on every key row (parity
  with zapp-support), opening the Add-key sheet in edit mode (key
  locked, value prefilled), so no new sheet was introduced.
- **No deep-tree browser.** Anything nested ≥2 levels deep (a
  JSON object inside `applicaster.v2.someKey`) can only be
  inspected via copy-as-JSON. Acceptable for the same reason as
  above — the typical Logger workload is one level deep.

---

## D32. Hoist per-session view models to `MainWindow`

**Status:** Accepted (2026-05-19)

**Decision.** `LogFeedViewModel` and `StoragesViewModel` now live as
`@State` on `MainWindow`, keyed by `env.viewingSessionId`. The tab
views (`LogFeedView`, `StoragesView`) become thin pass-throughs that
receive their VM as a parameter rather than constructing it in their
own `@State`.

**Why.** With the previous layout — each tab view owned its VM as
`@State` — switching tabs tore down the view subtree and destroyed
the VM. Coming back to the Log feed wiped the user's filter, exclude,
level, search, highlight, sort, and selection. Same story for Storages
(selected layer, expanded namespaces, search term, auto-refresh
toggle). Users hit this constantly because the natural debugging flow
is "look at logs → check storage → back to logs."

**Alternatives considered.**
- *Keep all tab views alive with a ZStack and opacity*: works but
  every tab pays render cost continuously.
- *Cache VMs in `AppEnvironment`*: env is for services + global
  state, not per-window UI state. Mixing concerns.
- *Add a `@Environment` "store of view models"*: same problem as
  above, plus invented infrastructure.

Hoisting to `MainWindow` is just SwiftUI working as designed —
parent owns the state, child renders it.

**Implications.**
- `MainWindow` has `@State var logFeedVM: LogFeedViewModel?` and
  `@State var storagesVM: StoragesViewModel?`.
- A single `.task(id: env.viewingSessionId)` block creates/destroys
  both when the session changes. Tab switches don't invalidate
  the task id, so the VMs survive.
- `LogFeedViewModel.sessionId` had to flip from `private` to
  internal so `MainWindow` can compare it against
  `env.viewingSessionId` and decide whether to replace.
- `StoragesView` no longer self-bootstraps; its `bootstrap()`
  call moved up into the same `MainWindow` task and runs
  *before* `storagesVM` is published — preserves the
  subscribe-before-first-request ordering that D52 fixed.
- Side benefit: the same `storagesVM` is what the toolbar's
  device badge reads from, so `applicaster.v2` metadata is
  visible across every tab not just Storages.

**Trade-offs.**
- Eager VM construction on session change, even if the user
  never visits that tab. Cheap (a subscription + one query) so
  not worth lazy-loading.

---

## D33. App-level `ToastCenter` for action feedback

**Status:** Accepted (2026-05-19)

**Decision.** Add `ToastCenter` — an `@Observable @MainActor`
service injected via `.environment(_:)` from `LoggerNextApp` — and
a `ToastPresenter` view that floats one toast at a time at the top
of the window. Every primary user action (copy, delete, save,
bookmark toggle, filter change, …) calls `toasts.success(…)`,
`toasts.info(…)`, or `toasts.error(…)`.

**Why.** Actions used to be silent. Right-click → "Copy Message"
performed the copy but gave no feedback; users couldn't tell if it
landed. Worse, the bookmark popover race (the "first bookmark not
shown" bug) was effectively invisible without confirmation. A
2-second floating chip is the macOS-native pattern (Notification
Center–style) and costs nothing.

**Alternatives considered.**
- *NSAlert on each action*: modal, disruptive, wrong tool.
- *Status-bar label that's always visible*: takes permanent
  vertical space, ages out poorly.
- *Pulse the changed UI element*: hard to do consistently across
  the 20+ places we want feedback, and the eye misses pulses
  outside the focal area.

**Implications.**
- `LoggerNext/Features/Shared/Toast.swift` is the new home:
  `Toast` value type, `ToastCenter` controller, `ToastPresenter`
  view.
- `ToastPresenter` is `.overlay(alignment: .top)` on
  `MainWindow.body`, with `.allowsHitTesting(false)` so the chip
  never blocks underlying clicks.
- `MainWindow`, `LogFeedView`, `StoragesView`, `SessionsView`,
  and every helper that touches the clipboard reads
  `@Environment(ToastCenter.self)` and calls into it.
- Toast presets: green check for success, blue info-circle for
  passive actions like filter changes, red triangle for errors
  (longer dismiss — 3s). UUID-keyed auto-dismiss so back-to-back
  toasts don't cut each other off.

**Trade-offs.**
- One toast at a time — back-to-back actions replace the
  previous chip rather than queueing. Intentional: users want
  feedback on the *latest* thing they did.
- Toast lives at the window level; popovers and sheets render
  over the toast (correct z-order). If we ever want a sheet to
  itself fire toasts, the sheet would need its own
  `ToastPresenter` overlay or to pass results back. Not a
  current pain point.

---

## D34. Persist device fingerprint per session

**Status:** Accepted (2026-05-19)

**Decision.** Capture `app_name`, `app_version` (`version_name`),
`device_model`, `platform`, and `os_version` from the SDK's
well-known `applicaster.v2` session-storage namespace and write them
onto the session row itself. Migration `v3_session_device_info` adds
five nullable TEXT columns. `LogStore.recordStorageSnapshot` runs a
small `harvestDeviceInfo` step whenever a session-namespace snapshot
arrives, and `setSessionDeviceInfo` patches the row via `COALESCE`
so later snapshots don't clobber earlier fields they don't carry.
A new `Change.sessionUpdated(Session)` broadcast lets the Sessions
list refresh its rows.

**Why.** When a user opens a past session they need to know which
build of which app they're looking at. Without persistent
fingerprint data, the only context for a session was its start
timestamp — useless for "which of these is the iPhone 15 Pro Max
crash?" Surfacing the fingerprint on the Sessions list and in the
toolbar makes session identification instant.

**Alternatives considered.**
- *Compute on-demand by reading the latest snapshot each session
  needs to render*: N queries to paint the Sessions list. Bad
  scaling, plus snapshots may not exist for older sessions.
- *Single JSON blob column*: defeats the "group by device model"
  queries we might want later (analytics, debugging cohorts).
- *Capture from a synthetic SDK event*: would require an SDK
  protocol change. `applicaster.v2` already contains this data.

**Implications.**
- Schema v3 adds: `app_name`, `app_version`, `device_model`,
  `platform`, `os_version` (all nullable TEXT) on `session`.
- `Session` domain struct grows matching optional properties.
- `LogStore.setSessionDeviceInfo(id:…)` uses `COALESCE` so a
  later partial snapshot doesn't blow away an earlier complete
  one.
- `Change.sessionUpdated(Session)` joins the existing change
  cases. `SessionsViewModel` reloads on it.
- `SessionListItem.appLabel` / `deviceLabel` derived properties
  drive the new SessionRow subtitle line.
- `StoragesViewModel.appContext` still computes from
  `snapshots[.session]` for the toolbar badge — they were both
  added in the same pass but they read from different sources:
  the badge wants what's currently in memory (so it updates as
  storage refreshes); the session list wants what was persisted
  (so past sessions remember).

**Trade-offs.**
- Sessions recorded BEFORE this migration ran don't auto-backfill;
  their device columns stay `NULL` and Session list rows fall
  back to the timestamp-only layout. A one-shot backfill on app
  launch (walk sessions, fetch latest `.session` snapshot, harvest
  if non-empty) would close this gap; deferred until someone
  complains.
- Five columns is more than strictly necessary — `device_model`
  alone covers most needs — but the others (platform, os_version,
  app_version) are cheap to store and useful for future queries.

---

## D35. Hide device-write affordances when viewing a past session

**Status:** Accepted (2026-05-19)

**Decision.** When the session being viewed is not the live session
(`env.currentSessionId != vm.sessionId`), the Storages tab hides
its device-writing controls entirely:
- Top bar: "Add key", "Auto-refresh", and "Reload" are not
  rendered.
- Namespace rows: "+ add-inside" and the scalar-row trash are not
  rendered.
- Inner key/value rows: trash is not rendered.

Read-only affordances stay visible across both modes: copy
buttons, expand-value popover, layer tabs, search, right-click
copy menus, and Export/Clear (which act on local cache, not the
device).

**Why.** Those buttons would silently no-op on past sessions
because the device that recorded the session is gone — any write
would either go nowhere or land on a *different* device that
happens to be connected now. The previous behavior was
"disabled with tooltip", but disabled-tease is a worse UX than
"not shown" when the action can never apply. The user shouldn't
have to inspect tooltips to learn the action is meaningless.

**Alternatives considered.**
- *Disable with explanation tooltip*: previous behavior. Too
  subtle — users see the buttons and don't read the tooltip.
- *Hide everything including copy/export*: too aggressive;
  copying past data is exactly what past sessions are useful
  for.
- *Cross-route writes to the currently-connected device*:
  semantically wrong; the user thinks they're editing this
  session's state.

**Implications.**
- `StoragesTopBar` and `NamespaceRow` gain a private
  `isViewingLiveSession` check reading
  `env.currentSessionId == vm.sessionId`.
- `InnerKeyRow` takes an explicit `isLiveSession: Bool` param
  threaded from its parent (doesn't have direct env access).
- Empty-state message branches on the same flag:
  - live, no snapshot → "Click Reload to fetch"
  - past, no snapshot → "No data was captured during this session"
- Same rule applies to disconnect mid-session: while connected
  you can write, once disconnected the buttons hide until
  reconnect.

**Trade-offs.**
- A live session that briefly disconnects (e.g., device sleeps)
  loses its editing buttons until reconnect. Acceptable — they
  wouldn't work anyway, and reappearing is automatic.

---

## D36. Distribution: GitHub Pages landing page + stable Beaver.zip

**Status:** Accepted (2026-05-19)

**Decision.** Add `docs/index.html` as a one-page install landing
page at `https://applicaster.github.io/Beaver/` and have CI upload
two artifacts per release: the existing versioned
`Beaver-X.Y.Z.zip` AND a stable-named `Beaver.zip` (a copy of the
same content). The stable name unlocks GitHub's
`/releases/latest/download/Beaver.zip` redirect, which always
points at the newest non-prerelease build. The landing page's
Download button targets that redirect.

**Why.** First-time installs needed a single URL to share — "go to
the GitHub Releases page and pick the right asset" is too many
steps for non-developer users. Sparkle handles updates after
install; this fills the gap before install.

**Alternatives considered.**
- *DMG distribution*: prettier first-install UX (drag-to-Apps
  background), but adds `create-dmg` + an additional notarize
  step. Punted; the zip flow is fine for an internal tool.
- *Direct-link to versioned zip on the landing page, update the
  page on every release*: bad — the link rots between releases.
- *Host the zip ourselves (S3, CDN)*: adds infrastructure we
  don't need. GitHub Releases is already serving the data.

**Implications.**
- `docs/index.html` joins `docs/appcast.xml` in the
  GitHub-Pages-served folder. Single-file HTML, dark-mode aware
  via `prefers-color-scheme`, no JS.
- CI's release job now copies `build/Beaver-${VERSION}.zip` to
  `build/Beaver.zip` and uploads both via `gh release create`.
- README's "Install (end users)" section points at the landing
  page and the redirect URL instead of the per-release Assets
  section.
- One URL to share with the team:
  `https://applicaster.github.io/Beaver/`.

**Trade-offs.**
- Two copies of the same bytes per release — ~30 MB each, so
  60 MB. GitHub Releases storage is free for public repos at the
  scale we care about.
- The landing page version isn't auto-updated; it's a static
  page. If we ever want to show the current version on the page,
  that's a small JS fetch against the GitHub API. Skipped for
  now.

---

## D37. Storages UI density polish + expand-value popover

**Status:** Accepted (2026-05-19)

**Decision.** Inner-row font goes from `.caption` monospaced (12pt
/ 3pt vertical padding) to `.callout` monospaced (13pt / 6pt
vertical padding). Add zebra striping (every other inner row gets
`Color.secondary.opacity(0.04)`). Add a hover-revealed
`rectangle.expand.vertical` button on long strings (>60 chars) and
all containers; clicking opens a 540×380 popover with the full
value monospaced + scrollable, header showing key name and a copy
button. Namespace tab chips bump from `.caption.semibold` /
padding 10/5 to `.subheadline.semibold` / padding 14/7.

**Why.** D31 removed the right-side detail pane, so long values
(base64 PNGs, JWT payloads) had no escape hatch from the truncated
single-line view. And the dense inner-row list (100+ keys in a
typical `applicaster.v2`) was a wall of text at the previous font
size. Three small polish moves restored readability without
re-introducing the detail pane.

**Alternatives considered.**
- *Bring the detail pane back*: regression on D31. Vertical real
  estate matters more.
- *Wrap long values inline*: row heights become unpredictable,
  Tables panic on irregular heights in macOS Tahoe (see fixes
  around D60).
- *Auto-truncate at a smarter point (e.g., middle ellipsis)*:
  helps marginally but doesn't help "I need to read the whole
  base64 blob".

**Implications.**
- `InnerKeyRow` gains `canExpand` computed property + a new
  `StorageValuePopover` view.
- Zebra needs an index, so `ForEach(Array(children.enumerated()),
  id: \.element.id)` threads `rowIndex` into each row.
- `NamespaceTab` styling values changed; toolbar height in
  `StoragesTopBar` later got an explicit `.frame(height: 48)` so
  the row matches `LogFeedFilterBar`'s height regardless of
  which inner control is tallest.

**Trade-offs.**
- "Long string" threshold (60 chars) is heuristic; some 50-char
  values might benefit from expand too. Tunable later if the
  cutoff bothers anyone.
- Popover width is fixed at 540pt. A truly huge JWT or asset URL
  could overflow horizontally; scrolling works but the user
  might miss it. Acceptable for now.

---

## D38. Source-tree rename `LoggerNext` → `Beaver` (revises D21)

**Status:** Accepted (2026-05-20), revises D21

**Decision.** Rename the visible parts of the codebase from the
codename `LoggerNext` to the user-facing brand `Beaver`:

- `LoggerNext.xcodeproj` → `Beaver.xcodeproj`
- `LoggerNext/` → `Beaver/`
- `LoggerNextTests/` → `BeaverTests/`
- `LoggerNextUITests/` → `BeaverUITests/`
- `LoggerNextApp.swift` → `BeaverApp.swift`, `struct LoggerNextApp`
  → `struct BeaverApp`
- `LoggerNext.entitlements` → `Beaver.entitlements`
- Xcode target / scheme name `LoggerNext` → `Beaver`
- `PRODUCT_NAME = LoggerNext` → `PRODUCT_NAME = Beaver` (build
  output is now `Beaver.app` directly, no post-build rename
  needed in `release.sh`)
- SPM library/target name `LoggerNextCore` → `BeaverCore`
- Notification.Name strings `LoggerNextJumpToBookmark` /
  `LoggerNextJumpToTime` → `BeaverJumpToBookmark` /
  `BeaverJumpToTime` (and their static accessors)
- User-facing UI strings (e.g., "Unknown to LoggerNext" in the
  command-help popover) → "Unknown to Beaver"

**Kept stable, intentionally:**

- `PRODUCT_BUNDLE_IDENTIFIER = com.applicaster.LoggerNext` (and
  the test bundle IDs). Changing it would break Sparkle in-place
  upgrades for every existing install — Sparkle uses bundle ID
  + version to decide whether a download is an upgrade.
- `~/Library/Application Support/LoggerNext/store.sqlite` — the
  on-disk persistence anchor. Changing it would orphan every
  existing user's sessions, bookmarks, storage snapshots, and
  saved filters. A migration could move the data, but the cost /
  risk ratio is wrong for an internal tool.
- `DispatchQueue` label `com.applicaster.LoggerNext.WSServer` —
  mirrors the bundle ID for consistency in Console.app and
  Activity Monitor.

Each of these has an in-code comment explaining the
"intentionally LoggerNext, see D38" reasoning so future
maintainers don't reflexively rename them.

**Why now (revising D21).**

D21's original "don't rename" was correct at the time — early
in development, the bundle ID and on-disk path concerns
dominated, and the codebase didn't have enough surface area
yet to make the codename leakage really painful. Six months
later, the codebase is many tens of files. Every new
contributor / future-me reading the source has to mentally
substitute "this thing called LoggerNext is the same product as
Beaver". The cost of that ongoing cognitive overhead exceeds
the one-time cost of the rename.

D21's actual blockers (bundle ID + on-disk path) are still
respected — they stay as `LoggerNext`. Only the visible source
tree is rebranded. So D38 doesn't contradict D21; it scopes
D21 down to the two identifiers that really must not change.

**Alternatives considered.**

- *Full rename including bundle ID + Application Support path*:
  requires a one-shot data migration on first launch of the
  renamed app + new Developer ID provisioning + verification
  that Sparkle in-place updates work when the upgrading bundle
  has a different ID than the installed one. Doable, ~1–2 days
  of work plus careful testing, but adds risk that an existing
  user might lose their session history if migration has a bug.
  Punted unless there's a concrete reason (App Store submission,
  team transfer, …).
- *Do nothing*: keeps the cost-of-confusion that drove this
  decision.

**Implications.**

- Anyone with a local checkout needs to close Xcode, pull, and
  reopen `Beaver.xcodeproj`. Xcode's user-state files
  (`xcuserdata`) under the old `.xcodeproj` are abandoned, which
  loses breakpoint and bookmark positions — acceptable.
- CI's `Beaver.xcodeproj` reference is already updated; first
  CI run after the rename rebuilds the SPM cache once.
- `release.sh`'s post-build `LoggerNext.app` → `Beaver.app`
  rename step is gone — the build directly produces
  `Beaver.app` now.
- README's "internal name" disclaimer was updated to point at
  D21 + D38 together and to clarify which identifiers are
  intentionally still `LoggerNext`.

**Trade-offs.**

- Discoverable inconsistency: a new contributor opens the app's
  Application Support folder and finds `LoggerNext/`, not
  `Beaver/`. The in-code comment + this DECISIONS entry are
  the doc trail; nothing prevents momentary confusion.
- Bundle ID looks like a brand name in `defaults`, Keychain,
  and `codesign -d`. Invisible to end users; only matters to
  devs who actively look.

---

## D39. Network tab: store raw network payloads, filter in memory

**Status:** Accepted (2026-09-23)

**Decision.** Add a `network` frame type (PROTOCOL.md §4.3) and a
Network tab, with these choices:

1. **Store the raw payload, re-parse on read.** `network_entry` keeps
   `payload_json` verbatim (migration `v5_network_entry`) instead of a
   column per field. `NetworkEntry.parse` is the single parser, called
   both by the live decode path (`ProtocolDecoder.decodeNetwork`) and
   by `LogStore.networkEntries` when a session is reopened. A new
   optional field on the wire needs a `NetworkEntry.parse` change and
   nothing else — no schema migration, no backfill.
2. **Filter in memory.** `NetworkFilter.matches` runs as a plain
   `Array.filter` over the session's `entries` array, not a SQL
   `WHERE` clause. `NetworkViewModel` stores the result and redoes it
   only when the filter, bookmarks or entries change; an append
   filters just the new rows, and search edits are debounced. Ceiling:
   a search re-scans every body, fine up to a few thousand requests
   per session; move to SQL, the way the Log feed does for `event`,
   if a session ever gets much bigger.
3. **`clearEvents` keeps network rows.** `clearEvents` deletes from
   `event` and `event_bookmark` only. Network rows (and their
   bookmarks) go only when the session is deleted, through the
   `ON DELETE CASCADE`. *Revised 2026-09-23:* it first deleted
   `network_entry` too, treating requests as a stream like `event`. No
   UI calls `clearEvents` today (the Log feed's Clear only hides rows),
   so this is a store-API rule: clearing log events must never take the
   request history with it. The Network tab has its own Clear, which
   only hides rows.
4. **Rows are kept in arrival order, not start time.**
   `LogStore.networkEntries` reads back `ORDER BY id`, matching the
   order `NetworkViewModel` builds live by appending each new row as
   it arrives. Arrival order is completion order, since the SDK sends
   a `network` frame only once a request finishes (PROTOCOL.md §4.3,
   "no pairing") — so a live session and a reopened one show requests
   in the same order, even though two requests can finish out of the
   order they started in.
5. **The Log feed keeps the SDK's duplicate `event`, on purpose.**
   quick-brick-xray sends each finished request as both a `network`
   frame and a regular `event` frame (subsystem
   `native_application/network_requests`). Beaver doesn't suppress the
   `event` copy: it's the only place a user watching the live feed
   (not the Network tab) sees the request happen, and de-duplicating
   would require matching a `network` frame to an unrelated `event`
   frame with no shared id — see §4.3, "no pairing".

**Why raw-payload-and-reparse over a normalized table.** The
alternative — a column per `NetworkEntry` field — was rejected because
every optional field the SDK might add (a new `timing` sub-field, a
`cache` flag, …) would need a migration before Beaver could store it,
and old rows would need backfill or nullable columns forever. One
parser, run twice (decode, reopen), is a smaller surface than a
migration on every SDK addition. `event` already sets this precedent:
`data_json` / `context_json` are opaque blobs for the same reason.

**Alternatives considered.**
- *Normalized columns per field*: rejected above.
- *SQL-side filtering* (`WHERE method = ? AND status BETWEEN ? AND ?`,
  etc.): more correct at scale, but `NetworkFilter` also matches
  free-text search across headers/bodies, which doesn't map cleanly
  to SQL without FTS. Punted until the in-memory ceiling is actually
  hit; the Log feed's own `LIKE`-based approach (D15) suggests a SQL
  rewrite is worth doing the same way if the day comes.
- *Clear `network_entry` with events*: the first version did, as a
  stream like `event`; reverted (see 3) because clearing log noise
  shouldn't cost the request history.

**Android.** iOS sends `network` frames today
(quick-brick-xray ≥ [#2676](https://github.com/applicaster/Zapp-Frameworks/pull/2676)).
Android support is open as
[applicaster/Zapp-Frameworks#2869](https://github.com/applicaster/Zapp-Frameworks/pull/2869)
(`NetworkEntryMapper.kt`), pending merge — Beaver needs no change to
receive it once merged, since the wire shape is the same `network`
frame (see PROTOCOL.md §4.3 for the two platforms' minor differences
in header joining and `startTime` derivation).

**Implications.**
- `ProtocolDecoder.InboundPacket.network(NetworkCapture)` and
  `.malformedNetwork` join `.event` / `.storage` and their existing
  error cases; `BeaverApp.handleInbound` routes `network` the same way
  `event` and `storage` are routed, so a malformed `network` frame
  produces one `decode failed: malformedNetwork(...)` warning event
  and nothing else — it never surfaces as "unknown packet type".
- `LogStore.Change.networkAppended(sessionId:)` is a new broadcast
  case; `NetworkViewModel` subscribes to it the same way
  `StoragesViewModel` subscribes to `.storageUpdated`.

---

## D40. Payload search is `LIKE` behind a toggle; the FTS table goes

**Status:** Accepted (2026-09-23). Amends D15.

**Decision.** Search and Exclude can also match an event's `data`
payload, opt-in via a `{}` chip in either pill (`Filter.searchPayloads`,
saved with presets from migration v8). It's `LIKE` / `REGEXP` over
`COALESCE(data_json, '')`. Migration v7 drops `event_fts` and its two
triggers, which D15 had kept unused.

**Why not a trigram FTS5 index.** Measured on a copy of a real 2.8 GB
store (261k events, 1.79 GB of `data_json` when capped at 64 KB per
row):

| | trigram FTS5 (largest session, 67k events, 610 MB of payload) |
|---|---|
| build | 82 s |
| disk | +1.55 GB (≈2.5× the indexed text) |
| query `"player"` | 36 ms, vs ~600 ms for `LIKE` over `data_json` |

Queries were fast, but extrapolated to the whole store the migration
would take ~4 minutes and add ~4.5 GB. Every live insert would
tokenize up to 64 KB of payload, and deleting a session would
re-tokenize every row it held. That's too much to pay just so a toggle
can be quick. `LIKE` costs nothing until the toggle is on, and then
only for the query that asked.

**Dropping `event_fts`.** The drop took 11 ms on the same store copy (the
old index covered only short text columns, 24 MB). Inserts and
session deletes no longer pay the trigger.

**Launch cost.** v7 + v8 on a copy of the real store brought to v6,
opened through `LogStore` in release: **0.16 s**
(`BEAVER_MIGRATION_DB=… swift test -c release -Xswiftc -enable-testing
--filter MigrationBenchmark`). The first run took 7.65 s. The time
wasn't the SQL: GRDB's default `foreignKeyChecks: .deferred` re-checks
every foreign key in the database after each migration, a full scan of
about 3.8 s here. Both migrations are registered `.immediate`, since
neither touches a keyed row. Future migrations on big tables should
consider doing the same.

**Also in this change (D14 follow-ups).**
- `LIKE` escapes `%`, `_` and `\` (`ESCAPE '\'`): typing `100%`
  finds `100%`.
- `REGEXP` terms run with `(?i)`, like `LIKE` and the highlighter.
- A regex that doesn't compile adds no constraint and outlines its
  pill in red, instead of silently showing zero rows (D14's "produces
  zero rows" no longer holds).

**Alternatives considered.**
- *Trigram FTS5 for terms ≥ 3 chars, `LIKE` below.* Measured above.
- *Payloads always searched.* ~600 ms per keystroke on a big session.

---

## D41. The Log feed appends instead of refetching

**Status:** Accepted (2026-09-23). Amends D16.

**Decision.** A live append no longer runs `reload()`. The feed keeps
a watermark: the highest event id at the time of its last read.
`.appended` then fetches only `id > watermark`, with the loaded
filter (`LogStore.feedTail`). Rows are read by rowid range under
`NOT INDEXED`, so the session indexes never walk the whole session.
Counts are incremented. `FeedRows` merges the new rows into the
loaded ones and regroups only from the insertion point. A full
`feedSnapshot` still runs on filter change, Clear, and when the feed
grows a tenth past its cap.

The snapshot now reads the *newest* rows (`ORDER BY … DESC LIMIT`),
so a session past the 1M cap drops its oldest rows, not the arriving
ones. It counts only when the cap was hit.

**Why merge rather than append.** Arrival order isn't timestamp order:
on the reference store 20,808 of 67,035 events in one session arrived
after an event with a later timestamp, up to 21 s late. Appending
would misorder them, and a reload per late event would undo the win.

**Measured** (`BEAVER_BENCH=1 swift test -c release -Xswiftc
-enable-testing --filter FeedBenchmark`, 100k synthetic events,
20 per append, median of 10):

| | before (2×COUNT + SELECT all + regroup) | after (tail + merge) |
|---|---|---|
| unfiltered | 149 ms | 0.30 ms |
| search "player" | 44 ms | 0.21 ms |

"Before" counts the regroup once. It used to run on every `body`
pass as a computed property.

---

## D42. The Log-feed filter outlives its session; selection outlives a filter change

**Status:** Accepted (2026-09-23). Extends D32.

**Decision.**
- When the viewed session changes (reconnect, or picking another one),
  the new `LogFeedViewModel` starts with the previous one's filter,
  minus Clear's `hiddenThroughEventId`, which is an event id from the
  old session. The filter is also remembered in `UserDefaults`
  (`logFeed.lastFilter`, JSON of `Filter`), so the first session after
  a relaunch starts with it too.
- A filter change keeps the selection. Once the new snapshot lands,
  selected events that still match are re-selected, on whichever rows
  now show them, and the first is scrolled into view. The table still
  passes through the empty state D32's crash workaround needs.
- "Show in Context" on a row clears the filter, keeping Clear unless it
  hides that row, and lands on the row among its neighbours.

**Alternatives considered.**
- *A saved filter marked Default.* Deferred. Remembering the last
  filter covers relaunch without a new setting, and presets still work
  as before. Added in D82, which takes precedence when one is set.
- *Store the last filter in the database.* It's a per-user view
  preference, not session data. `UserDefaults` already holds the
  column layout.

**Trade-off.** A stored filter from before a `Filter` field was added
won't decode, and the feed starts unfiltered once.

---

## D43. The MCP server lives inside Beaver.app

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M1).

- **Why:** only the running app has the live WebSocket to the device
  (commands, storage, phase 2), the live UI state (`ui_*`), and the
  actors that already serialize access to the store.
- **Alternatives:** (a) a stdio CLI reading `store.sqlite` read-only:
  works without Beaver running, but cannot send anything to the
  device or touch the UI, and adds a second writer-adjacent process
  on the database; (b) both.
- **To change:** a stdio shim can be added later as a thin proxy to
  the HTTP endpoint, without changing tools.

---

## D44. Transport: stateless Streamable HTTP, POST only

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M2).

- **Why:** every mainstream client supports HTTP servers directly
  (`claude mcp add --scope user --transport http …`). Stateless POST is a small
  amount of code on `NWListener`, which the project already uses, and
  matches what the SDK ships on the device.
- **Alternatives:** full Streamable HTTP with an SSE stream and
  sessions (needed only for server-initiated messages: `list_changed`,
  progress, log push); stdio (impossible for an app that is already
  running).
- **To change:** adding `GET` + SSE is additive; tools are unaffected.

---

## D45. Loopback only, port 9081, Origin check, no auth token

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M3).

- **Why:** agents run on the same Mac. Loopback plus an Origin check
  blocks other machines and browser pages (DNS rebinding). A token
  would add setup steps for every client while protecting only
  against local processes, which already run as the user.
- **Alternatives:** bind all interfaces (remote agents; exposes
  device data to the LAN); bearer token in the client config.
- **To change:** a token is an extra header check plus a "Copy setup
  command" that includes it.
- **Implemented:** `MCPHTTPListener.stop()` is `async` and only
  returns once the listener has actually reached `.cancelled` —
  `NWListener.cancel()` doesn't free the port synchronously, so an
  immediate rebind on the same port could otherwise see
  `EADDRINUSE`. `start()` and `stop()` are safe against overlapping
  calls: a `start()` racing a `stop()`, or two `start()`s, resolve to
  exactly one live listener. `Origin: null` is rejected, not
  allowed — a sandboxed iframe, `data:` or `file:` page sends exactly
  that origin, so treating it as trusted would defeat the check;
  only an absent `Origin` (every non-browser MCP client) passes
  without a loopback host. A `POST` with a non-empty body also needs
  `Content-Type: application/json` (parameters ignored, case
  folded), rejected otherwise with `415` — without it, a page could
  send a same-origin `text/plain` body with no preflight and still
  reach a tool.

---

## D46. On for everyone in phase 1; one toggle in the app menu

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M4).

- **Why:** agreed with the user (2026-09-23). The value is in agents
  finding it with no setup; the risk is bounded by M3 and by nobody
  outside the team knowing the feature exists. Customers get it too
  (same `Beaver.zip`).
- **Alternatives:** opt-in toggle; see M24 for access control.
- **To change:** flip the `@AppStorage` default, or settle M24.
- **Implemented:** `AgentAccess` guards `start`/`stop` with a
  generation counter — whichever call happens last wins over any
  interleaved one — and the app serializes applying the toggle (it
  awaits the previous apply before starting the next), so a quick
  off→on click can't leave two listeners racing for the port.

---

## D47. Destructive tools are allowed; the client confirms

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M5).

- **Why:** agreed with the user. MCP clients already ask before
  calling a tool (Claude Code's permission prompt), and
  `destructiveHint` tells them which ones deserve care. A second
  confirmation inside Beaver would steal focus, which contradicts
  M12.
- **Alternatives:** a "Allow destructive agent actions" setting;
  per-call confirmation in Beaver.
- **To change:** the handler checks one setting before running any
  tool with `destructiveHint`.

---

## D48. Tool names are `group_verb` with underscores

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M6).

- **Why:** the Claude API restricts tool names to `[a-zA-Z0-9_-]`,
  and clients prefix server names (`mcp__beaver__logs_query`). Dots
  work in some clients and not others.
- **Alternatives:** dots, like the SDK (`logs.tail`).
- **To change:** a rename is a breaking change for agents' saved
  permissions, so do it before release or not at all.

---

## D49. Tools only: no resources, prompts or subscriptions

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M7).

- **Why:** tools are the one primitive every client supports well.
  Resources and subscriptions would duplicate `*_get` and
  `logs_wait`, and subscriptions need the SSE stream M2 leaves out.
- **To change:** additive.

---

## D50. One tool per capability, grouped (30 tools)

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M8).

- **Why:** agents choose better between named, narrow tools than
  between modes of one giant tool. 30 is well within what clients
  handle.
- **Alternatives:** a few "god tools" (`query(kind, …)`); one tool
  per UI control (hundreds).
- **To change:** merge within a group; the drift test and `MCP.md`
  follow.
- **Implemented:** the groups live in `Beaver/MCP/Tools/*.swift`
  (`StatusTools`, `LogTools`, `NetworkTools`, `StateTools`,
  `GuideTool`); `Beaver/MCP/BeaverTools.swift` is the registry
  (`BeaverTools.all`), not the catalog itself.

---

## D51. Default session: live → viewed → most recent

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M9).

- **Why:** matches what a person means by "the logs" when a device
  is connected, and still works offline or on imported sessions.
  Echoing the chosen id prevents silent confusion. What happens
  across a reconnect is M26.
- **To change:** one function, `ToolContext.resolveSession`.
- **Implemented:** "most recent" and `sessions_list` both order by
  `started_at DESC, id DESC` — the same tie-break everywhere a
  session is picked, so same-millisecond sessions never disagree
  between the store, `resolveSession`, and the list.
  `sessions_list(source:)` accepts `live` / `imported` / `any` and
  rejects anything else with an error, rather than silently ignoring
  an unrecognized value.

---

## D52. Results: text + `structuredContent`, hard caps, id cursors, filter = `Filter`

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M10).

- **Why:** text is what models read best; structured data is there
  for clients and scripts. Caps protect the agent's context from a
  100k-event session. Id cursors are stable while events stream in.
  Reusing `Filter` means the agent and the UI can never disagree on
  what a filter matches.
- **To change:** caps live in `ToolText` (`Beaver/MCP/ToolInput.swift`),
  plus a few per-tool literals (e.g. `logs_query`'s 2 KB `includeData`
  cap) — not `BeaverTools.swift`, which is only the tool registry.
- **Implemented:** facet structured lists (`logs_facets`) are capped
  at 100 subsystems / 100 categories, with `subsystemsMore` /
  `categoriesMore` counting the rest. Payloads everywhere are capped
  at 256 KB with an explicit `truncated` flag rather than a silent
  cut. An unknown host or subsystem in a filter fails with the
  closest real names, not an empty result. Every tool result carries
  a non-empty `Next:` suggestion.

---

## D53. `logs_wait` is a long-poll with a timeout ≤ 60 s

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M11).

- **Why:** the "act, then observe" loop is the most common agent
  pattern here. Long-poll needs no push channel (M2); it polls the
  store every 250 ms rather than using `LogStore.changes()` — same
  behavior, a third of the code, since appends are already batched
  at 50 ms anyway.
- **Alternatives:** the agent polls `logs_query` in a loop (slower,
  noisier); resource subscriptions (need SSE).
- **To change:** the max is a constant; client-side tool timeouts
  (e.g. Claude Code's `MCP_TOOL_TIMEOUT`) must stay above it.
- **Implemented:** the result also carries `total` (how many events
  matched) and `hasMore` (whether `limit` cut the batch), alongside
  the matching events themselves.

---

## D54. Background UI: agents change state, never input

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M12).

- **Why:** agreed with the user. The agent configures Beaver without
  interrupting the person; the window reflects the change whenever
  it is looked at. `reveal` is explicit.
- **How:** tab, selection and a reveal counter move from
  `MainWindow`'s `@State` to `AppEnvironment` (§7).
- **Alternatives:** Accessibility / synthetic clicks (takes over the
  mouse, needs a TCC grant, breaks on any layout change); no UI
  tools.
- **To change:** the `AgentUI` protocol is the boundary; new UI tools
  add members to it.
- **Implemented (PR 3):** `UIState` (BeaverCore) is the window state an
  agent reads and sets; `AppEnvironment` holds its fields
  (`selectedTab`, `viewingSessionId`, `activeFilter`, `networkFilter`,
  `storageLayer`, `storageSearch`, `selectedEventId`,
  `selectedNetworkId`) and applies `AgentUI.show(UIChange)`.
  `reveal()` is a method on `AppEnvironment`, not a counter, and the
  only code that activates Beaver. The view models keep their own
  properties: they start from env, and `UIStateSync` (a modifier on
  `MainWindow`) keeps both sides equal — env → models for an agent,
  models → env for the person — as `activeFilter` already did (D26).
  Two selection fields, not one, because the Log feed and Network each
  keep theirs. A row hidden by a filter fails for an agent with the call
  that shows it; `filter: {}` shows every event, including cleared ones.
  `BeaverUITests/AgentFocusUITests` checks that nothing takes focus
  without `reveal: true`. `reveal()` forces activation
  (`NSApp.activate(ignoringOtherApps: true)`) because macOS 14+'s
  cooperative `activate()` is declined for a background app;
  `AgentFocusUITests` covers it, and a minimised window counts as open,
  with `reveal()` restoring it.

---

## D55. Agent guidance: `instructions` + descriptions + `MCP.md`; no skill file

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M13).

- **Why:** `instructions` reach every client with no setup, including
  agents working in the app repos rather than this one. `MCP.md` is
  for humans and review. A skill would be a third copy to keep in
  sync.
- **To change:** add `.claude/skills/beaver/SKILL.md` if agents show
  misuse that instructions do not fix.
- **Implemented:** `MCP.md` lives at `Beaver/Resources/MCP.md`
  (bundled into the app via SPM `resources: [.copy("Resources/MCP.md")]`),
  not at the repo root.

---

## D56. MCP code lives in `BeaverCore`; UI is reached through a protocol

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M14).

- **Why:** `swift test` covers the server, listener and every tool
  headlessly. `AgentUI` has one live implementation
  (`AppEnvironment`) and one fake, and exists because
  `AppEnvironment` is excluded from the SPM target.
- **To change:** nothing else depends on the split.

---

## D57. Tools reach the device through `DeviceLink`, implemented by `WSServer`

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M15).

- **Why:** storage and command tools need a fake device in tests. The
  protocol is two methods: `send(command:)`, and in phase 2
  `send(mcp:)`.
- **To change:** adding a method adds it to `WSServer` and the fake.
- **Implemented:** PR 2. `DeviceLink` has one method, `send(command:)`;
  `WSServer` conforms as is. `ToolContext` is `{ store, ui, device,
  watches, now }`. Tools that need a live device go through
  `ToolContext.requireDevice`, which also checks `deviceId` (only
  `"current"` today, M25/D65).

---

## D58. `storage_set` / `storage_delete` behave exactly like the Storages screen

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M16).

- **Why:** same wire limitation (no quoting, PROTOCOL.md §3.2), same
  read-back verification. The agent gets the same honest "device
  didn't apply this" as a person.
- **To change:** shared code in `StorageCommand`; both paths move
  together.
- **Implemented:** PR 2. The read-back loop moved out of
  `StoragesViewModel` into `StorageCommand.sendAndVerify`, which both the
  Storages tab and the tools call. Outcomes are `applied`, `notApplied`
  and `noAnswer` (no snapshot within ~3 s). A value `valueProblem`
  refuses is a tool error with the reason, not a `rejected` result; keys
  and namespaces with whitespace are refused the same way.
  `storage_snapshot(refresh: true)` (the default) sends `storage.list` and
  waits for the answer via `StorageCommand.refresh`.

---

## D59. Agent activity journal: every call, agent notes, badges; not in exports

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M17).

- **Why:** agreed with the user (2026-09-23). The person needs to see
  what the agent did, notice when something new happens, and jump to
  what the agent found, all without the window taking focus (§7.2).
  Recording in the dispatcher means no tool can forget to log. A
  separate table keeps agent activity out of session exports, which
  go to customers and zapp-support. `journal_note` lets the agent say
  something to the person with clickable links, which a tool-call
  list cannot.
- **Volumes:** journal for everything, toasts for destructive calls
  and `attention` notes, a macOS notification for `attention` notes
  while Beaver is in the background (M28).
- **Alternatives:** toasts only (gone when missed, no history);
  synthetic `beaver.agent` events in the session (would end up in
  exports); `os_log` only (invisible).
- **To change:** kinds, cap and badge rules are constants in
  `AgentJournal`; the panel is one view. A `journal_list` tool for
  agents is additive if a use appears.
- **Implemented:** every `tools/call` is journaled, including a call
  naming an unknown tool (recorded as an error row under that name).
  PR 2: notes (`journal_note`, kind `note`) carry `level` and
  `links_json`; a tool's result can set both, plus a notice stored in
  `error` with `is_error = 0` ("Not notified: …"). Watches and the
  disconnect after an agent's command write rows through
  `AgentJournal.post`. The app reads new rows to raise toasts (destructive
  calls; attention notes) and the Dock badge (unseen attention notes).
  `journal_note` returns no note id: the dispatcher writes the row after
  the tool returns, and no tool takes one.
  **PR 3:** every entry links to what it points at. Links are
  `[JournalLink]` in `links_json` (`[{"eventId":…}]`, the shape
  `journal_note(links:)` takes); reads that point at something
  (`logs_get`, `network_get`, `network_copy`, `ui_show`) store theirs,
  and the panel links a row without stored links to its `session_id`
  (`AgentActivity.shownLinks`; toasts follow stored links only). Every
  way in — a journal row's link, a toast's **Show**, a notification
  click — runs `UITools.open`, the `ui_show` path, via
  `AppEnvironment.open(_:reveal:)`: in context (a hiding filter is
  cleared, like Show in Context), not journaled. A row's link opens with
  `reveal: false` (the person is already in Beaver); Show and a
  notification with `reveal: true`. PR 2's interim navigation
  (`MainWindow.showAgentLink`'s own session/tab/bookmark jump) is gone.

---

## D60. `CLAUDE.md` rule + drift test keep the MCP in step with the app

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M20).

- **Why:** agreed with the user. A rule alone decays; the drift test
  catches the most common miss mechanically. The text is in §9.
- **To change:** edit `CLAUDE.md` and the test together.
- **Implemented:** the rule lives in the repo's `CLAUDE.md` verbatim;
  this spec's §9 keeps the original draft as a historical record.

---

## D61. Protocol versions: `2025-06-18`, `2025-03-26`, `2024-11-05`

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M21).

- **Why:** echo the client's requested version if supported, else
  answer the newest. The subset used here (tools, text + structured
  content, annotations) exists in all three. `structuredContent` is
  omitted for clients older than `2025-06-18`.
- **To change:** a list constant in `MCPServer`.
- **Implemented:** `structuredContent` is included only when the
  request's `MCP-Protocol-Version` header is exactly `2025-06-18`.
  The first pass computed this with a ternary
  (`structured ? result.structured : nil`) whose `nil` branch was
  inferred as `JSON` through `ExpressibleByNilLiteral`, so it became
  `.null` instead of "omit the key" — older clients briefly received
  `structuredContent: null`. Fixed with an explicit `JSON?`.

---

## D62. Settings live in the app menu, not a Settings window

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M22).

- **Why:** Beaver has no Settings scene. Two items cover it: "Agent
  Access (MCP)" (toggle, with the port and state in the title) and
  "Copy MCP Setup Command" (copies the `claude mcp add --scope user …` line).
- **To change:** move to a `Settings` scene if more settings appear.
- **Superseded by D92:** they did; Beaver has a Settings window now.

---

## D63. This spec lives in `plans/`; decisions migrate to `DECISIONS.md`

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M23).

- **Why:** `docs/` is the GitHub Pages site (appcast), so anything
  there is published. `plans/` already holds specs and plans. `M`
  numbers avoid colliding with D-numbers other branches may take.
- **To change:** renumber on migration.
- **Implemented:** this migration — M1–M17 → D43–D59, M20–M31 →
  D60–D71; M18 and M19 stay in the spec, deferred to phase 2.

---

## D64. Access control is open in phase 1 — to decide before phase 2

**Status:** Open — to decide before phase 2 (2026-09-23).

- **Decided now:** no build flag, no policy key, no token. The
  feature is isolated behind `AgentAccess` (§3.2), so any of those is
  one check in one place later.
- **Must be decided before phase 2**, when an agent can also restart
  the app and change its storage: how to keep Agent Access, or some
  of its data, from customers. Options are listed in §3.2: build flag
  + customer build, `defaults` key (also usable by a configuration
  profile), off by default with the team turning it on, client token.
  An environment variable is not an option: apps started from Finder
  don't see it.

---

## D65. The API is ready for several connected apps

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M25).

- **Why:** the user expects to connect several apps at once later
  (today D2 allows one). Tool shapes are hard to change once agents
  rely on them, so phase 1 already uses the multi-device shape:
  `beaver_status.devices` is an array, live-device tools take an
  optional `deviceId`, and with more than one live device a call
  that doesn't say which one fails with the list.
- **Alternatives:** a single `device` object now, reshaped later (a
  breaking change for agents).
- **To change:** lifting D2 changes `WSServer` and session creation;
  the tool API stays as is.
- **Done:** D73 lifted D2; the tool API stayed as is.

---

## D66. Omitted `sessionId` follows the device across reconnects

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M26).

- **Why:** agreed with the user. A command can restart the app, and
  Beaver starts a new session on reconnect (D2). Beaver can't know
  which commands do that, so it doesn't refuse any. Instead, waits
  carry on in the new session and say so (`sessionChanged`), and a
  pinned `sessionId` reports `sessionEnded`. `restart` →
  `logs_wait(search: "App started")` just works. The journal records
  the disconnect as a system entry.
- **Alternatives:** refuse such commands without
  `expectDisconnect: true` (needs a list of disconnecting commands
  nobody has); leave it to the agent.
- **To change:** the follow logic lives in
  `ToolContext.waitForEvents` (`DeviceWait.swift`), the wait shared by
  `logs_wait` and `commands_send`.
- **Implemented:** PR 2. `ToolContext.waitForEvents` (in
  `DeviceWait.swift`) is the wait shared by `logs_wait` and
  `commands_send(collectLogsMs:)`: it polls the store and the app's live
  session every 250 ms and returns `sessionChanged`, `sessionEnded`,
  `deviceDisconnected`. After every `commands_send`,
  `watchForDisconnect` watches 30 s for a drop and writes one system entry
  once the device is back ("→ session #14") or 30 s later without it.

---

## D67. Testers use signed PR bundles, no Xcode

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M27).

- **Why:** a few testers will check each step with a built app only,
  and testing happens in PRs (agreed 2026-09-23). Today the PR
  workflow only builds and tests; a signed app exists only after
  merge, which is also a release to customers. So:
  - the `on-pull-request` workflow gets a **manual approval job**,
    "Tester bundle", that builds, signs and notarizes `Beaver.zip`
    with the release job's steps, stores it as a CircleCI artifact
    and does **not** publish or touch the appcast. It costs nothing
    unless someone clicks it;
  - everything a tester needs works from the app menu: the toggle,
    "Copy MCP Setup Command", the Agent panel, and *Copy* in the
    panel for reports;
  - `MCP.md` has a "Testing without Xcode" section: install the
    bundle, connect Claude Code (and Cursor), a `curl` smoke test
    (`tools/list` against `http://127.0.0.1:9081/mcp`), a checklist
    per delivery step, and how to report (journal *Copy* + Beaver
    version).
- **Alternatives:** test only released builds (customers get
  untested changes); run the job on every PR (a notarization per
  push).
- **To change:** the job's trigger in `.circleci/config.yml`.

---

## D68. macOS notifications for `attention` notes, with a way back from "off"

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M28).

- **Why:** agreed with the user (2026-09-23). A toast is only seen if
  the window is in view; the agent needs a way to say "look" while
  Beaver is in the background, and a click should bring Beaver
  forward on what it found. A notification does that without taking
  focus until clicked. macOS asks for permission only once, so the
  design must lead back from a refusal: a strip in the Agent panel
  and a menu item whose button is the system prompt
  (`notDetermined`) or System Settings (`denied`), a mark on
  undelivered notes, and the state reported to the agent.
- **Details:** asked in context on the first `attention` note, not at
  launch; re-checked on `didBecomeActive`; coalesced to one per 30 s;
  mutable within Beaver.
- **Alternatives:** ask at launch (people refuse prompts without
  context); provisional authorization (quiet delivery to
  Notification Center only, no banner, so nobody notices); no
  notifications (agent can't reach a person whose window is hidden).
- **To change:** `AgentNotifier` (app target) owns permission,
  delivery and coalescing; the coalescing window is a constant.
- **Implemented:** PR 2. Rules and texts in `AgentNotifications`
  (BeaverCore, tested): states, strip, menu title, what `journal_note`
  returns, the 30 s `NotificationThrottle`. `AgentNotifier` (app) asks on
  the first attention note, re-reads on `didBecomeActive`, posts, and
  handles the click. Mute: `agentNotificationsMuted`. When Beaver is in
  front a note is a toast and `notified: true`. Show and clicks use the
  navigation Beaver already has (viewing session, tab, bookmark jump);
  PR 3 routes them through `ui_show`.

---

## D69. Watches: named, cheap, notify the person

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M29).

- **Why:** agreed with the user (2026-09-23). "Watch player errors
  while the tester plays for 20 minutes" can't be done with
  `logs_wait` (≤ 60 s) without the agent looping and burning tokens,
  and an agent's turn may end before the tester does. Since every
  event is already stored, a watch is a start id plus a filter, and
  counts are one query at `watch_status` time.
- **Limit:** Beaver can't wake the agent (M2). A notification reaches
  the person, who can tell the agent. Server-to-agent push would need
  M2's SSE extension and client support for acting on it.
- **Alternatives:** the agent loops `logs_wait` (costly, dies with
  the turn); persisted watches (no need: the start id is what
  matters, and it survives).
- **To change:** watches are a dictionary in one actor; persisting
  them is a table.
- **Implemented:** PR 2. `Watches` is an actor in `ToolContext`; a watch
  is `{ name, filter, follows, sessionId, startId, startedAt, notifyAt,
  firedAt }`. A following watch counts its start session after
  `startId` plus every later live session (session ids grow), computed
  when asked. `notify` checks every 500 ms and fires once; each check
  counts only the matches after a per-segment cursor (the newest match
  it has counted) and adds them to a running total, and a following
  watch adds the device's new live session when the UI reports one — so
  a watch left running for hours costs the ingest queue next to
  nothing. Turning Agent Access off stops every watch.

---

## D70. Designed for the weakest agent

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M30).

- **Why:** agreed with the user (2026-09-23): "a dumb agent should
  still work at the maximum." Forgiving inputs, time-or-id, `Next:`
  hints, errors with example calls, summary-first results and
  `beaver_guide` (§8.1) cost little code and remove the common ways a
  weak model gets stuck.
- **Guardrail:** globs and times are resolved and echoed, never
  applied silently, so a strong agent and the person can see exactly
  what ran.
- **To change:** each is local to the tool layer; `Next:` hints are
  one function per tool.

---

## D71. `MCP.md` is also the agents' guide, served by `beaver_guide`

**Status:** Accepted (2026-09-23). Spec: plans/2026-09-23-mcp-design.md (M31).

- **Why:** the `instructions` string must stay short, but full flows
  help weak agents most. Serving the same `MCP.md` that humans read
  keeps one copy. It is copied into the app bundle at build time;
  `beaver_guide` returns one section by its heading.
- **Guardrails:** a test checks the bundled copy is the repo file,
  every topic listed in `beaver_guide` has a section, and every tool
  appears in at least one recipe.
- **To change:** topics are the `##` headings of `MCP.md`'s recipes
  part.
- **Implemented:** the bundled file is `Beaver/Resources/MCP.md`
  (SPM `resources: [.copy("Resources/MCP.md")]`), not a repo-root
  `MCP.md`.

---

## D72. Agents read and write files only at absolute paths, and never overwrite silently

**Status:** Accepted (2026-09-24). PR 2 of Agent Access (MCP).

- **What:** `sessions_import` / `sessions_export` take a path that is
  absolute or starts with `~`; relative paths are refused with an
  example. `sessions_export` refuses an existing file unless
  `overwrite: true`, and a missing folder. `logs_clear` acts on the
  session the user is viewing only.
- **Why:** Beaver runs as its own process and doesn't know the agent's
  working directory, so a relative path would land somewhere surprising.
  An agent replacing a person's file without being told to is data loss.
  Clear is the Log feed's view state (`hiddenThroughEventId`), which only
  the viewed session has.
- **To change:** `ToolInput.fileURL` and the checks at the top of
  `SessionTools.exportFile`.

---

## D73. Several devices at once

**Status:** Accepted (2026-09-28). Spec: plans/2026-09-28-multi-device-design.md.

- **Decision:** the WebSocket listener keeps every connection; each gets its
  own live session. The live session id is the device's identity: the
  Connected pill in the middle of the toolbar is a menu of devices that
  sets `viewingSessionId` (the leading badge names the viewed one);
  commands go to the viewed session's connection, and MCP's `deviceId`
  is that id as a string.
- **Why:** the user debugs several apps side by side, like zapp-support's
  emitter switcher. The session was already the unit of viewing, so no second
  "selected device" state.
- **A new device** takes the window only when the viewed session isn't live,
  and only on its first frame: a connection that never sends one (an app in
  the background retrying its socket) never pulls the view away.
- **Disconnect** (the red button on a live row in Sessions, the pill's
  menu, `devices_disconnect`)
  closes that one connection; the session ends as on any drop. *Amended by
  D98:* the close carries code 4000, and an SDK that knows it stays away
  until the app returns to the foreground or relaunches; an older SDK
  reconnects as before (PROTOCOL.md §6.6).
- **Following a restart (D66)** with several devices: same fingerprint (app,
  model, platform), else the one session that just came up. Two identical
  builds look alike until the SDK sends a device id — it does; see D77.
- **Alternatives:** a separate selected-device state (two states to sync); a
  merged feed (rejected in D2).

## D74. Scheme Generator: zapp-support's links, one form in the window state

**Status:** Accepted (2026-09-28).

- **What:** A "Tools" section in the sidebar holds the Scheme Generator
  tab (`UITab.schemes`): it builds deep links into a Zapp app, with a QR
  code. It covers every host the apps handle, read from their code
  (2026-09-28): QuickBrick's `open` (type / screen_id / feed_locator + id
  or 1-based position, state, any other param passed to the screen) and
  `present` (base64 `data_source`, `screen_id`, `entry_id`, `resumeTime`,
  `isInternalLink`; `link_url` + `content_type` + `show_nav_bar`;
  `rivers_configuration_id`); Zapp-Frameworks' native `xray` (logger,
  `remoteAssistance`, `pin_code`, `shareLog`, `/exportLogs`,
  `/exportStorages`, `/enableWebSocket`, logger settings),
  `generateNewUUID` and `externalLinkAccount`; any other host (plugins,
  native `plugin?pluginIdentifier=…`) as Custom. Web `index.html?…` links
  take `open`'s params (Vizio only) and `rivers_configuration_id` (every
  web platform). `open` links are built exactly as zapp-support's
  `xraySchemeGenerator.ts` does (URLSearchParams encoding); tests pin its
  output to URLs that code produced. One exception: `entry_id` is sent as
  is, not base64 — QuickBrick decodes only `data_source`, so zapp-support's
  base64 of an unsafe id never matches. The form is one `SchemeLink` in
  `AppEnvironment.schemeLink`, part of `UIState` (D54), kept across
  session switches. One set of fields serves every template, so switching
  template keeps what was typed. Agents use `scheme_build`: without
  `show` it builds a fresh link and the window stays put; `show: true`
  edits the form on screen. Without `scheme` (mobile) the tool reads the
  app's own from the session's latest storage, `applicaster.v2.urlScheme`
  (iOS sends a string holding a JSON array; an array or a plain string
  work too) — the session resolved as everywhere else, so with several
  devices it is the viewed live one; the Scheme Generator's **From
  session** button does the same for the viewed session. `copy: true` puts the URL on the clipboard
  through `AgentUI.copyToClipboard` (tests use a fake, never the real
  clipboard); `qrFile` saves the QR code (D72 rules).
- **Why:** Support builds these links while looking at a device's logs;
  both tools must give the same URL for the same fields. The form is not
  tied to a session, so no view model: the view binds `env` directly.
- **To change:** `SchemeLink.url` together with zapp-support's generator,
  and the expected URLs in `SchemeToolsTests.urls`.

## D75. Apps' toolboxes through a gateway; Beaver is device "beaver"

**Status:** Accepted (2026-09-28). Spec: plans/2026-09-28-device-toolboxes-design.md.

- **Decision:** `toolboxes_list` / `tools_call` reach any app's MCP tools
  over its WebSocket; Beaver's `tools/list` stays stable; Beaver's own tools
  are device `"beaver"` (`logs_query` ↔ `logs.query`). `"beaver"` leaves out
  Beaver's destructive tools (`sessions_delete`, `storage_delete`,
  `filters_delete`, …): `toolboxes_list(deviceId: "beaver")` doesn't list
  them, and `tools_call(deviceId: "beaver", …)` refuses one with the direct
  call to make instead — Beaver's own destructive tools stay reachable only
  by calling the tool itself, never through the gateway. An app tool whose
  name after the toolbox starts with delete, remove, clear, kill, reset,
  restart, execute or launch is journaled as destructive (the toast); other
  app tools as a change.
- **Why:** the user wants one set of commands for Beaver and apps; MCP
  clients cache `tools/list` and ignore `list_changed`; device tools differ
  per app.
- `tools_call` carries `destructiveHint: true` unconditionally, so clients
  that honor it ask the user to confirm every call (decided 2026-09-28 after
  the bug hunt). The name heuristic above only picks the journal kind and
  the toast.
- **Alternatives:** merge device tools into `tools/list` (dynamic list, name
  clashes, renaming Beaver's tools breaks agents); only the gateway, Beaver's
  tools behind it too (breaks agents, schemas unseen).

## D76. One default device for agents, kept by the SDK's device id

**Status:** Accepted (2026-09-28). Spec: plans/2026-09-28-device-toolboxes-design.md.

- **Decision:** `devices_set_default` or the popover toggle sets it; an
  omitted `deviceId` on a device tool then uses it. Explicit `deviceId` wins,
  then the default, then the only connected device, else an error. A default
  that isn't connected is an error, never a silent fallback. Kept in memory
  only.
- **Why:** agreed with the user; the id survives `app.restart` because it's
  kept by device uid, not session id.
- **Alternatives:** the viewed device (agent and user move each other); one
  default per MCP connection (needs session ids through `ToolContext`, can't
  be shown in the UI).
- `devices_disconnect` ignores the default: with several apps connected it
  needs `deviceId`; with one, `deviceId` may be omitted. Disconnecting the
  wrong app by leaving `deviceId` off is a mistake too easy to make silent.
- **Amended (2026-10-05, D97):** reads and waits without `sessionId` use the
  default device's live session too, before the viewed one: a `logs_wait`
  after `commands_send` must read the app the command went to. While a
  default by device id is between sessions (restarting) they use its latest
  session and follow the device into the new one. Where Beaver has to pick
  among live sessions (the default's, the fallback for reads, the session a
  wait follows) it takes the most recently active, by latest event, not the
  highest id: D97 continues an older session on reconnect. A default by
  session (an app without a device id) ends when that session disconnects.

## D77. Beaver reads the client handshake

**Status:** Accepted (2026-09-28). Spec: plans/2026-09-28-device-toolboxes-design.md.

- **Decision:** `device_uid` and `app_package` are stored on the session
  from the SDK's `handshake` frame (PROTOCOL.md §4.4). Following a restart
  matches on `device_uid` first; D73's fingerprint heuristic is the fallback
  for a connection without one.
- **Why:** the SDK already sent a stable id that Beaver ignored.
- **Alternatives:** keep the heuristic (two identical builds look alike).
- The handshake fills the session's display columns (`device_model`,
  `platform`, `os_version`, `app_version`) only while they're still empty
  (`COALESCE`); the `applicaster.v2` storage harvest always wins them,
  whichever lands first. `device_uid` / `app_package` go the other way — the
  handshake is their source, so it overwrites. Beaver also handles Android's
  `event`-before-`handshake` ordering (PROTOCOL.md §4.4).

## D78. Beaver's own `cmdlist` stays out of the Log feed

**Status:** Accepted (2026-09-28). Supersedes D17's "we don't suppress it".

- **Decision:** the reply to a `cmdlist` Beaver sends itself (500 ms after
  connect, the command-help popover's refresh) fills the popover and
  `commands_list` but isn't stored as an event. A `cmdlist` the person or
  an agent sends is logged as before, so "send cmdlist and show me what it
  logged" still works.
- **Why:** every connect put the same long "Registered commands:" line at
  the top of every session.
- **Alternatives:** drop every reply (a person's own `cmdlist` would seem
  to do nothing); wait for a typed reply frame from the SDK (PROTOCOL.md
  §3.2.1 — not scheduled).
- `LiveDevices` remembers which sessions await a quiet reply; the first
  reply after the request clears it. An SDK that never answers leaves the
  mark until the device disconnects, so its next `cmdlist` reply is quiet too.

## D82. Saved filters: ⌘1…⌘9 and a default

**Status:** Accepted (2026-09-28). Picks up D24's and D42's deferred items.

- **Decision:** ⌘1…⌘9 apply the 1st…9th saved filter in the ★ popover's
  order, which stays alphabetical (`LogStore.savedFilters()`); the popover
  shows each row's key. They work from any tab: another tab switches to the
  Log feed first. One saved filter can be marked Default (the pin in the
  popover, or `filters_save(name:, default: true)`).
- **Precedence:** with a default set, a launch and a newly connected
  device's session start from it; without one, D42 applies (last filter,
  carried over). Picking a session in the sidebar or device menu, an import,
  and an agent's `ui_show` keep the current filter, as in D42 and D54.
- **Persistence:** a v11 migration adds `saved_filter.is_default`, with a
  partial unique index so at most one row is the default. It lives and dies
  with its row: deleting the filter clears the default, and re-saving it
  under the same name keeps it. `UserDefaults` would hold a name that goes
  stale when the filter is deleted, and the MCP tools already read the store.
- **Why alphabetical, no position column:** a position needs a reorder UI
  and a migration of its own. A new filter can shift the keys, but the
  popover shows them, and a name prefix ("1 Errors") pins one in place.
- **Alternatives:** the default wins on every session switch (would override
  an agent's `ui_show` filter and the one you're comparing sessions with);
  only at launch (a device's new session would keep the last filter, not the
  default the user asked for).
- **Trade-off:** while a default is set, an ad-hoc filter doesn't survive a
  device reconnecting (app restart); D42's carry-over does that only without
  a default. ⌘-digits get any saved filter back in one key.
## D83. Old sessions are deleted after 30 days, from the app menu

**Status:** Accepted (2026-09-28). Closes "the store grows forever"
(ARCHITECTURE.md §12); real stores reached several GB.

- **Decision:** app menu → **Delete Sessions Older Than** 7 / 30 / 90 Days
  / Never, default 30 (`UserDefaults` `sessionRetentionDays`, 0 = Never;
  menu per D62). A pass runs 5 s after launch (after the window's first
  reads), daily while Beaver runs, and when the setting changes. It
  deletes sessions whose **last activity** is older than the setting:
  `ended_at`, or for an unended session (a crash leaves one) the later of
  its start and its last event. Never deleted: sessions of connected
  devices (`LiveDevices`, not `ended_at IS NULL` — see `sessions_list`),
  imported sessions, sessions with any event or network bookmark.
- **Same path as a manual delete:** `LogStore.deleteSessions(ids:)`, which
  `deleteSession(id:)` now calls — the FK cascades, the journal's
  `ON DELETE SET NULL`, and one `.sessionsDeleted(ids:)` broadcast
  (renamed from `.sessionDeleted(id:)`) so the Sessions list reloads once,
  not once per session. One transaction per session keeps live appends
  and reads flowing during a long purge.
- **Space:** deleted pages only go back to the disk with a vacuum. On the
  2.8 GB reference store (325 live sessions): selecting 143 expired ones
  6 ms, deleting them 4.6 s (1.5 GB freed pages), then
  `auto_vacuum = INCREMENTAL` + `VACUUM` 11.6 s; later, deleting 20 more
  (106 MB) and `incremental_vacuum` 0.6 s. So the first purge converts
  the store once (full `VACUUM`, skipped while free disk is below the
  store's size), and every later one runs `incremental_vacuum`. Not a
  migration: a VACUUM in `LogStore.init` would block launch for seconds.
- **First run after upgrade doesn't surprise:** the first pass deletes
  nothing. It stores `sessionRetentionStartsAt` = now + 1 day and, if
  sessions would go, shows a toast ("From tomorrow Beaver deletes sessions
  older than 30 days (N now)") with **Keep All**, which sets Never.
  Passes before that date do nothing. Picking a period in the menu ends
  the wait at once: the choice is informed (and testers can check the
  purge without waiting a day, CLAUDE.md MCP rule 7).
- **Told unobtrusively:** a toast "Deleted N old sessions, freed X MB";
  nothing when nothing went. The menu shows "Sessions on disk: X" as of
  the last pass.
- **MCP:** `beaver_status` reports `retentionDays` (null = Never) and
  `storeBytes`. No tool changes the setting: it's the person's standing
  choice about deleting their data, and an agent that needs a session
  gone already has `sessions_delete`.
- **Alternatives:** delete in SQL in one statement (one 4.6 s write lock,
  and bookmarks/live checks duplicated in SQL); size-based cap (harder to
  explain than an age); purge on the very first launch (a 3-month store
  loses two months without warning); `VACUUM` after every purge (seconds
  each time and needs free disk the store's size).
## D84. Find inside the event detail pane: ⌥⌘F, stepped with Return

**Status:** Accepted (2026-09-28). Picks up D5's deferred detail search.

- **Decision:** ⌥⌘F (or the magnifier next to the level in the pane)
  opens a find bar over the selected event. It matches the message and
  every key and stored value of DATA and CONTEXT (`DetailFind`, the same
  matcher as Storages' Discover, `.*` for regex), highlights all hits,
  shows "n of N", and Return / ⇧Return (or ▲ ▼) step through them. The
  current match is outlined; the path to it opens — collapsed rows and
  "Show more" pages — and it scrolls into view. Esc closes. The term stays
  as the selection moves; matches are per event.
- **Why ⌥⌘F, not ⌘F:** ⌘F already means "filter the feed" wherever focus
  is (`LogFeedShortcuts`), and the pane — text and trees, no focusable
  control — has no focus state to switch on, so ⌘F would depend on where
  the last click landed. A second chord is predictable. ⌘G / ⇧⌘G stay
  the feed's match steps for the same reason; the find field steps with
  Return like Storages' Discover field.
- **Why a row, not an occurrence:** a match is a tree row (key or value),
  as in Discover. The message counts as one match: SwiftUI `Text` can't
  scroll to a range inside it, so every occurrence is highlighted instead.
- **Performance:** the search walks the trees the pane already parsed —
  nothing is decoded again — off the main thread, 150 ms after typing
  stops. Opening the path is computed from the current match rather than
  stored in each row, so it opens in one update and doesn't stay open
  after moving on.
- **Not searched:** views decoded out of a string leaf (Base64 / JWT /
  JSON text, `LeafDecoder`) — the raw string is searched instead. Network
  detail has no find yet: its headers are a grid, bodies switch to raw
  text and sections collapse, so the same component doesn't fit
  without more work.
- **Alternatives:** ⌘F when the pane has focus (see above); per-occurrence
  stepping inside the message (needs an `NSTextView`).
- **MCP:** no tool. Find is a way to look at a payload agents already read
  whole through `logs_get` (and filter events by text with `logs_query`);
  the CLAUDE.md MCP rule covers capabilities, not ways of viewing.
## D80. Storage diff: compare two snapshots of a layer

**Status:** Accepted (2026-09-28). Picks up D6's deferred "diff between snapshots".

- **Decision:** `storage_snapshot` rows already are each layer's history —
  a new row only when the content changes (an unchanged report moves the
  latest row's `taken_at`). Storages → **Changes** compares the layer on
  screen with an earlier row picked by time; `storage_diff` compares two
  rows per layer, earliest → latest by default, or from `since` /
  `beforeEventId` / `fromId` to the latest / `toId`. No schema change.
- The diff (`StorageDiff`) is per SDK namespace, key by key: added,
  removed, changed with old and new value as stored. When both sides of a
  change are JSON — an object or array, or JSON text in a string, as the
  SDK stores most things — it also lists the fields inside that differ
  (`user.roles[1]`), unwrapping JSON text nested in JSON text. Arrays are
  compared index by index. The SDK's `{"ns": {"undefined": v}}` is one
  plain key, as in the Storages list.
- "Before time T" is the last row whose `taken_at` is at or before T: the
  last content the device reported before T. A row's time is when it was
  last reported, not first, so a content that appeared shortly before T
  and was re-reported after it counts as after T. `beforeEventId` uses
  the event's timestamp, which is the device's clock; `taken_at` is
  Beaver's. No row before T → from the earliest, and the result says so.
- **Why:** "what changed after login" was a manual side-by-side of two
  exports. The history was already stored; only the read side was missing.
- **Alternatives:** store a first-seen time per row (a migration, for a
  better "before T" at the edges — add it if that edge bites); diff
  only the last two reports in memory, like the change flash (no past or
  imported sessions, nothing for agents); leave JSON text as one opaque
  value (the changed field is what a person looks for in a user object).
## D81. Compare two sessions by pattern, in SQL

**Status:** Accepted (2026-09-28). *Amended 2026-09-28:* only sessions of the
same app compare — the same bundle id when both sessions know it, else the
same app name; an app Beaver can't name matches nothing. Versions and
devices may differ (that's the point); two different apps have nothing to
learn from each other. `SessionCompare.run` refuses the rest, so the sheet
and `sessions_compare` both do; the menus and pickers only offer them.

- **Decision:** Sessions → **Compare with** and `sessions_compare(a, b)`
  share `SessionCompare` (BeaverCore). A is the session that works, B the
  one that fails. Sections:
  - **Logs.** Lines are grouped by subsystem and pattern: the first 300
    characters with URL query values → `<*>`, UUIDs → `<uuid>`, dates and
    clock times → `<time>`, `0x…` and hex words of 8+ with a digit and a
    letter → `<hex>`, any other number (`118`, `1.5`, `4.6.0`, `1,000`) →
    `<n>`. Patterns only in one side, with their count, worst level and
    first event. Warnings and errors per subsystem A vs B, the subsystems
    that differ, increases first.
  - **Network.** Requests are keyed by method + host + path; the query is
    dropped and path segments that are ids (all digits, UUID or hex of 8+,
    or an opaque token of 16+ with a digit) become `:id`; `v2` stays.
    Keys only in one side; keys whose set of status classes differs (2xx →
    4xx/5xx/failed, or back); keys whose median duration is ×2 apart and
    at least 100 ms apart (both ends: 80 → 170 ms isn't news, 120 → 900 ms
    is; a request that got much faster is reported too, since it may have
    stopped doing its work).
  - **Storage** (D80's diff): each layer's latest snapshot, A → B, key by
    key with the fields inside JSON values; a layer only one side has is
    named, not diffed. Values that always differ (tokens, session ids) do
    show — it's the same diff as `storage_diff`, and a person skims past them.
  - **App Info** (D79's report, both sides): identity, device and
    advertising rows whose values differ — except session id and session
    start, which always do — and plugins added, removed or at another
    version. Plugin versions are Zapp's current lists for each app version,
    not necessarily what was built (see D85).
- **Why:** "works on 4.5, not on 4.6" is the most common support question,
  and eyeballing two 100k-line sessions finds nothing: every line differs
  in its numbers.
- **Speed:** grouping runs in SQLite. Identical lines are grouped first,
  then `BEAVER_PATTERN()` (a Swift SQL function, a byte scanner) runs once
  per distinct line: 2 × 100k all-distinct events in ~1.6 s in a debug
  build, far less when lines repeat. At most 20 000 patterns per session
  are read, worst level and most frequent first; past that the result says
  it's capped. Network compares the parsed entries in memory, as
  `network_query` does. The tool prints 20 rows per list by default
  (`limit`, max 200) and gives the full counts.
- **Alternatives:** a regex normaliser (15 µs a line, 3 s for 200k);
  normalising in Swift over every event (no SQL grouping of duplicates);
  a timeline diff aligning the two sessions (order differs run to run, so
  it drowns in noise); diffing message text exactly (every number differs).
- Links: each line opens its first event or request through `ui_show`'s
  path (`env.open`), like a journal link. The Sessions list no longer
  jumps to the Log feed when the viewed session changes while another tab
  is already showing (a Compare link to a request opens the Network tab).
## D79. App & Device Info, from storage, config files and the person's Zapp token

**Status:** Accepted (2026-09-28).

- **Decision:** an Info tab and `app_info` read one report (`AppInfoReport`): storage selectors ported from zapp-support's `deviceAppInfo.ts` (same alias lists, a source on every value), launch-time JSON (rivers, layout, plugin configurations) from `assets-secure.applicaster.com` only, and screens visited from GA/Navigator logs when no config lists them. Config URLs come from the CMS, then captured requests, then storage values, then Zapp's path `accounts/<account>/apps/<bundle>/<store>/<version>/rivers/rivers.json` (seen in zapptool's build_params).
- **CMS:** `build_params` with the person's own Zapp token (as `zapptool --set-zapp-token`), set from the app menu and kept in the login keychain. Never a shared token in the app.
- **Why:** zapp-support has these tabs; Beaver had the data but no view. zapp-support keeps its token on its server, which a desktop app can't.
- **Alternatives:** no token (no CMS fields, fewer exact URLs); reading zapptool's saved token (a credential Beaver wasn't given).
- Config downloads are cached for the run; Reload empties the cache. The tab rebuilds itself only until the first storage arrives.
- **Every launch-time file** (2026-09-29): the kinds are the keys zapplicaster-cli writes into the app's `runtime_configuration_urls.json` from build_params — layout, plugin and remote configurations, cell styles, presets mapping, pipes endpoints, tablet variants — plus rivers. Without a token, `remote_configurations/` and `plugin_configurations/` are derived beside `layouts/`, pipes endpoints from `accounts/<account>/app_families/<family>/data_source_providers/endpoints.json`, and cell styles and presets from `remote_configurations.json`'s `general_settings`; the allow-list takes `app_families/…` paths. Every URL shows what's in Zapp at the time it is read: Zapp overwrites the files on publish, and a debug build runs on the files bundled at build time.
- **The app's own URLs first** (2026-09-29): QuickBrick keeps the URLs it loaded in `applicaster.v2` (`layout_url`, `cell_styles_url` — often only in the local layer —, `presets_mapping_url`, `endpoints_url`, `remote_configuration_url`, `plugin_configuration_url`, `styles_url`, tablet ones). The key names the kind. Order: captured request, these storage URLs, CMS, `remote_configurations.json`, derived path. That made the CMS unnecessary, and it was wrong for identity: build_params are the Zapp version's latest build (70) while the device runs another (66). D96 removed it. The account id comes from a config URL when storage lacks it.
- **More of the app** (2026-09-29): Navigation, from layout.json's `navigations`. Data sources, from the pipes endpoints file, which is now downloaded; it is 10 KB. Sign-in: every `namespace.key` a data source sends (`quick-brick-login-flow.access_token` as bearerHeader), and whether it is stored in the session, local or keychain layer. This is the login state as the app's own requests see it, with no per-plugin guessing, and values are never shown. Other context keys (`timeZoneOffset`) are filled at request time and left out. Languages, and a `localization` config kind: the strings file of the device's language, else the first one, from remote_configurations' `localizations`. The icon comes from its `assets`. Storage aliases: `urlScheme` (a JSON array), `zapp_account_id`, the locale keys, and the session counters.
- **Saved with the session** (2026-09-29): the first storage of a live session that names the app downloads every file (uncached) and saves it (`session_config` per session and kind, bodies once by SHA-256 in `config_blob`, migration `v13_session_config`; a trigger drops a body with the last session that has it). App Info and `app_config` then read the saved copy, so a session keeps Zapp as of its connect — minutes after the app loaded them, not days. A session without one (older, imported) lists Zapp's current URLs, downloading only what the report parses, and can save them on request (Save with Session, `app_config(download: true)`). The exact copy the app loaded would need the app to report it (bucket versioning exists, but CloudFront ignores `?versionId=`). ~2.5 MB per distinct publish, uncompressed.

## D85. What the app was built with: `app.info` and `build.plugins`

**Status:** Accepted (2026-09-30). The first version (2026-09-28, #49) read plugins from `app.info`; X-Ray moved them to their own tool.

- **Decision:** when a live app sends a native `handshake`, Beaver asks it once, in the background, through its MCP client (D75), for two X-Ray tools:
  - `app.info`: the build's identity.
  - `build.plugins`: the plugins bundled at build time, `[{id, name, version}]`, which zapplicaster-cli writes to `build_plugins.json` (QuickBrick #8859, Zapp-Frameworks #2887).

  Each call has a 5 s timeout, with up to three tries while the line is busy or the app is slow. The answers, or why there is no list, are stored in `session_app_build` (v14, one row per session, cascade on delete). An app without MCP stores nothing. Nothing takes focus.
- **Why versions, not configuration:** plugin versions change only with a rebuild. Plugin configuration comes from Zapp's `plugin_configurations.json` at every launch (`remoteContextReloader`), and D79 already saves it when the device connects. A build-time copy of the configuration was dropped in review ("otherwise this will be injected into all native builds").
- **Display:** Info and `app_info` show:
  - **Built into the app**, with every `app.info` field. For bundle id, version, build, SDK, QuickBrick and layout id the app's value wins in Identity; a storage value that differs stays under it, labelled "(storage)".
  - **Plugins**: the build's version beside Zapp's now (from the saved plugin_configurations), by id. A different version means "rebuild to pick it up". "Only in Zapp" means rebuild to add it; "only in the build" means not in Zapp now. An unknown version isn't a difference.
- **Build not confirmed:** in any of these cases Plugins shows Zapp's list marked "build not confirmed", with the reason:
  - `build.plugins` returns `null` (a QuickBrick CLI before #8859);
  - "Unknown tool" (an older X-Ray);
  - the app wasn't asked (a JS-only sink, a logs-only TV, an imported session, or a session from before 4.20).
- **Not exported:** session files (SESSION_FILE_FORMAT.md) don't carry it.
- **Alternatives:** asking whenever Info opens (lost for past sessions, and it would queue behind an agent's calls); fetching an S3 version of plugin_configurations by `versionId` (CloudFront drops the parameter, and the build-time id isn't recorded anywhere).

## D86. Sessions: a click selects, Open opens

**Status:** Accepted (2026-09-28).

- **Decision:** clicking a row in Sessions selects it and shows its details
  on the right — the session's times and status, then the device popover's
  content (device, device id, Disconnect, Default for agents, the app's
  toolboxes). Open, a double-click or Return (`contextMenu(forSelectionType:
  primaryAction:)`) opens it in the Log feed. The list no longer drives
  `viewingSessionId`.
- **Why:** a click that jumped to the Log feed made it impossible to look at
  a session — or disconnect a device, or read its toolboxes — without
  leaving the tab.
- **Alternatives:** keep the jump and add an info button per row (two ways
  to do one thing); an inspector sheet (hides the list).
- Disconnect is in the details and the right-click menu only; one in the
  row as well was one too many.

## D87. Sessions left open by an earlier run end when Beaver starts

**Status:** Accepted (2026-09-28).

- **Decision:** opening the store ends every live session with no end
  time — a quit or a crash while a device was connected — at its last
  event, else at its start. It runs before any device can connect.
- **Why:** such sessions stayed "Live" in Sessions for ever; nothing writes
  to them once their connection is gone.
- D83's retention already treats a missing end time the same way; this
  makes the list agree.


## D88. The Filter field speaks the web logger's query syntax

**Status:** Accepted (2026-09-28). Amends D4.

- **Decision:** the Log feed's Filter text (`Filter.search`) is a query in
  zapp-support's syntax (`src/utils/logQuery.ts`, ported rule for rule to
  `LogQuery`): words are ANDed; `OR` joins its neighbours into one group
  and binds tighter than AND; `-x` excludes, `+x` is plain; `"a phrase"`;
  `/regex/` (ending at a space, so `/var/log` is a path); `level:` is
  exactly that level (`warn` = `warning`); `sub:` `cat:` `msg:` search one
  column; unknown `word:` prefixes are text. `LogStore` compiles the query
  to one parameterised `WHERE` fragment (`LIKE … ESCAPE`, `REGEXP`,
  `level = ?`) — no user text in the SQL, nothing filtered in memory.
- **Why:** people and agents move between the web logger and Beaver with
  the same logs (SESSION_FILE_FORMAT); one query language means one
  thing to learn, and one line an agent can hand the user. D4 rejected a
  chip-based query *builder*; this is typing in the field that exists,
  and plain substring search still works as typed.
- **Regex toggle:** on, the whole text is one regular expression, exactly
  as before — no syntax. Off, `/…/` terms are regexes. A saved filter keeps
  its text and toggle, so saved regex filters behave as they did.
- **Kept:** the Exclude field, the level control, the chips and the `{}`
  payload toggle are unchanged and AND with the query.
- **Differences from zapp-support, on purpose:**
  - plain words search `data_json` only with `{}` on (D40): payloads are
    ~97 % of a session's bytes; the web logger always searches them;
  - `*` globs in `sub:` and `cat:` (`sub:*auth*`), as MCP's subsystem
    filters do, so agents' habit works; in zapp-support `*` is literal.
    Proposed there too;
  - matching is SQLite's `LIKE` (case folding for ASCII only) and ICU
    regexes, not JavaScript's.
- **Changes for users:** several plain words used to be one substring
  (`player ready` only side by side); now each word may be anywhere in the
  row — a superset, and `"player ready"` gives the old result. A leading
  `-`, quotes or `/…/` used to be literal text.
- **Invalid input:** an unclosed quote or a regex that doesn't compile
  outlines the field in red with the reason; the query still runs as
  zapp-support runs it (the quote is text, the regex term is dropped). MCP
  refuses such a `search` with an example instead.
- **Agents:** `filter.search` in every filter-taking tool (`logs_query`,
  `logs_facets`, `logs_wait`, `ui_show`, `filters_save`, `watch_start`, …)
  takes the same syntax — `search` rather than a new `query` field, so the
  UI, `ui_state` and saved filters show one text. Single-word calls behave
  as before.
- **Alternatives:** a separate `query` field beside `search` (two text
  semantics on one filter, a migration for saved filters); filtering the
  parsed query in Swift (feeds reach 1M rows); FTS5 (D40 removed it).
## D90. The release commit dates the changelog

**Status:** Accepted (2026-09-29).

- **Decision:** CI's release job runs `scripts/changelog-release.sh X.Y.Z`
  before the `version X.Y.Z [skip ci]` commit: everything under
  `[Unreleased]` moves into `## [X.Y.Z] - YYYY-MM-DD` (UTC), `[Unreleased]`
  stays as an empty heading, and the commit carries `CHANGELOG.md` with the
  pbxproj. The GitHub Release notes are that section. A release with
  nothing under `[Unreleased]` gets "No user-facing changes." `make bump`
  runs the same script; `make test` runs its `--check`.
- **Why:** since D23 nobody releases by hand, and the manual "move
  `[Unreleased]` into a dated section" step never ran — 4.1.0 to 4.13.0
  piled up under `[Unreleased]` and every GitHub Release got the whole
  pile as its notes. Those entries were placed under their versions once,
  from the commits that added them.
- **Alternatives:** a person moves the entries in each PR (merges pick the
  version, so the PR can't know it); notes from commit subjects (they're
  for developers, the changelog is for users).
- Idempotent: a file that already has `## [X.Y.Z]` is left alone, and a
  missing `[Unreleased]` only warns — a changelog problem never stops a
  release.
- **Amended by D92:** CI dates the changelog before `make release`, since
  the app bundles it for What's New.

## D89. zapp-support's TV bridge connects to Beaver as a logs-only device

**Status:** Accepted (2026-09-28).

- **Decision:** Beaver decodes zapp-support's `register` frame (PROTOCOL.md
  §4.6) into the D77 handshake, so a smart TV that `scripts/tv-bridge.mjs`
  reads over the Chrome DevTools Protocol (Vizio, Vidaa, …) is a device like
  a phone: its own live session, `deviceId` → `device_uid` (followed across
  reconnects), `appName` → the session's name, platform `tv-cdp` with model
  "TV (DevTools)". A repeated `register` overwrites those fields — it is
  their only source. The console's `warn` and `log` level names decode as
  `warning` and `info`.
- **Logs only:** a `register` client reads nothing Beaver sends. Beaver
  sends it no commands — `AppEnvironment.send` drops them, so the
  `cmdlist` / `storage.list` on connect, the Storages tab's auto-refresh and
  the command bar all stop there — fails its MCP at once
  (`DeviceMCPClient.markLogsOnly`, never `markNative`), hides its toolboxes
  in the device popover, and refuses agents' commands, storage changes and
  toolboxes for it (`requireDevice`, except Disconnect and the default).
- **Why:** TV apps' logs only reached zapp.support; the bridge takes
  `--server`, so pointing it at Beaver is all it needs — no Beaver-side
  CDP client.
- **Alternatives:** a CDP client inside Beaver (a second transport to keep;
  the bridge already exists and is shared with zapp.support); treating
  `register` as an unknown frame and the TV as an anonymous device (no name,
  no restart following, 5-second MCP timeouts, commands that silently go
  nowhere).
## D93. Only main's newest commit releases

**Status:** Accepted (2026-09-29).

- **Decision:** a release job whose commit main has moved past steps
  aside: it halts with exit 0 (the job is green) and builds, tags and
  publishes nothing. The job on the newest commit releases everything
  since the last tag (D23 computes the version from all of it, D90 moves
  all of `[Unreleased]`). `scripts/release-guard.sh` does both checks:
  `start`, right after checkout, and `push`, for the version commit. A
  rejected push counts as "main moved on" only when main has a commit the
  job lacks that runs its own pipeline (no `[skip ci]`); anything else —
  auth, network, branch protection — fails the job. The tag is created
  only after the push lands, so a halted job leaves no tag, GitHub
  Release, appcast or published zip. `make test` runs `--check`.
- **CI's own commits:** `version X.Y.Z [skip ci]` and `appcast: …
  [skip ci]` start no pipeline, so they never make a job step aside.
  When only they are ahead of the job's commit, `start` fast-forwards to
  main's tip and builds from there (the appcast then keeps the previous
  entry).
- **One job at a time:** the release job has `serial-group:
  <slug>/release`, so jobs run in merge order and the next starts after
  the previous pushed its appcast commit. A merge that lands after the
  release is out doesn't stop the appcast push: it rebases onto main
  (the commit only touches `docs/appcast.xml`) and pushes again.
- **Why:** each merge to main starts a release job; the version commit
  is pushed after the ~4 min build. When a second merge landed in that
  window, the first job's `git push HEAD:main` was rejected
  (non-fast-forward) and the job failed red — #37, #44, #46, #51 and #52
  all did, and the next merge's job shipped their changes. That
  combined release was already the right outcome; the red builds and the
  wasted notarizations were not.
- **Alternatives:** CircleCI's "Auto-cancel redundant workflows" never
  cancels pipelines on the default branch, so it can't help here;
  rebasing the version commit onto the newer main (its tag would point at
  code the built zip doesn't contain, and both jobs would release); a
  GitHub merge queue (more process for a one-person repo).

---

## D92. A Settings window, and What's New from the bundled changelog

**Status:** Accepted (2026-09-28). Amends D62 (settings in the app menu) and
the step order of D90.

- **Why now:** D62 said "move to a `Settings` scene if more settings
  appear". They did: session retention (D83), the Zapp token (D79), agent
  notifications (M28) joined Agent Access, and the MCP port was reachable
  only through `defaults write`. The app menu had become a settings panel
  of pickers, toggles and status lines that people outside the team don't
  look for, and a token prompt in an `NSAlert`.
- **Decision:** the standard `Settings { }` scene — Beaver → **Settings…**
  (⌘,) and a gear at the bottom of the sidebar (`SettingsLink`). Tabs:
  **General** (Delete sessions older than, sessions on disk), **Agents**
  (Agent Access toggle and status, **port** with validation — 1024–65535,
  not 9080 — applied by restarting the listener the way the toggle does,
  Copy MCP Setup Command, agent notifications with the Agent panel's
  mute toggle and permission button), **Zapp** (token set or not — never
  shown —, Save/Replace in a `SecureField`, Remove, **Test**), **About**
  (version and build, What's New…, Check for Updates, GitHub releases).
  The selected tab is `UserDefaults` `settingsTab`, so Info's **Set Zapp
  Token…** writes `zapp` and calls `openSettings()`.
- **The menu keeps actions, not settings:** Check for Updates, What's New…,
  Copy WebSocket Address, Copy MCP Setup Command. The retention picker,
  Agent Access toggle and status, Zapp Access Token… and Agent
  Notifications moved to Settings; testers reach them through Settings…,
  itself an app-menu item (CLAUDE.md MCP rule 7; MCP.md → "Testing without
  Xcode" says where each one is).
- **Toggle and retention apply at once**, through bindings in `BeaverApp`,
  instead of `.onChange` on the main window: Settings works with that
  window closed.
- **Zapp → Test:** one `build_params` call with the stored token, for the
  viewed session's version id when its storage has one, else an all-zero
  id. 200 or 404 means the token got past Zapp's check, 401/403 that it
  didn't (`ZappTokenCheck`); anything else says "couldn't tell". The Info
  tab reloads when the token changes (`ZappToken.didChange`).
- **What's New:** `CHANGELOG.md` is a resource of the app target (a file
  reference in the pbxproj; the `Beaver/` folder is synchronized, the
  changelog sits at the root). `Changelog` (BeaverCore) reads
  `## [X.Y.Z] - date`, `###` groups, bullets and paragraphs;
  `[Unreleased]` and non-version headings are skipped. At launch,
  `WhatsNew.atLaunch` compares `CFBundleShortVersionString` with
  `UserDefaults` `lastSeenVersion` and shows every release newer than it,
  up to the running one, in a sheet over the main window. No
  `lastSeenVersion`: a fresh install (no store file before this launch)
  shows nothing; an upgrade from a Beaver without What's New shows the
  running version's notes only. A downgrade keeps the newer version as
  seen. Beaver → What's New… and About show every release back to 1.0. Inline
  Markdown (bold, `code`, links) through `AttributedString`.
- **D90's order changes:** CI dates the changelog in its own step *before*
  `make release`, so the bundled file has `## [X.Y.Z]` rather than
  `[Unreleased]`; the release commit carries that same file.
- **MCP:** no new tool. `beaver_status` already reports Beaver's version
  and the retention; the settings stay the person's (as D83 decided for
  retention), and an agent that wants release notes has the GitHub
  releases. Tool texts that pointed at the app menu now point at Settings.
- **Alternatives:** keep everything in the app menu and add Settings too
  (two places for every setting); a Markdown library for the sheet (the
  changelog needs bullets and inline styles only); download release notes
  from GitHub (needs the network, and shows notes for versions not
  installed).

---

## D94. Beaver connects a smart TV itself

**Status:** Accepted (2026-09-29). Amends D89 ("no Beaver-side CDP client").

- **Why now:** D89 let a TV reach Beaver only through zapp-support's
  `scripts/tv-bridge.mjs`: Node 22, a zapp-support checkout and a command
  line with `--server ws://127.0.0.1:9080`. Testers and support people
  have Beaver, not those.
- **Decision:** **Connect a TV…** — in the Connected pill's device menu,
  on the "waiting for a device" screen ("TV? Connect a TV…") and in the
  Beaver menu next to Copy WebSocket Address (an action, so it belongs
  there under D92) — opens one sheet: IP address, port (Vizio 9555, Vidaa
  9226, others 9222; `host:port` in the address field works too), optional
  name. Connect shows progress, then the TV or an error that says what to
  check: unreachable, nothing on that port / not DevTools, no app page,
  page busy (another DevTools client attached). The last five TVs
  (`UserDefaults` `recentTVs`) reconnect in one click. Agents:
  `devices_connect_tv(host, port?, name?)` (a `.change` tool; it takes no
  focus), `devices_disconnect` to stop.
- **How:** `TVBridge` (`Beaver/Transport/TVBridge.swift`, in BeaverCore)
  ports the script: `GET /json/list` (else `/json`), the first `page` with
  a `webSocketDebuggerUrl`, `Runtime.enable` + `Log.enable` over
  `URLSessionWebSocketTask`, `toEvent`'s mapping (levels, `console` /
  `exception` / `log:<source>`, argument texts), re-discovery every 3 s
  after the page goes, and a new `register` each time it finds it. It
  prefers CDP's own timestamps (the script used its clock), unless they
  are more than a day from Beaver's (an unset TV clock). It reports its own
  state as `category: "bridge"` events, once per change, which the script
  printed to its terminal.
- **Reliability (amended 2026-10-05):** "Connected" means read: `start()`
  attaches first and waits for the TV's reply to `Runtime.enable` (5 s),
  then registers with Beaver, so a page that doesn't answer throws
  `attachFailed` and nothing reaches Beaver; later attach failures put
  their reason in the `bridge` line. A ping every 10 s with no pong in 5 s
  ends the page's socket ("the TV stopped answering"), so a TV that sleeps
  or leaves the network is re-discovered like a closed page. A ping that
  fails is a page that closed, not a quiet TV; halfway through the 5 s the
  bridge pings once more, because `URLSession` can miss a reset that lands
  as a ping goes out, and only a write brings it out (amended 2026-12-28).
  A reattach to
  the same page (same debugger URL) drops lines at or before the newest
  TV time already sent — `Runtime.enable` / `Log.enable` replay what the
  page kept — until the reply to `Log.enable` (id 2), which ends the
  replay; after it nothing is filtered (a TV clock may step back). Only ECONNREFUSED is "no DevTools on that port"; timeouts
  and unreachable hosts are "Can't reach the TV". `pick` prefers a page
  whose URL isn't about:/chrome*/devtools:. Connect: one in flight per
  device id (`TVConnects`, a second caller awaits the first, and connects
  afresh if the first caller cancelled); hosts are
  lowercased (a hostname and its IP are still two ids); any error or
  cancel after the start stops the bridge (`TVBridge.connect`), and
  `beaverUnavailable` carries its reason and points at the connection pill.
- **One code path:** the bridge is a WebSocket client of Beaver's own
  server on 127.0.0.1:9080 and sends the script's `register` and `event`
  frames. So the TV is the device D89 describes — its session, logs-only
  handling, naming, `cdp-<host:port>` device id followed across reconnects,
  Disconnect — with nothing new in the inbound loop, `LiveDevices` or the
  tools, and a TV the script already connected is found by its device id
  and not connected twice. Disconnect closes the bridge's socket, and a
  closed socket stops the bridge: nothing keeps a TV Beaver dropped.
- **Info.plist:** `NSLocalNetworkUsageDescription` (macOS asks before an
  app talks to the local network) and ATS `NSAllowsLocalNetworking` (the TV
  speaks plain http/ws).
- **Alternatives:** feed the store directly (a synthetic connection id in
  `LiveDevices`, the session, handshake and disconnect wiring done a
  second time beside the inbound loop, and Disconnect needing its own
  route to the bridge); bundle and run the Node script (Node isn't on
  testers' Macs); keep D89 only.

## D95. Issues: warnings and errors grouped by signature, ignorable per app

**Status:** Accepted (2026-09-29).

- **Decision:** an **Issues** tab (sidebar, under Log feed) and
  `issues_list` show a session's warnings and errors (or errors only)
  grouped by **signature** = subsystem + `SessionCompare.pattern` of the
  first 300 characters — exactly D81's grouping, so a signature means the
  same thing in Compare and Issues. Each group: worst level, count,
  first/last event id and time, the first message as an example, and 30
  histogram buckets over the session's first → last event. Sort: newest
  (last seen), most frequent, errors first. The badge counts error groups;
  the Log feed's filter bar has a ⚠ chip; Sessions' details pane shows the
  counts and the top three.
- **SQL, for 100k+ events** (`LogStore.issues`): identical lines per time
  bucket are grouped first, so `BEAVER_PATTERN()` runs once per distinct
  line and bucket, only on warning/error rows (`idx_event_level`); then per
  pattern and bucket; then per pattern with the buckets as `b:n` pairs.
  100k events with 40k distinct warnings/errors: ~0.1 s (release). At most
  500 groups, worst and most frequent first; past that the result says
  it's capped.
- **A row → the Log feed:** a new `Filter.pattern` (also the `pattern` key
  of every MCP log filter) adds `BEAVER_PATTERN(substr(message, 1, 300)) = ?`
  — the very expression the group was built with — to the subsystem chip
  and the Issues view's level. That reproduces the group exactly, first
  event selected. The query syntax (D88) couldn't: it is zapp-support's,
  rule for rule, and a regex built from a pattern over- or under-matches
  (`<n>` inside words, literal `<n>` in a message, the 300-character cut).
  The pattern shows as a removable orange chip; it is not saved with a
  named filter (like Clear), and export writes the rows it shows (format
  unchanged).
- **Ignore:** known noise is marked per **app** — D81's `sameApp`: bundle
  id when both sides know it, else the app name — in a new table
  `ignored_issue` (migration `v12_ignored_issue`), so it applies to that
  app's later sessions. A session naming no app can't ignore (Beaver
  couldn't tell its next sessions apart). Ignored groups are hidden and
  counted ("Show ignored (N)"), and come back with Unignore.
- **Agents:** `issues_list(sessionId?, minLevel?, includeIgnored?, limit?)`
  with each group's `signature` and the `logs_query` filter for it, and
  `issues_ignore(signature, ignored)`. The ignore list is the person's
  setting, and hiding an error from them is the risk; but CLAUDE.md gives
  every capability a tool, and a person asking their agent "ignore that
  one" is the use. So the tool exists, is journaled like every call, and
  its description says: only when the user asks.
- **Live:** the view model re-reads on appends at most once a second (4×
  the last query's time if that's longer); signatures new since the first
  read are highlighted for four seconds.
- **Alternatives:** grouping in Swift (every warning read into memory);
  a separate normaliser (two meanings of "the same line"); ignoring per
  session (noise comes back every run); per subsystem only (too coarse).

## D96. No Zapp token

**Status:** Accepted (2026-09-29). Supersedes D79's CMS part and D92's Zapp tab.

- **Decision:** Beaver no longer asks the Zapp CMS. Settings → Zapp,
  `ZappToken`, `ZappTokenCheck` and `build_params` are gone; App Info reads
  the app's storage and the config files at the URLs the app keeps in
  `applicaster.v2` (D79). A token saved by an older build is deleted from
  the login keychain at launch (`LegacyZappToken.remove()`).
- **Why:** everything the token gave is in storage. The app keeps its
  config URLs (`layout_url`, `cell_styles_url`…) and its versions
  (`build_version`, `quickbrick_version`, `sdk_version`, `version_id`).
  build_params were misleading: they describe the Zapp version's newest
  build, not the installed one. On a real session Info showed build 70 and
  QuickBrick `alpha` from the CMS while the device ran build 66, `rc.95`.
  No token means no secret to keep and nothing for a tester to set up.
- **Lost:** "Zapp already has a newer build of this version" and the
  device target. Neither was asked for.
- **Alternatives:** keep the token optional, with storage winning and CMS
  values shown next to it (built, then dropped: a setting for one hint);
  keep the CMS first (wrong values).

## D97. One app launch, one session

**Status:** Accepted (2026-10-02).

- **Decision:** the SDK's handshake carries `launchId`, a UUID made once per
  app process (PROTOCOL.md §4.4). When a handshake that is a connection's
  first frame has a `launchId` and a `deviceId` that an ended session already
  holds (`session.launch_id`, `device_uid`), Beaver reopens that session,
  moves the connection onto it and deletes the empty one the connection
  opened. A restart makes a new `launchId`, so it is a new session. The new
  session is deleted only after the connection moved, so D75's replacement of
  a deleted live session doesn't fire.
- **Why:** an app sent to the background or on a network blip reconnects, and
  each reconnect was a new session: one run showed as three short sessions
  (16 events, 438, 1). The device id is stable across runs, so it can't tell a
  reconnect from a restart; only an id per process can.
- **Lost:** the events sent while the socket was down (the SDK doesn't
  buffer); Beaver adds an info line to the session where the gap is.
- **Alternatives:** merge by time (sessions of one device within a minute) —
  also glues a quick relaunch onto the last run; continue when the new
  session already holds rows — moving rows between sessions, and an SDK that
  logs before its handshake has no safe first frame; skip the empty-session
  delete — leaves an empty row per reconnect.
- **Amended (2026-10-05): a live session is taken over; the launch id alone
  matches.** iOS and Android reconnect in about a second, while the old
  socket is still open to Beaver (half-open: keepalive needs ~20 s, and the
  15 s silence close doesn't apply to a socket that spoke). The session was
  live, so the reconnect opened a second one, and repeated reconnects
  alternated logs between the two. Now a first-frame handshake whose
  `launchId` a connection still writes takes that session over: the old
  connection is let go first (its later close ends nothing, its MCP client
  is closed) and then closed (no 4000, D98), the new one moves onto the session, the empty
  new session is deleted, and the info line is added. An ended session is
  reopened as before. A connection waiting for a replacement of its
  deleted session (D75) whose launch came back on another connection
  meanwhile is closed the same way instead of getting one. The match no longer needs `device_uid`: the
  `launchId` is a random UUID per process, and apps with no device id, or
  the model as one (iOS before it captured the UUID, Android with no UUID,
  web without one), never merged. `register` clients (D89) stay out. The
  window is told of the first frame after the session is chosen, so a
  reconnect of the viewed device keeps the view, its filter and its Clear
  watermark. The routing lives in `SessionRouter` (Domain), so `swift test`
  covers it; BeaverApp's inbound loop calls it.
- **Also:** ending or deleting a session stores the events still queued for
  it first (PROTOCOL.md §6.4), and the batched write skips rows of a session
  deleted meanwhile, so one deleted session no longer loses every device's
  batch with a "Couldn't save N events" toast. Delete all tells the window
  before it gives the disk space back. D87's sweep never ends a session
  before its start (a device clock behind the Mac's).

## D98. Disconnect closes with code 4000, and the app stays away

**Status:** Accepted (2026-10-05). Amends D73's Disconnect.

- **Decision:** a person's or agent's Disconnect (the device menu, the
  toolbar, `devices_disconnect`) sends a WebSocket close frame with code
  **4000** and reason `disconnected by Beaver`, then closes the connection
  (cancelled after 1 s if the client doesn't answer). An SDK that receives
  4000 stops reconnecting until the app returns to the foreground, the
  logger URL is set or the sink turned on again, or the app relaunches. Any
  other close or network error still means reconnect with backoff. Beaver's
  other closes (silence timeout, server stop or re-bind, a zombie socket)
  never use 4000, so the app comes back after them (PROTOCOL.md §3.4).
- **Why:** Disconnect only cancelled the socket, and every SDK reconnects:
  iOS/tvOS and Android (quick-brick-xray 2.64.2 or later) after about 1 s,
  the web on its next log. With D97 they came back into the same session,
  so Disconnect looked like it did nothing. A close code needs no new frame
  type, and older SDKs that ignore it behave as before.
- **Client side:** the quick-brick-xray PRs for iOS/web and Android park the
  sink on 4000 (quick-brick-xray <version TBD — the release carrying the iOS/web and Android 4000 parking PRs>). Beaver 4.22.0 or later sends it.
- **Alternatives:** a `command` frame asking the app to stop (a new frame
  type, and lost if the app is mid-reconnect); a cooldown in Beaver that
  refuses the device's reconnects (the app keeps retrying and logs warnings);
  4000 on every close (a timeout or Beaver restart would strand the app
  until it is foregrounded).

## D99. Player controls in the Log feed's detail pane

**Status:** Accepted (2026-10-29). A narrow exception to "the UI only shows
toolboxes" (D75–D77); D91 (Beaver #57) stays rejected.

- **Decision:** while the viewed session is live, its app has the X-Ray
  `player` toolbox (QuickBrick v16.0.0-rc.108 or later) and `player.state`
  says `active`, a Player block is pinned under the Log feed's detail pane:
  play/pause, −10 s / +10 s and a bar dragged to seek (one `player.seek` on
  release) on VOD, Next when `player.state` reports
  `next` (`player.next` runs the Play Next overlay's own action, so its
  analytics fire once), and the state. Beaver polls
  `player.state` every second while the Log feed shows a live session (3 s
  timeout, never two at once, every 5 s after three failures); clicks while
  a command is on its way are dropped, so they never pile up on the
  device's one-at-a-time line ahead of agents' calls and looks for the toolbox every 10 s while it's
  missing. Errors are a line in the block, never a toast; nothing activates
  Beaver or the device. Hotkeys are ⌥⌘P, ⌥⌘←, ⌥⌘→, ⌥⌘N: plain Space and arrows
  are the feed's, ⌃Space is macOS's input switch.
- **Why:** testers drive TVs from Beaver while reading the logs; a remote is
  slow for "pause, jump, look, go on". The toolbox already existed for agents
  (`tools_call player.*`), so no new wire frame or MCP tool is needed.
- **Not D91:** #57 ran any tool of any toolbox from a form built from its
  schema, with confirmations, history and log lines, so a person could wipe
  storage, log out or restart the app from Beaver. This is a fixed set of
  five calls on one toolbox, none destructive, built for one job. Running
  arbitrary app tools from the UI stays out.
- **Ad breaks:** on VOD Beaver marks the breaks it saw (the content position
  under the ad when the app reports it, else that of the last poll before
  `ad` turned true, up to a poll early; forgotten after a seek; per entry, in
  memory). Not on live, where the DVR window slides under fixed ticks.
  QuickBrick has no list of breaks up front: the entry's `video_ads` covers
  client-side schedules only, SSAI breaks come in the stream. During an ad on an app
  that doesn't report `contentPosition`, the bar keeps the content's last
  position.
- **Richer state:** QuickBrick v16.0.0-rc.122 (v15: the first release after
  15.1.21; applicaster/QuickBrick#8976, #8977) adds `seekableDuration`,
  `contentPosition`/`contentDuration`, `drm` (key systems from
  `entry.extensions.drm`), `lastError`, `next`, and which player plays:
  `plugin` (its id: the default player, Brightcove, Kaltura…) and, for the
  default player on the web, `engine` (hls.js, dash.js, Shaka, video.js). Every field is optional in Beaver: an older app
  shows less, and on VOD without `seekableDuration` the seek controls stay
  on and the app's refusal shows. Beaver derives the stream type: VOD, LIVE,
  or LIVE · DVR when `live` has a seekable range.
- **No seeking on live:** engines count live positions differently (native
  players back from the live edge, hls.js/dash.js/Shaka forward) and the
  apps' own controls seek live by offset, so on live the block has
  play/pause and Next only, no bar. A live-clock normalisation in the
  toolbox was tried and dropped (review, 2026-10-29). Brightcove's DRM needs
  a Zapp-Frameworks follow-up.
- **No geo-block badge:** no engine reports a geo block, only error text (a
  403, Brightcove's `CLIENT_GEO` subcode in its log). Guessing would flag the
  wrong thing, so the block shows `lastError` and a badge waits for an
  engine to say so.
- **Alternatives:** a generic tool runner (D91, rejected); a separate player
  window (another place to look, away from the logs); always showing the
  block with "Nothing playing" (space taken from the payload for nothing).

## D100. Search reaches the context payload; `ctx:` names a key of it

**Status:** Accepted (2026-11-09). Amends D40 and D88.

- **Decision:** the `{}` payload toggle (`Filter.searchPayloads`) searches
  `context_json` as well as `data_json`, in Search and Exclude, for the Log
  feed and every filter-taking MCP tool. The query syntax gains `ctx:`:
  `ctx:text` (the context contains text), `ctx:key=value` (the value at that
  key — a dotted path for nested keys, case-sensitive — contains value) and
  `ctx:/re/`. `ctx:` is searched with the toggle off, as `msg:` is.
  `logs_query` with `includeData` shows each row's context next to its data,
  each cut at 2 KB.
- **Why:** X-Ray puts flow ids (`payment_session_id`) in the event's
  context, not its data; one filter should show a whole purchase flow.
- **Cost:** contexts reach 80 KB (hooksManager), so plain words still touch
  context only with `{}` on (D40). `ctx:key=value` runs a `LIKE '%value%'`
  first and `json_extract` only on rows that pass it; `json_valid` keeps a
  malformed payload from failing the query.
- **Differences from zapp-support:** `ctx:` is Beaver's; there it is plain
  text until zapp-support adopts it.
- **Alternatives:** searching context with the toggle off (every query pays
  for 80 KB rows); `ctx:` as `json_each` over every key (parses every
  context on every query).

## D101. Beaver drives a TV like its remote (LG first)

**Status:** Accepted (2026-12-11). Design: `plans/2026-12-11-tv-remote-design.md`.
D91 (Beaver #57) stays rejected.

- **Decision:** Beaver drives an LG webOS TV the way its remote does —
  keys, text into the TV's on-screen keyboard, launching and closing apps,
  a screenshot — natively, in Swift, with nothing installed on the TV or
  changed in the app or in quick-brick-xray. Agents get six tools on the
  existing MCP server: `remote_status`, `remote_pair`, `remote_press`,
  `remote_type`, `remote_app`, `remote_screenshot`. People get a **remote
  strip** pinned in the Log feed's detail pane, directly above the player
  block (D99), while the viewed session is live, its platform is `lg_tv`
  and its address isn't this Mac's; View → **TV Remote** (on by default,
  persisted as `tvRemoteVisible`) turns it off. The strip: ◀ ▲ ▼ ▶, OK,
  Back, Home, Rewind, Play, Pause, Fast forward; a text field (Return types
  its text, `replace: false`, and clears it), the keyboard's Enter, and a
  camera that copies a screenshot to the clipboard ("Screenshot copied" for
  2 s; no file). Clicking its "TV" label gives it keyboard focus: then the
  arrows, Return (OK) and Esc or ⌫ (Back) go to the TV, nothing else, and
  only while that label has focus — the text field and the Log feed keep
  their keys. Two rows of icons in the usual pane, one when it is wide
  enough, three at the pane's narrowest (`ViewThatFits`). Errors are one
  line in the strip with Retry, or with **Pair…** when the TV's certificate
  changed (Retry would fail again; `RemoteStrip.errorAction`); **Pair…**
  while an agent's sequence holds the TV ends in that line too ("busy").
  No toasts, no alerts, nothing activates Beaver or takes focus. A person's
  presses aren't journaled (the journal is agents' calls).
- **Why:** testers and agents reading an LG app's logs had to switch to the
  physical remote, or run a teammate's Python server (`LGTVMCP`: Python 3.14
  and uv, 38 tools, its own MCP bound to `0.0.0.0`, the key in a plain
  JSON file). In Beaver, a key press and the logs it caused come back in one
  call, on the same `deviceId` and journal as every other tool.
- **How:**
  - **The seam.** `Beaver/Transport/Remote/` (BeaverCore, outside
    `Beaver/MCP/`, so the strip works with Agent Access off): `TVRemote`
    is the protocol every driver implements, with a neutral vocabulary —
    `RemoteKey` (UP…CHANNELDOWN, aliases ENTER/SELECT → OK, RETURN → BACK),
    `TVRemoteError` whose texts say what to check. `LGRemote` is the only
    driver; `TVRemotes`, one actor owned by `AppEnvironment` and shared by
    the tools and the strip, keeps one remote per TV address and runs **one
    sequence at a time per TV**: an agent's whole `remote_press` holds the
    TV, a click while something is in flight is dropped (D99's rule), and
    an agent's call waits at most 5 s for a busy TV, then fails "busy — try
    again". Connections are lazy and close after 5 idle minutes. Samsung,
    Vizio/Vidaa and an X-Ray toolbox fit later as more `TVRemote`s under the
    same tools and strip (design §7).
  - **Which TV.** A remote belongs to an address, not a session (the app
    can be launched while it isn't running). `host` is taken as given (a
    TV reached through a tunnel is `localhost`); otherwise the device's
    peer address (`WSServer.peerHost`, `AppEnvironment.host(of:)`). A
    device on this Mac has no remote ("runs on this Mac"), and one whose
    address Beaver doesn't know says to pass `host`. `beaver_status` shows
    each device's `host`.
  - **SSAP**, ported from tester-army's `lg-ssap.js`: `wss://<host>:3001`,
    then `ws://<host>:3000` (2023+ webOS answers only on 3001); register
    with the stored client key; keys over the pointer socket (opened on the
    main socket's scheme, host and port — the TV may name another
    interface), one `type:button` frame per key; `ssap://` requests for
    text, Enter, apps, launch/close, the screenshot (`tv/executeOneShot`,
    then a GET of its image) and the model and OS. Getting ready (socket,
    register, key socket, a reconnect after a drop) shares **10 s per
    call**; past that a dropped connection fails the call and the next one
    reconnects. The model and OS read after a pairing are best-effort
    within 5 s.
  - **Pairing and the Keychain.** Only `remote_pair` and the strip's
    **Pair…** let the TV show its "allow this device?" prompt; every other
    path without a stored key fails `notPaired` without registering, and the
    strip appearing touches no network (its first state comes from the key
    store). The key lives in the Keychain: generic password, service
    `<bundle id>.tv-remote`, account the host, value `{driver, clientKey,
    certSHA256?}`. A stored key the TV answers with a prompt is stale (the
    TV was reset): the socket closes at once and the key is deleted, so the
    prompt flashes once and never again. No "forget" action. Keyed by
    address: a TV whose IP changes pairs again.
  - **The certificate rule.** The TV's TLS certificate is LG's own chain and
    matches no host or trust store; the remote's own `URLSession` delegate
    accepts it for that host only (never process-wide) and stores the
    leaf's SHA-256 with the key on first use. A different certificate is
    `certificateChanged`, raised before anything is sent; a host with a
    stored hash is never tried over plain `ws`; `remote_pair` then pairs
    from scratch and never shows the old key to the new certificate. The
    rule is one function (`LGRemote.checkCertificate`), to drop if LG's
    certificates turn out not to be stable per TV (design §8). What it
    costs: the first pairing trusts whoever answers at that address, so an
    active attacker on the LAN at that moment can learn the key or stand in
    for the TV and receive what is typed. Older TVs on `ws://:3000` have no
    TLS and no pin, so the key and typed text cross the LAN in clear.
    `remote_pair` after `certificateChanged` re-trusts on the caller's
    say-so: the old key is protected, later typed text is not.
  - **The manifest goes signed first, then unsigned** (2026-12-23). The
    register request carries the manifest every third-party remote uses,
    signed as "LG Remote App". New firmware refuses that signature
    before it asks anyone (`403 Pairing rejected: blacklisted certificate
    detected`). So an error before any prompt sends the same request
    again on the same socket, without the signature and with the signed
    block's permissions asked for in the open, as aiowebostv does since
    its PR 729. Signed first, because older firmware grants more with it.
    The remote remembers that the TV refused, for as long as Beaver keeps
    it (until 5 minutes without a call, D101): later connections to it
    register once. A TV that refuses both manifests is
    quoted (`refused`, with its own words) and the signed one goes first
    again; "declined" is said only after a prompt was shown. A TV that
    hangs up after refusing gets the unsigned one on the next connection
    (tester-army registers again on a new socket; the TV this was seen on
    took the second register on the same one).
    *Cost:* the first connection to such a TV after Beaver starts, or
    after 5 idle minutes, sends one refused register; a TV that hangs up
    on refusing fails that one call. And Beaver 4.26.0 and 4.27.0 can't pair with
    such a TV at all.
  - **The 60 s limit.** No tool call runs longer than 60 s (D53's ceiling,
    so clients' timeouts stay above it; a client that gives up and retries
    would repeat keys, which aren't idempotent): 5 s waiting for a busy TV,
    10 s getting ready, 45 s of sequence — `(keys − 1) × delayMs +
    collectLogsMs` ≤ 45000, at most 30 keys — and `remote_pair` at most
    50 s plus the 5 s info read. A request that can't fit is refused before
    anything is sent; a key that fails mid-sequence names the keys already
    sent.
  - **Typed text is never recorded.** `remote_type`'s text appears in no
    summary, body, `structuredContent`, journal entry or log line ("Typed
    12 character(s) on …"), and is scrubbed from the TV's own error text.
    The strip's field logs nothing either: it is often a test password.
  - **Sent, not delivered.** The TV acknowledges nothing per key: results
    say "sent" and point at the logs (`collectLogsMs`) or
    `remote_screenshot`. The same holds for text and apps: with no field
    focused the TV takes `remote_type`'s text silently (sent, not typed),
    and `remote_app(launch)` reports what the TV answered, not that the app
    is on screen; their `Next:` point at `remote_screenshot` and
    `remote_status`'s `foregroundApp`. Screenshots come back as an MCP
    image block (`ToolResult.images`) and are kept in Beaver's caches folder
    (`tv-screenshots/`, the newest 20). The picture's address is the TV's
    word: only `http`/`https`, no redirects, 10 MB counted while it arrives
    and one 10 s deadline for all of it.
  - **Why a TV doesn't answer.** `remote_status` gives the reason
    (`problem`), not only `reachable: false`: on the test Mac macOS had
    denied Beaver Local Network access, and two TVs that were on looked
    off. A device that isn't an LG TV (an iPhone, a `tv-cdp` bridge) is
    told so ("is iOS 18; Beaver drives LG TVs only so far"), not to pair
    its address. What a TV says (model, OS, app titles, errors) is cut to
    one line of 200 characters.
  - `Info.plist`'s `NSLocalNetworkUsageDescription` says Beaver also
    controls the TV like a remote. The MCP server stays on 127.0.0.1.
- **Not D91:** #57 ran any tool of any toolbox from forms built from their
  schemas. This is a fixed set of keys and actions for one job, like D99's
  player block: no schema-built forms, no arbitrary calls.
- **Consequences:** "a caller that gave up or was cancelled never sends
  anything later" (design §4.2) holds for the strip, for a caller still
  waiting for a busy TV, and for an agent whose client dropped
  mid-sequence: the MCP listener cancels that call (Beaver 4.25.1), and
  `remote_press` stops at its next pause (`pressStopsWhenCancelled`). The
  keys already sent stay sent, so MCP.md's recipe says to take a screenshot
  after a dropped call before repeating. A request the driver retries after
  a drop (design §4.3) can type the text or launch the app twice.
- **Checked on a TV** (LG 43UK6300PUE, webOS TV 4.0 05.50.70, 2026-12-11):
  pairing, keys, text, apps and the screenshot work over plain `ws` on
  3000. A focused `<input>` in a Zapp app's page opens the TV's keyboard
  and `remote_type` types into it (`replace: true` replaces); with no field
  focused the TV accepts the text silently. `remote_app(launch)` of an id
  that never came to the foreground still succeeded. Keys sent during the
  app's splash are lost: wait for the app (its session, or a screenshot)
  first. The screenshot is a 1920×1080 JPEG over `http`, 3–4 s, 33–270 KB;
  unprotected video is captured (DRM not tried). Keys 1000–1200 ms apart
  all arrived (three sequences; 500 ms not tried).
  LG 32SQ780S-WY with new firmware, 2026-12-23, build 2f88794: pairing
  failed within a second with "declined the pairing", and nobody had
  been asked. The TV's own words, on 3000 and on 3001: `403 Pairing
  rejected: blacklisted certificate detected`, which is the published
  "LG Remote App" signature in Beaver's manifest. A register without the
  signature got the prompt, and with that change (above, then a patch
  by hand) the TV paired and still answered after Beaver restarted, with
  no new prompt. Then, without the signature: HOME, RIGHT, UP, OK, BACK,
  EXIT, the volume keys; PAUSE, PLAY, FASTFORWARD and REWIND (read off
  the player's timer in screenshots); the app list (25); YouTube
  launched and closed; text typed, added, replaced and cleared in the
  TV's search; screenshots. So keys, text, apps and screenshots need no
  signature. `remote_status` says "OS version unknown" there: the
  version read may need a permission only the signed manifest gives; it
  is no error, and the status reads "paired, OS version unknown". A
  screenshot of an HDMI input is all black, so black doesn't mean the
  screen is off.
- **Still to check on a real TV** (design §8): the `wss` path past the
  handshake (a 2023+ TV answered a TLS 1.3 handshake and its unanswered
  prompt timed out as designed), the certificate rule, a stale key, a
  declined prompt, the unsigned retry as Beaver's own build sends it, an
  LG that hangs up after refusing the signature, `remote_app(close)`, whether 500 ms between keys is
  enough on webOS 4.4, protected video, whether the certificate is per TV
  and stable, whether closing the socket takes a prompt off the screen.
- **Alternatives:** run the Python server beside Beaver (testers have no
  Python 3.14 or uv — D94 refused bundling Node for the same reason; a
  second MCP endpoint; no link to sessions, the journal or `deviceId`; 38
  tools doubling Beaver's surface); keys through an X-Ray toolbox inside the
  app (every platform, no pairing, but synthetic events that work only
  while the app's JS runs — no Home, no TV keyboard, no launching — and an
  SDK release plus app rebuilds; kept as a possible driver for TVs with no
  network remote).

## D102. A Debug build never updates itself

**Status:** Accepted (2026-09-30; merged 2026-12-12). Amends D13.

- **Decision:** in Debug (`#if DEBUG`) `BeaverApp` creates Sparkle's
  controller with `startingUpdater: false` and skips the launch check. No
  scheduled check, no background download, no install on quit; Beaver →
  Check for Updates… stays disabled. Release is unchanged.
- **Why:** a Debug build carries the project's `MARKETING_VERSION`, which
  is behind the newest release as soon as CI tags one. On 2026-09-30 a
  4.20.0 Debug build found 4.20.1, replaced
  `DerivedData/…/Debug/Beaver.app` with the signed release and relaunched:
  every device dropped and the change under test was gone.
- **Alternatives:** `updater.automaticallyChecksForUpdates = false` in
  Debug (Sparkle saves it in user defaults, and Debug and Release share the
  bundle ID, so it would turn off updates for the installed release too);
  a Debug-only `SUEnableAutomaticChecks = NO` (a value already saved in
  user defaults wins over Info.plist, and the launch check ignores it).

## D103. Beaver's tools first when an app toolbox does the same job

**Status:** Accepted (2026-09-30; merged 2026-12-12).

- **Decision:** X-Ray's native toolboxes overlap Beaver's own tools:
  - `logs.tail` / `logs.facets` overlap `logs_query` / `logs_facets`;
  - `storage.*` overlaps `storage_snapshot` / `storage_set` / `storage_delete`;
  - `console.*` overlaps `commands_send`;
  - `app.info` / `build.plugins` overlap `app_info`.

  Beaver's are the default: they cover the whole session, check that a change applied, journal it, and show it to the user. The app's are right in two cases:
  - its logs from before it connected (its in-memory buffer);
  - a storage value with spaces or line breaks (the command channel splits on spaces; the toolbox takes JSON).
- **Where it's said:** where the agent chooses, not only up front.
  - `ToolboxTools.beaverAlternative` adds a "↳ Beaver: …" line under each overlapping tool in `toolboxes_list(toolbox:)`, and the overview gets a one-line rule.
  - `beaverNext` puts Beaver's call first in `tools_call`'s `Next:` (`storage_snapshot` after `storage.set`, so the Storages tab sees it).
  - `storage_set`'s whitespace refusal spells out the `tools_call(storage.set …)` that sends it.
  - The MCP instructions carry the rule in two sentences, and MCP.md's toolboxes recipe the details.
- **Why:** the names nearly match (`logs.facets` / `logs_facets`), and an agent reaches for what it sees. The app's buffer has no ids or links, and a change made through a toolbox doesn't show in Beaver until storage is read again.
- **Alternatives:**
  - hiding the overlapping tools from `toolboxes_list`: loses the two cases where they're the right one;
  - instructions only: read once, forgotten by the time of the call.

## D104. The TV remote drives Samsung, Android TV / Fire TV and Apple TV

**Status:** Accepted (2026-12-12). Amends D101. Design:
`plans/2026-12-12-tv-remote-drivers-design.md`; the three protocols, with
their sources, in `plans/2026-12-12-tv-remote-wire-{samsung,adb,companion}.md`.

- **Decision:** the six `remote_*` tools and the remote strip (D101) drive
  four kinds of TV. No new tool and no per-platform argument: a registry
  picks a driver per TV, and a driver that can't do something answers
  `unsupported` with what to use instead.

  | driver | session platforms | pairs with | keys | text | apps | screenshot |
  |---|---|---|---|---|---|---|
  | `lg` (D101) | `lg_tv` | a prompt | all | yes | launch, close, list, foreground | yes |
  | `samsung` | `samsung_tv` | a prompt | all | replaces the field | launch, close; list on 2019 and older | no |
  | `androidtv` | `android_tv`, `amazon_fire_tv` | a dialog | all but EXIT | ASCII | launch, close, list, foreground | yes |
  | `appletv` | `tvos` | a code | 15 | yes, no Enter | launch, list | no |

- **Why:** testers and agents reading a TV app's logs in Beaver had the
  remote for LG only (D101); the other three platforms Zapp ships to still
  meant the physical remote, `sdb`, `adb` or `atvremote` beside Beaver.
- **How — the seam:**
  - **A driver** (`RemoteDriver`, `Beaver/Transport/Remote/`) is a value:
    id, name, the session platforms it serves, how it pairs (`.prompt` or
    `.code`), its capabilities and keys, the phrases that differ per kind
    of TV, and a factory for its remote. `RemoteDriver.all` is the list;
    `TVRemotes`, the tools and the strip know a driver only through it.
    Adding a kind of TV is one file and one element of `all`.
  - **Which driver.** In order: the caller's `driver` argument
    (`remote_pair`, `remote_status`); the connected session's platform; the
    stored credential's driver; else every driver's port is probed (3 s,
    enforced by the registry, so a driver that hangs can't hang the call)
    and exactly one must answer. The argument comes first because it is
    the only one a caller states on purpose and the only way out when a
    platform hint is wrong. *Cost if wrong:* a wrong `driver` reads as
    "nothing answers like that kind of TV"; dropping it fixes the call.
  - **One credential per address, never shown to another driver.** A TV is
    paired when a credential is stored for its address and names the
    driver picked; anything else is `notPaired`, and each driver's remote
    sees the Keychain through a view that holds only its own credential
    (`DriverKeys`). *Cost:* two kinds of remote on one address can't both
    stay paired. The Keychain item (D101) is unchanged; `clientKey` is each
    driver's own secret.
  - **Pairing with a code** takes two calls: `remote_pair(host, driver)`
    makes the TV show its code and returns `codeNeeded`; `remote_pair(host,
    code:, driver)` finishes on the connection the first call left open.
    The half-done pairing lives in the driver's remote, kept like any
    connected one; the TV isn't held between the calls. A code with nothing
    waiting, a wrong code and a code for a prompt TV each have their own
    error. The strip does both steps in place (a code field, **Pair**,
    **Cancel**); Cancel and the strip going away call
    `TVRemotes.cancelPairing`, which closes that connection so the TV takes
    the code down.
  - **Capabilities.** `RemoteCapability` keeps its four values;
    `remote_status` reports the driver's set and keys. A missing capability
    or part of one (`close` on Apple TV) is
    `TVRemoteError.unsupported(what:instead:)`, which the tools end with an
    example and never with "try again". `remote_press` refuses a whole
    sequence that names a key the remote doesn't have, before the first
    key. `Next:` lines suggest `remote_screenshot` and `foregroundApp` only
    on a driver that has them, and `remote_status(apps: true)` on a TV that
    can't list returns the status with the reason instead of failing.
  - **Sent, not confirmed.** Once a request that does something (a key,
    text, Enter, a launch, a close) has gone out, a timeout or a drop is
    `TVRemoteError.unconfirmed(what:)`: the TV may have done it, or still
    be doing it (closing an ADB stream doesn't stop what it started). The
    tools then never say "nothing was sent" and never suggest the call
    again, only how to check (a screenshot where the remote has one,
    else that the TV still answers and what the app logged); no driver
    sends such a request twice. What failed before it went out, and an
    error the TV answered, read as before. Instead of resending, the ADB driver checks a connection idle
    for over 1 s with a command that does nothing, and reconnects if that
    fails.
  - **A refused launch says what to try.** A TV that refuses to launch an
    app (`refused`, with its own words) usually can't open it from its
    own remote either: an expired build, a missing entitlement. The error
    says to open the app with the TV's remote, and to reinstall it if it
    doesn't open there. One helper names a launch
    (`TVRemoteError.launch(of:)`), so every kind gets the same advice.
  - **The 45 s stop.** D101 refused a sequence planned past 45 s; a driver
    whose key takes a second (ADB on Android ≤ 11) can run past a plan that
    fits. `remote_press` now also stops a sequence that has run more than
    45 s − `collectLogsMs` (+1 s) since its first key returned, naming the
    keys sent. A sequence planned exactly at the limit still sends every
    key, as in 4.26.0.
  - **Typed text and pairing codes are never recorded — and one test says
    so for every driver.** D101 scrubbed the typed text out of any
    `refused` error inside `remote_type`. That garbled sentences a driver
    words itself (typing "1" turned "over 1 MB" into "over … MB"), so the
    hiding moved to where a TV's own words arrive: `LGRemote.type` and
    `enter` scrub what the TV said (LG's output is identical); Samsung
    quotes the TV's words only in the verdict at connect, before any text
    is sent; ADB never quotes the output of the text command; the Apple TV
    driver quotes none of the TV's words (its error number only), except a
    refusal at the start of a pairing, before any code exists. So that a
    driver can't forget: `RemoteSecretsTests` runs over `RemoteDriver.all`.
    Each driver's fake TV answers a type with an error that echoes the
    text; the test types, presses a key and reads the status through the
    MCP server, and the text (as typed, shell-quoted, base64, hex, in
    either case) must be in no result, `structuredContent`, thrown error or
    journal row. It also checks that the fake received the text and that
    the echo reached the driver, so a case can't pass by doing nothing. The
    same holds for the code given to `remote_pair`, right and wrong. A
    driver added to `all` without its case fails the test.
  - **When a TV forgets Beaver.** LG, Samsung and ADB drop the stored
    credential when the TV asks to pair again (LG shows its prompt for a
    key it should know, Samsung answers `unauthorized`, ADB asks for the
    key once more), as D101 did. On LG's plain `ws` and on ADB nothing
    proves who answered, so a device at the TV's address can make Beaver
    forget the TV; the cost is pairing again. The Apple TV driver never
    drops one: until pair-verify completes the other side hasn't proven it
    is the TV, and a real Apple TV hangs up for no reason now and then. It
    answers `notPaired` and keeps the credential until a new pairing
    replaces it; `remote_pair` starts a new pairing whenever the stored one
    doesn't bring a session up. *Cost:* a credential the TV no longer
    accepts stays in the Keychain until that TV is paired again.
  - **The certificate rule** (D101) moved to `RemoteTLS.swift`, shared by
    LG and Samsung. It now also answers the challenge `URLSession` sends
    to a task (`bytes(for:)` never asks the session-level handler): without
    that every Samsung REST call failed, and an LG screenshot served over
    `https` would have too.
- **How — Samsung (Tizen).** Everything goes to `https://<host>:8002`
  under one pinned certificate: the info document (`GET /api/v2/`), the
  channel (`wss://…/api/v2/channels/samsung.remote.control`, client name
  always `Beaver`: the TV binds its token to the name) and the app calls
  (`POST` / `DELETE /api/v2/applications/<id>`).
  - The TV's first verdict decides: `ms.channel.connect` (store the token,
    a string or a number; TVs renew it), `unauthorized` (a Deny, or on a
    2018 TV probably a prompt nobody answered — the error allows for both;
    the credential is dropped), `timeOut` (asleep or another subnet),
    silence.
    A stored token never asks for a prompt. A TV in standby or without
    `TokenAuthSupport` (2016–2017) is recognised as a Samsung TV and told
    why it can't be driven, before any waiting.
  - Keys are `KEY_*` clicks, 120 ms apart; the TV acknowledges none, so
    the pause after each send doubles as the check that the channel is
    still up — a key, text or Enter whose channel drops in that pause is
    reported as unconfirmed.
  - `SendInputString` carries the field's **whole** text, so the driver
    follows the TV's keyboard events: `replace: false` works only when it
    has seen the field's text on this connection and the field isn't a
    password; otherwise `unsupported`, naming `replace: true`. Once
    Beaver has seen the keyboard close on a connection the text is
    refused; until then it is sent, and a TV with no keyboard open takes
    it silently. The field's text stays in memory.
  - No screenshot (the server has no such call; CDP's never answers on
    Tizen) and no foreground app (the API only answers "is app X
    visible"). The app list exists on 2019 and older firmware only.
  - *Costs if wrong:* a firmware that serves app calls only on 8001 can
    press keys but not launch (fix: a second base URL); 2016–2017 TVs
    aren't driven (they have no pairing at all); where `SendInputString`
    inserts instead of replacing, `replace: false` doubles the text; the
    certificate is probably shared by a firmware generation, so the pin
    tells "another device or an interception at this address", not "this
    very TV", and a firmware update can read as `certificateChanged`.
- **How — Android TV and Fire TV: ADB on TCP 5555**, spoken by Beaver
  itself over `NWConnection` (no `adb` binary, no adb server to collide
  with a developer's). Chosen over the Android TV Remote Service because
  it serves all six tools on both platforms (the service has no
  screenshot, no app list, text only into an open keyboard, and doesn't
  exist on Fire OS) and needs an RSA key instead of a hand-made X.509
  client certificate and protobuf.
  - The person turns on network debugging once and accepts "Allow USB
    debugging?" with **Always allow** ticked; a Deny is silence, so it
    reads as a timeout. Beaver's key is its own RSA-2048 key per TV, kept
    only in the Keychain — not `~/.android/adbkey`, which would skip the
    dialog but reads a private key from another tool's file.
  - Beaver sends a fixed set of commands (`input keyevent`, `input text`,
    `dumpsys`, `cmd package`, `monkey`, `am force-stop`, `screencap -p`,
    `getprop`, and `true` to check an idle connection). A caller's app id must match Android's package rule (no
    shell syntax fits it) and text goes inside single quotes; anything
    else is refused before a byte is sent. Output is capped (1 MB text,
    32 MB picture) and timed.
  - Text is printable ASCII only: `input text` types nothing at all when
    one character has no key, so other text is refused up front with the
    count of such characters. App titles are package ids. A screenshot
    over 1920 px wide or 2 MB is scaled and re-encoded as JPEG.
  - Only `android_tv` and `amazon_fire_tv` sessions map to this driver: a
    phone's ADB would work by accident, untested.
  - **A probe keeps its connection for the sign-in.** Asking a TV which
    kind it is (`remote_status`, a pairing with no `driver`, Add TV)
    opens a connection and reads adbd's AUTH. That connection waits up to
    10 s (`AndroidRemote.waitsForSignIn`) and the pairing or command that
    follows signs in on it; unclaimed, it is closed. Before, the probe
    dropped it and the pairing opened a second one.
    *Unconfirmed:* a Fire TV (2026-12-22) answered its first connection
    after a restart with AUTH and reset every later one, once that first
    one had been dropped before sign-in. That fits an adbd that stops
    serving after one such drop; another computer's adb holding the port
    would look the same, and the two weren't told apart.
    *Cost if wrong:* one unauthenticated connection held for up to 10 s a
    probe; nothing shows on the TV.
    *Not covered:* a status that no pairing follows within 10 s still
    drops one connection (an agent that asks the user before it pairs
    takes longer; `remote_pair` alone is always one connection); a status
    of a TV Beaver is already connected to opens a second one; two probes
    of one TV at the same instant.
  - **A port that takes the connection and closes it at once** says so,
    with what to do (turn network debugging off and on, look for another
    computer's adb), from a status, a pairing and Add TV. It read "nothing
    answers" or "the TV closed the connection".
  - *Costs if wrong:* a TV that offers only Android 11's "Wireless
    debugging" (TLS, `adb pair`) isn't driven — the error says what to
    turn on; the Remote Service can be added later as a second driver.
    ADB is a shell on the TV for whoever holds the key, on a link with no
    encryption: typed text crosses the LAN in the clear, as on LG's plain
    `ws`.
- **How — Apple TV: the Companion protocol**, what the iPhone's Remote
  app speaks, ported from pyatv 0.18.0 (MIT) with its own outputs as test
  vectors: OPACK, TLV8, SRP-6a (3072-bit, SHA-512) for the one-time
  pair-setup with the TV's 4-digit code, X25519 + Ed25519 pair-verify on
  every connection, ChaCha20-Poly1305 frames, and keyed-archive binary
  plists for text. The big-number arithmetic is Beaver's own
  (`Support/BigUInt.swift`): no dependency was added.
  - **Finding the TV.** The port differs per TV and changes, so the driver
    looks it up over Bonjour (`_companion-link._tcp`, `NSBonjourServices`
    in `Info.plist`) on every connect: it resolves each `AppleTV*` service
    as it appears and takes the one at the address asked for, giving up
    after 4 s. Only the port comes from the TV; the connection goes to the
    address the caller named. That lookup is the only discovery Beaver
    does. No automated test covers it (a test may not browse the network);
    run by hand against a fake advertised on this Mac, it answered in
    about a second.
  - **Pairing.** `remote_pair` sends the first message and holds the
    socket while the TV shows its code; the second call does the rest on
    that socket. Beaver checks the TV's SRP proof before it sends its own
    identity, and the TV's signature before it stores anything (pyatv
    checks neither). A code passed as a number is padded back to 4
    digits. A refusal at the start quotes the TV's words: no code exists
    yet, and on tvOS 26–27 that refusal is the thing to diagnose. The TV
    ends the connection about 30 s after it showed the code (32 s on
    tvOS 26.6.1), so the result that asks for the code, the window's line
    and `MCP.md` say "about 30 seconds".
  - **Every connection** runs pair-verify against the stored key and
    identifier, then the session bring-up in pyatv's order. The reader
    switches to the cipher on the frame that ends pair-verify and drops
    whatever arrived in the clear before it, so nothing planted on the
    path can pass for a later reply; after that, a frame that isn't sealed
    ends the connection. Two steps of the bring-up are best-effort, the
    touch pad and the session: Beaver sends no touches, and keys, text and
    a launch go without the session (the tvOS 27.0 simulator refuses both
    and takes all three; pyatv requires both, so it can't drive one).
    *Cost if wrong:* a TV that refuses the session and needs it for its
    app list answers the list with its own refusal, not a failed connect.
  - **Bounds on what the TV sends**, before it is read or decoded: 64 KB a
    frame until the TV is verified and 1 MB after, 50,000 values in a
    message, 4 MB of strings and data in a text plist (a shared object
    counts every time it is referenced). The numbers a TV chooses for SRP
    are checked before any arithmetic that could trap.
  - **Keys** are a HID down and up under one deadline; a call cancelled
    between the two still sends the up, so no key stays held. **Text** is
    a text-input session whose events get no reply: as with Samsung's
    keys, a short pause after the last event doubles as the check that
    the link is still up.
  - **Its name is the product's.** An Apple TV says which model it is by
    identifier (`AppleTV14,1`). Results, the list and the window say
    "Apple TV 4K (3rd generation)" instead (`AppleTVRemote.product`: the
    HD, and the 4K of the 1st, 2nd and 3rd generation; any other
    identifier is shown as it is). A list saved by an older build holds
    the identifier, so the name is made where it is shown as well.
  - No close, no foreground app, no screenshot, no Enter (the protocol
    has none: `remote_type(submit: true)` is refused before anything is
    typed, and the strip shows no Enter); 15 keys. A new identity per TV,
    so removing Beaver on one TV doesn't touch another.
  - A booted tvOS simulator advertises a Companion service at this Mac's
    addresses. Its app's session is refused like any device on this Mac
    (D101), so the simulator isn't supported (D106 changed that: it goes
    by its UDID). It runs Apple's own
    Companion service, so the driver was run against one (tvOS 27.0; its
    port read from the local process, nothing sent to the network):
    pairing with the code on its screen, a wrong code, pair-verify on a
    new connection, keys, text (added and replaced, Cyrillic included)
    and a launch work. It refuses the touch pad, the session and the app
    list.
  - *Cost if wrong:* an agent can't restart the app under test through
    `remote_app` (it uses the app's own toolbox or Xcode). Closing through
    the app switcher was rejected: it closes whatever is focused there.
- **What changed for an LG TV:** nothing on the wire or in timing, except
  that a text, Enter, launch or close whose connection drops before the
  reply is no longer sent again (D101 did, and could type it twice): it is
  unconfirmed, as is one the TV never answers. Sentences that said "LG" outside the driver now name the TV's
  model or the driver ("is iOS 18; Beaver drives LG TVs only so far" →
  "…which has no TV remote in Beaver (it drives LG, Samsung, Android TV /
  Fire TV and Apple TV)"); results gain `driver`. The task-level
  certificate handler fixes a screenshot served over `https`.
- **Checked on a TV** (2026-12-22, a build of this branch driven through
  the `remote_*` tools; "seen" is a person watching the screen, "TV" the
  TV's own REST API):
  - Samsung UN40NU7100 (2018, Tizen 4). Pairing works. The first prompt
    came back as `ms.channel.unauthorized` about 32 s after the call; the
    second attempt showed the prompt again and paired. So an unanswered
    prompt probably reads as `unauthorized` there, not `timeOut` (whether
    Deny was pressed isn't known), and the error for it now says both.
    The stored token drove the TV after Beaver restarted, with no pairing
    call (the TV wasn't restarted). HOME, the arrows, VOLUMEUP and
    VOLUMEDOWN: seen. MENU opened the TV's menu and EXIT closed it: seen;
    EXIT also closed a sideloaded app in front (TV). REWIND reached that
    app; which key code it arrived as wasn't read. The app list came
    back, with two sideloaded builds as `<package>.<name>`; launch and
    close of both: TV. `remote_type(replace: true)` typed into, replaced
    and cleared a search field: seen; without `replace` it was refused as
    designed. A text sent with no keyboard open succeeded and typed
    nothing. `osVersion` is null on this model.
  - Samsung QN65S95BAFXZA (2022, Tizen 6.5, on Wi-Fi), 2026-12-23, build
    2f88794 of the branch that adds D107–D110. Pairing works. Launch and
    close of an app by id, on port 8002: TV (8001 answers the same calls
    on this TV, so the fallback had nothing to do). HOME, RIGHT, BACK,
    EXIT, VOLUMEUP and VOLUMEDOWN: seen. Text typed, replaced and
    cleared: seen. PAUSE, PLAY, FASTFORWARD and REWIND in YouTube: seen;
    after FASTFORWARD YouTube pauses on its seek bar, and PLAY goes on
    from there. Not pressed: STOP, MUTE, MENU, INFO, the channel keys,
    digits, colors.
  - Apple TV 4K (AppleTV14,1, tvOS 27.2.1, plugged into the Samsung
    above), 2026-12-23, build 2f88794. So the Apple TV driver stays.
    Pairing by the code worked the first time (what pyatv issue #2837
    reports didn't happen here). The app list came back, 34 apps (a
    simulator refuses it). A launch; HOME, RIGHT, BACK: seen. VOLUMEUP
    and VOLUMEDOWN reach the TV it is plugged into. PAUSE, PLAY,
    FASTFORWARD and REWIND in a playing video: seen. Text typed, replaced
    and cleared: seen. The launch of an enterprise build was refused with
    error 1: that app doesn't open from the TV's own remote either
    (probably its provisioning expired), so the error now says to try it
    there. Not tried: a wrong code, the channel keys.
  - Apple TV HD (AppleTV5,3, tvOS 26.6.1), 2026-12-28, build 73f79f2:
    paired by code and named "Apple TV HD"; 31 apps listed; HOME, RIGHT,
    BACK, OK held; Search launched; text replaced and cleared; off and on
    from the window. A code typed 34 s after it showed came too late.
  - NVIDIA SHIELD Android TV (Android 11) through the ADB kind,
    2026-12-23, build 2f88794, the first Android TV driven this way.
    Paired the first time with Network debugging on, and with no probe
    of port 5555 before the pairing. Launch by package: the app was on
    screen in 2 s. The app list. Screenshots at 1920×1080, over a
    playing video too. HOME, BACK, LEFT, DOWN. Text typed, added,
    replaced and cleared (read off screenshots). Power off, and a second
    call sent nothing. Asleep it still answers `remote_status`, and its
    screenshot is all black. HOME doesn't wake it over ADB (D111).
    `input keyevent --longpress` is no long press to an app that times
    the press itself (D109). Pairing over ADB replaced the Google TV
    kind's key for that address without a word (D107). Not pressed: the
    media and volume keys.
  - LG 43UK6300PUE (webOS 4), for regressions: DOWN reached the app, a
    launch was confirmed by the foreground app, the screenshot works.
    Text wasn't tried.
  - A Fire TV, not paired in the end, so no key, dialog or command was
    checked on Fire OS. With ADB debugging on it accepted TCP on 5555 and
    closed every connection at once, with nothing sent; Google's `adb`
    failed the same way. After a restart the first connection got AUTH
    and every later one was reset ("A probe keeps its connection" above).
  - A Google TV, not reached: it offers only "Wireless debugging" (TLS on
    a port of its own), 5555 is closed. Ports 6466 and 6467 are open
    there, so the Android TV Remote Service would reach it: a second
    driver, not built. `adb`'s own pairing with that TV, about eleven days
    old, was refused (`CERTIFICATE_UNKNOWN`). Likely, not checked: Android
    11's 7-day authorization timeout, which would expire Beaver's "Always
    allow" key too (Developer options → Disable adb authorization
    timeout turns it off).
- **Still to check on a TV** (design §8 has the full list):
  - Samsung: on a newer TV the keys not pressed above (STOP, MUTE, MENU,
    INFO, channels, digits, colors); on any TV a token the TV forgot,
    Access Notification set to "Every Time", `KEY_BLUE`, which key code
    `KEY_REWIND` arrives as, the certificate after a TV restart and across
    two TVs; and whether Tizen 4 sends the keyboard events at all (adding
    without `replace` was refused and a text with no keyboard open went
    out, which fits a TV that sends none).
  - Android TV: on the SHIELD above the media and volume keys; "Always
    allow" across a reconnect; Android 12+'s `dumpsys`; a 4K screenshot.
    Then Fire OS, all of it, and there whether one connection dropped
    before sign-in is what stops its adbd; and whether an "Always allow"
    key outlives a week unused.
  - Apple TV: an Apple TV HD on tvOS 26 (pyatv issue #2837 reports no
    code shown, or the right code refused, for some; the 4K above had
    neither), a wrong code, how long the TV keeps a code up, `_mcc` 7 for
    skip, what a TV that forgot Beaver answers (an error, or a hang-up),
    and the Bonjour lookup on a Mac that never granted Local Network.
- **Alternatives:** per-platform tools (`samsung_*`, `adb_*`: four
  vocabularies for agents; D101 already refused them); shelling out to
  `adb`, `pyatv` or `samsungtvws` (testers run a built bundle with no
  Android SDK, Python or Node — D94, D101); the tool-level text scrubber
  kept beside the drivers' (it can't tell a TV's words from Beaver's, so
  it mangles one of them).

## D105. The TV remote has its own window and a list of TVs

**Status:** Accepted (2026-12-22). Amends D101 (no "forget" action, a
dropped click) and D104 (no new tool).

- **Decision:** a small window, **TV Remote** (Window menu, ⌥⌘R; also a
  button in the strip and on the "Waiting for a client" screen), drives a
  TV without an app connected to Beaver. It has a list of TVs with names,
  and the same keys, text field and camera as the Log feed's strip. The
  strip stays. View → **TV Remote** is renamed **TV Remote in Log Feed**.
  Agents name a TV the same way (`host: "Living room"`), and get one tool,
  `remote_tv` (save, move, forget).
- **Why:** testers drive a TV when no logs are involved: a release build, a
  TV app Beaver can't read, the TV's own settings. They used a separate
  Node page for that ("TV Lab Remote"), which needs Node, Python and `adb`.
- **How:**
  - **One view, one model.** `RemoteControlsView` draws a `RemoteStripModel`
    in two layouts; the strip and the window differ only in how they pick
    the TV. Two models of one TV stay in step through
    `TVRemotes.changes()`: a pairing made in the window, in the strip or by
    an agent shows in all of them.
  - **The list** is `TVRemotes`' (`SavedTV`: address, kind, name, model), kept in
    `UserDefaults` (`savedTVs`); the keys stay in the Keychain by address
    (D101). A paired TV without a record is on the list too, so TVs paired
    before this version appear by themselves.
  - **The model** is what the TV says of itself when it pairs or answers
    `remote_status(host:)`. A TV without a name is called by it ("LG
    32SQ780S-WY at 192.168.1.68"): with two LGs in one office, "LG TV at
    <address>" had us drive the wrong one. A TV paired before this and not
    asked since still reads "LG TV at …": opening the window asks no TV
    for its model (since D111 it asks the selected TV one thing, whether
    it is on). Paired anew, or as another kind, it drops the old model.
  - **Adding** takes an address; Beaver asks it which kind of TV it is
    (`detect`: no prompt on the TV), or the person says. Beaver doesn't
    look for TVs on the network.
  - **Another address** (`move`) takes the TV's key along, so a new DHCP
    lease needs no pairing. The key only moves to a local IP address or a
    `.local` name: an agent may ask for the move, an LG TV's key goes to
    whatever answers, and any other name may lead out of the network.
    **Forget** deletes the key and the record.
  - **Only the selected TV gets a key.** A press goes to the address and
    kind the window shows, with that address's own key; every TV has its
    own, so one that took over the address doesn't know it and refuses.
    The person's choice in the window and an agent's `host` never affect
    each other. A name is unique, and can't be an IP address or another
    TV's address: a name always means one TV.
  - **Quick presses queue.** D101 dropped a click while another was on its
    way. Fine for a strip; as the only remote, three quick ▼ on a TV whose
    key takes 0.7 s (ADB, Android ≤ 11) moved once. Now up to 5 keys wait
    their turn, in both places. They are dropped when one fails or an
    agent's sequence holds the TV. A held arrow repeats every 200 ms and
    never queues, so it stops when the finger does.
  - **Typing is live.** The TV's field follows the Mac's: after each change
    only the difference goes out (erase the end, add the rest), one step at
    a time and always towards the newest text, so a slow TV gets whole
    words instead of a backlog of letters. Every driver got `erase`; text
    the field held before stays. Where Beaver can't see the field (a
    Samsung password, or a Samsung TV that reports no keyboard, as the 2018
    one in D104 seems to) or the TV can't erase (Apple TV), it sends the
    whole text instead, which replaces what the field held. Letters pressed
    while the keys have the keyboard type too, then ⌫ erases and Return is
    Enter. Return, or a remote key other than the volume's, ends the text at
    once, before the TV has answered: the next letters are for wherever it
    leads, and a second Return never sends a password into the next field.
    A step the TV didn't confirm is said until the text ends. A refusal (no keyboard open on the TV) is a line under the keys,
    not an error that hides them: the arrows are how to open the keyboard.
    Agents keep `remote_type`, which sends a text at once.
  - The window stays above other windows with its pin, doesn't open at
    launch, and nothing but the person opens it.
  - **Its width can be dragged** (amended 2026-12-28), from 380 pt, the
    size it had and still opens with, to 760: a TV's name or a line of
    text may not fit. The text takes the extra width (the list's title,
    the line under it, the text field, the hint and problem lines); the
    keys reach their full size a little above 380 and stay centred. What
    is still cut has its text as a tooltip. The height stays the
    content's. The scene is `.windowResizability(.contentSize)` as before,
    and the content says its narrowest and widest. A window sized by its
    content keeps its old height when a new width needs fewer lines, with
    the content and the focus border adrift in the middle, so the view
    says its measured height outright. The width is kept in `UserDefaults`
    (`tvRemoteWidth`) and given back as the scene's default size: the
    system keeps no frame for a window it doesn't restore, and this one
    isn't: it must not open by itself at launch, since opening it asks TVs.
    *Checked* on a stand-in window with the same scene modifiers, not in
    Beaver: widths from 380 to 760 are taken and others are held to them,
    the height follows at each, and the width comes back after closing
    the window and after a new launch. Beaver's own window was drawn off
    screen at 380 and 760. *Not checked:* a drag by hand.
- **Checked on a TV** (2026-12-22): pairing, typing and erasing from the
  window, on an LG 32SQ780S-WY (webOS 7.0). 2026-12-23: typing and ⌫
  from the window on a Samsung QN65S95BAFXZA (Tizen 6.5), with the keys
  of D109 and D110 (see there), and on an Apple TV 4K (tvOS 27.2.1). Not
  from the window: Android TV, an older webOS.
- **Costs if wrong:** the list is per Mac. A key moved to a wrong address
  is shown to whatever answers there: over TLS the certificate rule (D101)
  stops it first; an old LG on plain `ws` and ADB have no such check (ADB
  shows only a signature).
- **Alternatives:** a menu bar popover (closes at the first click
  elsewhere); a tab in the main window (needs the large window open, and
  every tab there shows a session); a tool per list action.
- **Later:** Roku and Vizio drivers; power off and Wake-on-LAN; finding TVs
  on the network. **Not** VIDAA: its remote needs a client certificate and
  private key taken from the vendor's Android app, and this repository and
  its builds are public.

## D106. The Apple TV remote drives a tvOS simulator on this Mac

**Status:** Accepted (2026-12-22). Amends D101 ("a device on this Mac has
no remote") and D104 ("the simulator isn't supported"). D105 is the TV
Remote window; the two ship together.

- **Decision:** the six `remote_*` tools, the remote strip and the TV
  Remote window (D105) drive an app that runs in a tvOS simulator on this
  Mac, through the Apple TV driver (D104). A simulator's address is its **UDID**: `host:
  "<the simulator's UDID>"`, the same string `xcrun simctl` takes. A
  session whose app runs in a tvOS simulator gets that UDID as its `host`
  by itself, so `deviceId` and the strip work with nothing to pass. No new
  tool, no new argument, no new driver.
- **Why:** the team builds tvOS apps and runs them in the simulator, where
  nothing could press a remote key for an agent: the simulator's own
  remote is a window a person clicks. The driver already speaks to a
  simulator (D104 ran against one); what was missing is telling Beaver
  *which* simulator.
- **How:**
  - **Everything about a simulator is read from this Mac's process table**
    (`Simulators`, `Beaver/Transport/Remote/Simulators.swift`), with the
    calls `lsof` and `ps` are made of (`proc_pidinfo`, `proc_pidfdinfo`,
    `sysctl`). Beaver runs no command for it, browses nothing and sends
    nothing to the network. A booted simulator is a `launchd_sim` process
    whose argument is a path inside the device's folder; the folder's name
    is the UDID and its `device.plist` has the name and the runtime. Two
    booted simulators measured 3 ms to list and 22 ms to search.
    *Cost if wrong:* if a later Xcode starts simulators another way,
    Beaver finds none: every session on this Mac reads "runs on this Mac"
    again and a UDID reads "not booted". Nothing is driven by mistake, and
    one function (`Simulators.booted`) is what to fix.
  - **A session is tied to its simulator by its socket, not by what the
    app says.** The app's connection reaches Beaver from a port on this
    Mac. Beaver looks, among the processes started under each simulator's
    `launchd_sim`, for the one that holds the TCP connection from that
    port to Beaver's port; its simulator is the session's. Only a tvOS
    runtime counts. `AppEnvironment.host(of:)` then answers the UDID where
    it answered this Mac's address, so the tools, `beaver_status` and the
    strip need no rule of their own.
    The handshake can't do this: `deviceId` is an installation id, and
    `model` and `deviceName` are the same for two simulators of one type.
    `xcrun simctl list` says which simulators are booted, not which one
    holds a connection.
    *Cost if wrong:* an app that reaches Beaver through another process on
    this Mac (a proxy) isn't tied, see the next point. A wrong tie would
    need two connections to Beaver from the same port number at once,
    which the kernel doesn't hand out.
  - **When it can't be tied, Beaver doesn't guess**, not even with a
    single tvOS simulator booted: other sessions and other people's work
    boot simulators on the same Mac (a second one appeared while this was
    being checked). The session keeps D101's "runs on this Mac", with one
    more sentence: pass the simulator's UDID as `host`. The strip doesn't
    show for it.
    *Cost:* a proxied app needs `host` on every call and has no strip.
  - **The Companion port comes from the simulator's own `rapportd`**, the
    one started by that simulator's `launchd_sim`: the TCP port it listens
    on. Beaver connects to it at `127.0.0.1`. No Bonjour, so no Local
    Network permission and no query on the LAN (a Bonjour browse reaches
    the LAN whatever interface it is given, D104). It must listen on
    exactly one port; anything else is an error that says so.
    *Cost if wrong:* a tvOS runtime whose `rapportd` listens on two ports
    can't be driven until Beaver learns which is the Companion one.
  - **An Apple TV remote at one of this Mac's own addresses is refused**
    (`remote_pair(host: "127.0.0.1", driver: "appletv")`). D104's Bonjour
    lookup finds a simulator there, the first that answers, and would put
    a pairing code on a simulator that may belong to other work. The error
    says to pass the UDID.
    *Cost:* none known: a real Apple TV can't be reached through a tunnel
    on this Mac anyway (its port comes from Bonjour, by its own address).
  - **Which driver.** A `host` that is a UDID is the Apple TV driver's
    (`RemoteDriver.drivesSimulators`), decided from the host alone, before
    the session's platform, a stored credential or any probing. No other
    driver is ever pointed at a UDID (it would look it up in DNS), and
    naming another one (`driver: "lg"`) is refused.
  - **Pairing is D104's, per simulator.** Two calls and a 4-digit code, on
    the simulator's screen. A person reads it in the Simulator window; an
    agent takes `xcrun simctl io <udid> screenshot <file>` and reads the
    picture, and `remote_pair`'s result says so. The credential is kept in
    the Keychain under the UDID. `xcrun simctl erase` makes the simulator
    forget Beaver: the next call answers `notPaired`, as for a TV.
    *Cost:* a deleted simulator's credential stays in the Keychain and
    on the list as not booted, until someone forgets it (D105).
  - **On the list of TVs (D105) a simulator is one more TV**, by its UDID:
    a paired one is there by itself, it takes a name (`host: "Sim"` then
    means that simulator), and **Forget** deletes its key. Its kind is
    always the Apple TV's: saving it as another kind is refused, and
    nothing is probed. **Change Address…** to or from a UDID is refused:
    a UDID never changes, and a simulator's key is for that simulator. A
    UDID is no TV's name either, whether that simulator is on the list or
    not: a name would then take `host: "<UDID>"` away from the simulator.
  - **What a simulator's remote can't do names `simctl` instead.** No
    screenshot (`xcrun simctl io <udid> screenshot`), no close (`xcrun
    simctl terminate <udid> <bundle id>`), and no app list: the simulator
    refuses it (error -6714), which Beaver reports as `unsupported` with
    `xcrun simctl listapps <udid>`, so `remote_status(apps: true)` still
    returns the status. Keys, text and a launch work as on a TV.
- **Checked** (2026-12-22) on a tvOS 27.0 and a tvOS 18.2 simulator created
  for it and deleted afterwards, never one that was already booted, through
  the six tools with the shipped lookup and nothing on the network:
  `remote_status(host: <UDID>)` found the remote in 4 ms; `remote_pair`
  put the code on the screen a second or two after it returned, a
  `simctl` screenshot read it and the second call paired (1.8 s); keys
  moved the focus, text landed in a focused field (and was refused with
  none), a launch opened the app; the app list, a screenshot and closing
  an app answered `unsupported` with their `simctl` command; a simulator
  shut down answered "isn't booted". The tie: a small program started
  inside each simulator (`simctl spawn`) opened a connection to a
  listener on this Mac, and the lookup named that simulator in 5 ms with
  three simulators booted, one of them somebody else's; a connection from
  the Mac itself was tied to none.
- **Not checked:** tvOS 26 (its runtime is installed, the two around it
  behave the same); an app built with quick-brick-xray in the simulator
  and the Log feed's strip in the running app (the tie was checked with a
  program that opens a socket the same way, not through Beaver's own
  server); a simulator driven from the TV Remote window, or by a name
  saved for it (tests only); Xcode's cloned test simulators and SwiftUI
  previews.
- **Alternatives:** asking the app (a `simulatorUDID` in the handshake:
  an SDK release and app rebuilds, and the app's word instead of the
  kernel's); "the only booted tvOS simulator" (wrong as soon as someone
  else boots one); a pseudo address per session (`127.0.0.1` plus the
  session: a remote belongs to an address so it can launch the app before
  the app connects, D101); shelling out to `lsof` and `xcrun simctl list`
  (hundreds of ms a call, output to parse, and D104 refused shelling out);
  Beaver running `simctl` itself for the screenshot, the close and the app
  list (a second way to reach the device with its own failures; an agent
  on a Mac with a simulator has a shell, and the error hands it the
  command).

## D107. A second Android TV remote: the Android TV Remote service, for a TV with no ADB

**Status:** Accepted (2026-12-23). Adds to D104: the ADB driver stays.
Built on D104–D106 against a fake TV, then checked on one TV (below).

- **Decision:** a fifth driver, `googletv` ("Google TV"), speaks the
  Android TV Remote protocol v2, the one the Google TV phone app uses: TLS
  on ports 6467 (pairing) and 6466 (commands). Nothing has to be turned on
  at the TV: no developer options, no debugging. It presses keys, types,
  launches an app by a link the app handles (by package name only where
  the Play Store still does that), and says which app is in front. It has no screenshot, no app list and no close: those answer
  `unsupported` and name the ADB driver. The ADB driver (`androidtv`)
  stays for what only it has, and for Fire TV, which most likely has no
  such service.
- **Why:** a Google TV may offer only Android 11's "Wireless debugging",
  which the ADB driver doesn't speak (D104), while its ports 6466 and 6467
  are open. A tester's own TV usually has no debugging on at all.
- **How:**
  - **Ported from tronikos/androidtvremote2 0.3.3** (Apache-2.0:
    `pairing.py`, `remote.py`, `polo.proto`, `remotemessage.proto`), as the
    Apple TV driver is from pyatv. Its code was read, not run. Messages are
    protobuf with a length in front; the dozen Beaver needs are written and
    read by hand (`Beaver/Transport/Remote/GoogleTV/`), like OPACK and
    TLV8. No new dependency.
  - **Beaver's certificate is the credential.** For each TV Beaver makes
    an RSA-2048 key and a self-signed certificate over it, and keeps both
    in the TV's credential (the Keychain item of D101); Forget deletes
    them. The certificate has the shape of the reference's, which TVs
    take: X.509 v3, the name "Beaver", CA with path length 0, the name as
    a SAN. Its dates are fixed (2020 to 2049), not "from now", so a TV
    whose clock is off takes it too.
  - **The identity is made in memory.** Network.framework wants a
    `SecIdentity`, and macOS has no public call that makes one from a key
    and a certificate outside a keychain. Beaver wraps the two in a
    PKCS#12 it writes itself and imports that with
    `kSecImportToMemoryOnly`: no keychain item, no prompt, no private API
    (`ClientIdentity`). What the import takes was found by trying: the key
    3DES-encrypted (a plain one is ignored without an error), a SHA-1 MAC,
    a passphrase, and the same `localKeyID` on both bags. The container
    never leaves the process, so its passphrase and old ciphers protect
    nothing and needn't.
    *Cost if wrong:* a later macOS that stops importing this shape breaks
    pairing and every command of this driver, with an error that says so;
    `ClientIdentityTests` fails on that macOS first.
  - **Pairing is two calls and a code, as on an Apple TV**, but the code
    is 6 characters, 0–9 and A–F. The first call makes the TV show it; the
    second brings it. What Beaver sends then is SHA-256 over its own key,
    the TV's key and the code's last four characters, and the code's first
    two are that hash's first byte. So Beaver checks a typed code before it
    sends anything: a mistyped one is refused on this Mac
    (`codeMistyped`), the TV keeps showing its code and the person types
    it again. A code the TV refuses ends the pairing (`wrongCode`). The
    same hash is why a TV someone stands in for can't be paired: its key
    is in it.
  - **The TV's certificate is pinned from the pairing connection** (D101's
    rule), and checked on every command connection before anything is
    sent.
    *Cost if wrong:* if a TV shows another certificate on 6466 than on
    6467, every command fails with "a different certificate" right after
    pairing. The fix is to pin on the first command connection instead.
  - **A command connection is ready when the TV says so**, not when TLS
    is up: with TLS 1.3 a client the server doesn't accept still gets a
    finished handshake, and the refusal comes after it (seen against a
    local server). Beaver answers the TV's `remote_configure` and
    `remote_set_active`, waits for `remote_start`, and answers the TV's
    pings (about every 5 s; a TV drops a remote after three unanswered). A
    TV that closes before its first message no longer knows Beaver's
    certificate: `notPaired`. A TV silent for 16 s (the reference's
    figure) is let go, and the next call connects again. A stored
    credential that can't be read is removed; one the TV turns away stays
    until a new pairing replaces it.
  - **Keys** are Android's keycodes, the ADB driver's table. The TV
    answers nothing per key.
  - **Text is inserted at the cursor** through the TV's remote keyboard
    (`remote_ime_batch_edit`), with the counters the TV sent for the
    focused field. The TV answers nothing to the insert itself, but may
    tell what its field holds afterwards (the field named anew, or an
    edit's `text_field_status`). After the text it gets `settle` to do
    so: a field that shows the text is `confirmedByTV: true` and "Typed";
    a field that holds something else is `unconfirmed`; a TV that says
    nothing is `confirmedByTV: false` and "Sent … the TV didn't confirm",
    which names the usual cause, another remote (a phone) connected to
    the same TV holding its keyboard. What the field holds stays in the
    session's memory for this comparison and goes nowhere else (D101:
    typed text is never recorded).
    *A remote app open on a phone* (a SHIELD, 2026-12-28): while NVIDIA's
    SHIELD TV app is open on a phone it owns the TV's keyboard and the
    TV's reports. Beaver's keys and launches go on working, its text goes
    nowhere, and the foreground app Beaver knows is stale, so
    `foreground` and a launch's `confirmed` may name an app that is no
    longer in front. A new connection doesn't help; closing the phone app
    heals it at once on the same connection.
    *The window says it too.* It used to drop the answer, and a person
    typed into nothing. A text the TV didn't confirm puts "The TV didn't
    confirm the text. A remote app open on a phone may hold the TV's
    keyboard: close it there." in the window's and the strip's problem
    line (`RemoteStrip.textNotConfirmed`), until the TV confirms a text or
    the text ends. A kind that never says (every other one) shows nothing.
    A confirmed letter takes the line away even when earlier ones were
    lost: the Mac's field may then show more than the TV's. When the TV
    named no field on this connection the window shows the general
    "didn't confirm" line instead, with no word of the phone.
    *Cost:* a Google TV app whose field never reports its text would show
    the line the whole time the person types there; none was met.
    *Cost:* a field that shows dots, cuts or changes its text reads as
    one that doesn't hold it.
    When the TV has named no text field on this connection the call says
    `unconfirmed`. Backspace and `replace` are keys, as with ADB: DEL, and
    MOVE_END then DEL once per character the TV says the field holds (200
    when it described no field, or anything was sent since it said; none
    for a field it described with no text, which is taken to be empty: a
    SHIELD tells the text of a field that holds any). Enter is the Enter
    key. MOVE_END doesn't move the cursor everywhere: in the Play Store's
    search on a SHIELD, `replace` with the cursor not at the end (after
    LEFT) left what was right of it, the "n" of "beaver seven"; Beaver
    answered "wholly or in part", which is right (2026-12-28).
  - **Text waits for the keys before it.** A TV takes a text at once and
    keys one by one. On a SHIELD, 200 backspaces followed 0.3 s later by
    the text left the field empty, three times out of three: the rest of
    the backspaces deleted what had just gone in, and once the TV had
    even told that the field held it. So the session keeps the time the
    TV needs for the keys sent so far, 15 ms each (`Setup.keyTime`, a
    guess: that SHIELD was through 200 in under 2 s), and no text goes
    out before it, in the same call or the next. A `replace` into a field
    of unknown contents takes about 4 s for that.
    A call cancelled during that wait sends no text (it would be
    deleted) and reads `unconfirmed`. After a `replace` the field must
    hold the text and nothing else to be confirmed, so a field taken to
    be empty that wasn't shows as `unconfirmed`, not as typed.
    *Cost if wrong:* a slower TV still loses the text, and says so only
    if it tells of its field (`unconfirmed`). *Cost:* a field the TV
    says holds 1000 characters takes 15 s to replace, and the TV is busy
    for other calls meanwhile.
  - **The TV gets 300 ms to say what follows** (`Setup.settle`, a guess):
    after it is ready, to name the app in front and the focused field,
    before the first text or foreground-app read on a connection (a read
    of the app returns as soon as the app is named; a text waits for the
    field, since the two may come apart); after
    the clearing keys, to send the field's new counters; after a text, to
    show that it had closed the connection. A `replace` with text takes
    about 0.6 s plus the keys' time.
    *Cost if wrong:* a slower TV reads "no app yet" or `unconfirmed` on
    the first call of a connection; the second call is right.
  - **The foreground app** is what the TV last named, if it reads as a
    package name. Anything else the TV puts there is dropped.
  - **Beaver asks for the keyboard feature**, because typing and the
    foreground app need it. The reference warns that some TVs then show
    "Use keyboard on mobile device screen" in place of their own keyboard
    while a remote is connected. Beaver's connection stays up for 5
    minutes after the last call (D101).
  - **Launch** sends `market://launch?id=<package>`, or a link as given
    (anything with a scheme). The TV answers nothing; a package that isn't
    installed opens its store page. So Beaver watches which app the TV
    names in front for 4 s (`Setup.launchWatch`) and says what it saw
    (`LaunchSeen`: `confirmed`, `foreground`): for a package, that app in
    front; for a link, any other app than before. "Launched" is said only
    then, and only for a change Beaver saw: an app that was in front
    already, or a TV that had named no app before, reads "it is in front,
    and may have been already" (`confirmed` true, since it is in front).
    Otherwise the result is "Sent the launch … but <app> is still
    in front", not an error, and says why and what works: the Play Store
    no longer opens many apps by package, so launch a link the app
    handles (a Zapp app's own scheme, from `scheme_build`) or pair the TV
    as `androidtv`, whose launch by package works.
    *Cost:* a link that the app already in front takes reads as not
    confirmed, and that call takes the whole 4 s.
    A connection that ends during the watch isn't the end of it: on a
    SHIELD a launch by package came back as a bare "didn't confirm",
    which by the code can only be the connection ending in those 4 s.
    Beaver connects again once and goes on watching there for the time
    that is left; an answer that still isn't confirmed says first that
    the connection ended and the launch may not have reached the TV (a
    connection that was dead already takes the write all the same). No
    new connection, or one that ends too: `unconfirmed`. An app that the
    new connection hasn't named yet is no change.
  - **Which of the two Android drivers:**
    - *Both answer at an address* (a TV with Network debugging on): ADB,
      which does more. `driver: "googletv"` chooses this one. A driver
      names the ones it yields to (`RemoteDriver.yieldsTo`).
    - *A live Android TV app's session:* its platform fits both. The TV's
      stored credential or saved kind decides, if it is one of the two;
      otherwise the one that answers there (a probe of these two only,
      ADB first), and ADB when neither does, so the error says what to
      turn on. The tools, the strip and the window ask the same way
      (`TVRemotes.driver(forSession:at:)`), and share one answer: it is
      remembered for 30 s, or until that TV is paired, saved or
      forgotten.
      *Cost:* a TV whose debugging was just turned on, or that was asleep
      when asked, reads as the other kind for up to 30 s; `driver` names
      the kind at once. And D101's and D105's "showing the strip or the
      window touches no network" now has this one probe as its exception.
      It never prompts and shows nothing on the TV.
    - *The strip, once shown,* follows only what is stored: when the TV
      is paired the other way (in the window, by an agent) it becomes
      that kind's strip. It doesn't probe again: a probe while the TV
      shows a code could disturb that pairing. A TV that is forgotten
      keeps its strip's kind until the strip is shown anew.
    - *An address that holds another kind's key* (DHCP moved the TVs) is
      not driven as that kind for an Android TV app's session: the two
      Android kinds are asked instead.
    - *One credential per address* (D101). Pairing a TV the other way
      replaces it, and going back means pairing again: ADB shows "Allow
      USB debugging?" for a new key, this driver a new code. Nobody is
      left to find that out afterwards: `remote_pair` names the pairing
      it replaced (`replaced`) and what went with it, and for a code
      already in the first call (`willReplace`: without the code the first
      pairing stays); in the window **Pair…** asks first, naming what is
      lost (`RemoteDriver.lost(to:)`: the capabilities the other kind
      lacks, a real key hold, and each kind's `extras`). Adding a TV as
      another kind in **Add TV…** changes its record and keeps the key;
      only a pairing that succeeds replaces it.
      *Cost:* a tester who wants screenshots (ADB) and a quick check of
      this driver on one TV pairs twice.
    - *A pairing waiting for its code ends* if the TV is driven through
      the other kind meanwhile (a key or a status read over ADB): Beaver
      keeps one connection per address. Nothing prevents it; `MCP.md` and
      the result that shows the code tell agents to send that TV nothing
      else until the code is in, and one more `remote_pair` gets past it.
- **Checked on a TV** (2026-12-23, build 2f88794, an NVIDIA "SHIELD
  Android TV" with FLauncher as its home, no developer mode): pairing by
  the 6-character code worked the first time, so the certificate's shape
  is taken. The foreground app is read. RIGHT, BACK, HOME, VOLUMEUP and
  VOLUMEDOWN: seen. OK held 1.2 s opened the launcher's app menu. PAUSE,
  PLAY, FASTFORWARD and REWIND in a playing video: seen. Text added,
  replaced and cleared; typing and ⌫ from the window. Power off put it
  to sleep; asleep it still answers ping, port 6466 and `remote_status`,
  and HOME alone woke it. `INPUT` wasn't pressed. Two things were wrong,
  and both are answered above since (the launch watch, `confirmedByTV`):
  - *A launch by package did nothing, and Beaver said "Launched".*
    `market://launch?id=<package>` of an installed app (it had been read
    as the foreground app a moment before) opened nothing, and neither
    did `intent:#Intent;…;end` or `android-app://<package>`.
    `market://details?id=…` opened the Play Store in 2 s, so the message
    itself arrives. Home Assistant's page for its `androidtv_remote`
    names the cause: a Play Store change keeps launching by application
    ID from working for many apps, and it advises the app's own link.
  - *"Typed" while the field stayed empty.* With a phone remote
    connected to the same TV, the first `remote_type(replace: true)` came
    back unconfirmed and the next said it typed 10 characters into a
    field that stayed empty; later ones were right.
- **Only a TV can tell:** how long
  the code stays up; whether 6466 and 6467 show one certificate; what a TV
  that forgot Beaver does on 6466; whether the TV names the focused field,
  and its text, to a remote that connects after the field got focus;
  whether DEL keys reach a field while the remote keyboard has it (a
  SHIELD's do, and an insert right after them is deleted by the rest:
  "Text waits for the keys" above); how long another TV needs for a key;
  the "keyboard on mobile
  device" notice; whether the foreground app is told on connect or only
  when it changes; a TV with Google TV's own home; `INPUT`; whether a TV
  tells of its field after an insert at all (so that `confirmedByTV: true`
  ever comes), and what a password field tells; whether `KEYCODE_WAKEUP`
  wakes it (D111).
- **Alternatives:** Home Assistant's integration or the Python library
  beside Beaver (a second runtime to install and keep; Beaver's own Swift
  drivers stay); a protobuf library (a dependency for a dozen small
  messages); `SecIdentityCreate` (three lines, private API in a notarized
  app); the key in a keychain (a keychain item per TV and, for a build
  signed differently, a prompt); ADB's Wireless debugging (developer
  options, and its own pairing each time the TV forgets); one certificate
  for every TV (Forget would leave Beaver able to reconnect).
- **Later**, with Roku and Vizio (D105):
  - *Exact volume.* Samsung: UPnP RenderingControl on port 9197, no
    authentication (`GetVolume`, `SetVolume`, `GetMute`, `SetMute`). LG has
    its own call. A Google TV reports level, maximum and mute to this
    driver already.
  - *Power on* is D111, turning off D108.
  - *Both pairings of one Android TV at once*, and the kind picked per
    action (ADB for a screenshot or a launch by package, this driver for a
    real key hold and any text). Today an address holds one credential
    (D101, D104).
  - **Not taken:** TVShot, a screenshot app for Samsung from
    getuliobr/samsung-tv-remote: it is installed on the TV, uses private
    Samsung libraries and serves the screen to anyone on the network.

## D108. The TV remote turns a TV off and switches its input

**Status:** Accepted (2026-12-23). Adds to D101, D104, D105 and D107.
Checked against the fake TVs, and on one Samsung TV (below). Turning a TV
on came next: D111.

- **Decision:** two things a remote has and Beaver's lacked.
  - **Input** is one more key, `INPUT`: the next source. `remote_press`
    takes it like any key, and the TV Remote window has a button for it.
    LG, Samsung and both Android kinds have it; an Apple TV has no inputs.
  - **Power** turns the TV off, and only off. It is not a key: agents get
    a tool of its own, `remote_power(action: "off")`, and the window a
    **Power Off** button that asks first. Every kind has it.
    *Since 2026-12-28* it is one button with Power On, and its title
    follows the TV's state (D111).
- **Why:** the team's old remote page had both, and they are what the
  window lacked beside more kinds of TV. Off only, for now: testers often
  drive the office TVs from home, and a TV that is off may not come back.
  Turning one on needs Wake-on-LAN and the TV's MAC address, which nothing
  has saved (D107, Later).
- **How:**
  - **Input, per kind.**
    - *LG* has no such button on its key socket. Beaver asks for the
      inputs (`ssap://tv/getExternalInputList`), finds the one in front
      (an input is an app: its `appId` is the foreground app's), and
      switches to the one after it (`ssap://tv/switchInput`), among those
      the TV marks connected, or all of them when it marks none. With
      another app in front, or an input the TV doesn't mark connected, it
      is the first one. With one input and that one in front, or a TV
      that lists none, nothing is sent and the call says so.
    - *Samsung* `KEY_SOURCE`; *Android*, both kinds, `KEYCODE_TV_INPUT`
      (178). The TV decides what that does: a source list, or the next
      source. A box or stick with no inputs may do nothing.
    *Cost:* after `INPUT` the app is no longer on screen, and the keys
    that follow in a sequence go to whatever is. On LG the app keeps
    running and stays connected until the TV suspends it.
  - **Power off, per kind.** Each sends what can only turn the TV off, or
    looks first.
    - *LG* `ssap://system/turnOff`, after asking the TV's power state
      (`…tvpower/power/getPowerState`): a TV in standby with Quick Start+
      still answers its remote, and `turnOff` can turn such a TV on (the
      two public webOS clients, bscpylgtv and aiowebostv, look first for
      that reason). In `Power Off`, `Suspend` and `Active Standby` nothing
      is sent. A TV that doesn't answer the question in time is sent
      nothing either, and the call says to try again: the one in standby
      may be the one that is slow. The manifest has had
      `READ_POWER_STATE` since D101.
      *Cost if wrong:* an older webOS that names no state, or refuses the
      question, is taken to be on, since its remote answers.
    - *Samsung* has only `KEY_POWER`, a toggle. Beaver reads the TV's
      description again right before (`PowerState`): a TV in standby gets
      nothing, and the call says it is off already. A TV that names no
      power state (before 2019 or so) is on if its remote connection is.
      *Cost if wrong:* a Frame TV goes to Art mode on a short power press,
      not off.
    - *Android over ADB* `KEYCODE_SLEEP` (223), which does nothing to a TV
      that is asleep; `KEYCODE_POWER` (26) would wake it.
    - *Google TV* the same key through its remote service. The TV says
      whether it is on; one that says it isn't gets nothing.
      *Cost if wrong:* a TV whose service ignores 223 stays on while the
      call says "sent". The way out is `KEYCODE_POWER` while the TV
      reports it is on, which is what Home Assistant sends.
    - *Apple TV* the Companion HID command Sleep (12), sent as pyatv
      0.18.0's `turn_off` sends it (the button's release alone).
  - **LG TVs paired before need no new pairing.** The manifest Beaver has
    registered with since D101 already asks for `CONTROL_POWER`,
    `READ_INPUT_DEVICE_LIST` and `CONTROL_INPUT_TV`.
    *Cost if wrong:* a TV that wants more answers these two calls with a
    refusal, which the error passes on; pairing again would not help,
    since the manifest is the same.
  - **Agents can't turn a TV off by accident.** `POWER` is not among
    `remote_press`'s keys, so it can't sit in the middle of a sequence;
    asking for it there (`POWER`, `POWEROFF`, `POWER_OFF`) is refused
    with the tool to call. `remote_power`
    is marked destructive, like `sessions_delete`, so a client asks its
    user before the call, and `action: "off"` has to be written out. The
    result says whether Beaver can turn the TV back on (D111) and, when
    an app on that TV is connected, that its session ends.
  - **The window asks, naming the TV:** "Turn off Living room?", with what
    it means: the app on it disconnects, and whether Beaver can turn it
    back on (D111). No keyboard shortcut. The strip in the Log feed has neither button:
    it is for the app on screen (D101).
  - **After the TV is told to turn off, Beaver lets go of it** at once,
    not after the usual 5 minutes: a connection kept open would be the
    first thing to fail. A TV that hangs up or falls silent once it was
    told counts as told: that is what turning off looks like. A refusal
    is still an error.
  - **For 20 s after a power off went out, another isn't sent** to that
    address, whatever the kind (`toldJustNow`): a TV that is still
    turning off says it is on, and a second `KEY_POWER` would turn it
    back on. An agent's retry and a person's click after an agent's call
    are the usual second ones.
    *Cost:* a TV someone turns back on within those 20 s can't be turned
    off from Beaver until they pass; and a TV that takes longer than 20 s
    to say it is off can still be toggled.
  - **`INPUT` with nowhere to go** (an LG with its one input in front) is
    a line in the window, not an error: the other keys go on working.
  - **In the window, Power is not a key in the queue.** It drops the keys
    and text still waiting (they were for a TV that is on), and unlike a
    key it waits up to 5 s for an agent's sequence on that TV, then says
    the TV is busy: the person said yes to it.
- **Checked on a TV** (2026-12-23, Samsung QN65S95BAFXZA, Tizen 6.5, on
  Wi-Fi, build 2f88794): `INPUT` opens the TV's source list. Power off
  turned the TV off: it said `PowerState: standby` 2 s later and stopped
  answering about 18 s after the call, inside the 20 s. A second
  `remote_power` 3 s after the first sent nothing (`toldJustNow`).
  Apple TV 4K (tvOS 27.2.1), the same day: power off put it to sleep,
  and the Samsung it is plugged into went to standby within 3 s
  (HDMI-CEC). So turning an Apple TV off may turn off its TV, and the
  texts say "may": it depends on the TV's settings.
  A SHIELD Android TV, the same day: power off worked through the Google
  TV kind and through ADB (223 both ways), and a second call over ADB
  sent nothing.
  LG 32SQ780S-WY, the same day: `INPUT` went straight to HDMI 1, with no
  list. Power off worked (`getPowerState`, then `turnOff`); the TV still
  answered ping and port 3000 for about 6 s and was gone by 9 s. A
  second call sent nothing.
- **Only a TV can tell:** that an LG paired before the manifest named
  these permissions takes all three calls; which power states an LG
  names; what
  `KEY_SOURCE` does on an older Samsung and key 178 on each Android TV;
  how long an LG, an Android TV and an Apple TV take to turn off and say
  so (the 20 s); that 223 turns off an Android TV other than a SHIELD; whether a
  Samsung TV from 2018 names its power state; what a tvOS simulator does
  with Sleep; whether each TV can be woken
  afterwards by its own remote (it should). By Beaver: D111.
- **Alternatives:** `POWER` as a key (one typo away from ending a test
  run, and no confirmation in the middle of a sequence); a toggle (turns
  on a TV someone just turned off); `confirm: true` as an argument (the
  agent confirms to itself; the destructive mark makes the client ask the
  person); a Power button in the strip; picking an LG input by name (an
  agent that needs one can launch the input's app id with `remote_app`).
- **Later:** choosing an input by name. Turning a TV on is D111.

## D109. A key can be held: the long press

**Status:** Accepted (2026-12-23). Adds to D101, D104, D105 and D107;
moved up from D107's "Later". Checked against the fake TVs, and on one
Samsung TV (below).

- **Decision:** a remote key can be held down for a time, where the TV's
  remote can do that: Samsung, Google TV, Apple TV, and Android over ADB
  in its own way. `remote_press` takes `holdMs` (500 to 5000) with exactly
  one key. In the TV Remote window, keeping the mouse down on a key for
  half a second starts the hold and letting go ends it. A click, and
  every call without `holdMs`, is the short press it always was. An LG TV
  can't hold a key and says so.
- **Why:** apps tell a long press of OK or an arrow from a short one
  (a context menu, seeking, reordering), and until now every driver sent
  short presses only. A held arrow on the Mac's keyboard is a run of short
  presses (D105), which an app sees as several.
- **How:**
  - **One call, `longPress(key, for:)`, that can be cut short.** The driver
    presses, waits and releases (`KeyHold.run`, the one place for it).
    Cancelling the call releases at once, and so does anything else that
    ends it: the press and the release each go out in a task of their
    own, so a cancelled caller still sends them whole. The window's hold
    is this call with the longest time, cancelled when the mouse goes up;
    over ADB, which can't be cut short, the window asks for 1 s instead.
    Down and up as two calls were refused: a caller that never makes the
    second leaves a key down on the TV.
  - **Per kind.**
    - *Samsung:* the key message with `Cmd: "Press"`, then `"Release"`,
      at least 120 ms apart: messages sent back to back get lost there.
    - *Google TV:* `remote_key_inject` with `START_LONG`, then `END_LONG`,
      on one connection. After the release Beaver waits its 300 ms, to
      notice a connection the TV had closed.
    - *Apple TV:* the HID key's down and up were always two messages; the
      hold is the wait between them. The down's answer is read after the
      up: waiting for it would hold the key longer than asked. The keys
      sent as media commands (PLAY, PAUSE, REWIND, FASTFORWARD) have no
      down and up: `unsupported`, and their buttons stay plain clicks.
    - *Android over ADB* has one command and no release. Android 15 and
      newer take the time: `input keyevent --duration <ms>`. Older ones
      take `--longpress`, and the TV picks the length: its own long-press
      time on Android 13 and 14 (about half a second), no time at all on
      12 and older, where the key only carries the long-press mark. The
      result says which it was, never names a time Beaver couldn't set,
      and says that an app which times the press itself may see no long
      press at all there, while the Google TV kind holds the key for
      real. Cancelling can't shorten it: the command is already running.
    - *LG:* its key socket takes whole presses (`type:button`) and nothing
      in the sources Beaver was built from holds one. `unsupported`. It is
      not imitated with repeats: the app would see several short presses.
  - **A key never stays down.** The release is sent when the time is up,
    when the call is cancelled (the mouse went up, the window closed, the
    person chose another TV, an agent's call was cancelled), and when the
    wait fails. The time is kept between 0.5 s and 5 s whoever asks. A
    press the TV refused releases nothing: nothing is down. If the
    connection is gone, or the press may or may not have arrived, there
    is nothing to send the release on, and the call says the key may
    still be down as far as Beaver knows; it doesn't connect again to
    release, since a release on a new connection means nothing.
    *Cost if wrong:* a TV that doesn't release a key when its remote's
    connection drops would hold it until the next key.
  - **The TV is held for the hold.** Another call on the same TV waits its
    turn (up to 5 s, then "busy"), as during a key sequence (D101).
  - **Agents:** `remote_press(keys: ["OK"], holdMs: 1000)`. More than one
    key with `holdMs` is refused before anything is sent. `remote_status`
    lists `hold` among the TV's `capabilities`.
  - **The window:** mouse down for 0.5 s starts the hold, up ends it, 5 s
    is the longest. The strip in the Log feed gets the same, since it
    shares the buttons. The Mac keyboard's held arrow stays a run of
    presses (D105); holding Return is D110.
    - The model owns the timing (`keyDown`, `keyUp`), with nothing about
      a mouse in it. The button's action stays the one sender of a short
      press, and the click that ends a long press is not one more press,
      whichever of the two SwiftUI delivers first.
    - Only a `ButtonStyle` sees the mouse go down, and the system's say
      nothing: the keys' buttons have a style of Beaver's own, drawn to
      look like the system's. Every key has it, also one this TV can't
      hold (an LG TV's, the Apple TV's play keys), and so does Power: a
      pad with two looks side by side reads as broken. On a key that
      can't be held the mouse kept down does nothing more than a click.
    - Letting go before Beaver has reached the TV sends nothing, and a
      note says so, whatever its cut-short connecting ends in (a closed
      socket, a lookup with no answer). A refusal, a lost pairing or
      something that may have gone out is still shown as the error it is.
    - The hold also ends when the TV is unpaired, another TV is chosen,
      the window closes, the button goes away or the mouse goes down on
      another key. A key from the Mac's keyboard meanwhile waits behind
      it.
- **Not checked by hand:** the buttons' own style on screen. Off screen
  it was compared with the system's twice: one render showed the two
  alike, another showed the system's bordered button white beside
  Beaver's grey, which is why every button of the pad now has the one
  style. Also how the half second feels, and VoiceOver on those buttons.
- **Checked on a TV** (2026-12-23, Samsung QN65S95BAFXZA, Tizen 6.5,
  build 2f88794): `remote_press` with OK held 1.2 s opened an app tile's
  menu on the home screen, as a long OK on the TV's own remote does. In
  the window, Return held and the mouse held on OK did the same.
  FASTFORWARD held 3 s kept seeking and stopped on release. On an Apple
  TV 4K (tvOS 27.2.1), OK held 1.2 s opened the icon's menu. On a SHIELD
  (Android 11), OK held 1.2 s through the Google TV kind opened the
  launcher's menu for a tile; through ADB the same tile did nothing:
  `input keyevent --longpress` releases at once, so an app that times
  the press itself (FLauncher) sees no long press at all. The result and
  `MCP.md` say so, and that the Google TV kind holds for real. An LG
  32SQ780S-WY refused a hold with the words written for it.
- **Only a TV can tell:** that every other TV's app sees one long press
  and not two events; what a Samsung TV does with a `Press` that gets no
  `Release` when the connection drops; whether `START_LONG` repeats the
  key on the TV while it is down; what `--longpress` feels like on each
  Android version; that an Apple TV's long arrows act as on its own
  remote.
- **Alternatives:** `down` and `up` as tools (a key left down by a caller
  that stops); repeating short presses on LG (wrong events in the app);
  a fixed "long" with no time (apps differ in what they call long).
- **Later:** a hold in the middle of a sequence; holding two keys.

## D110. The TV Remote window is driven from the Mac's keyboard

**Status:** Accepted (2026-12-23). Adds to D105; uses D108's `INPUT` and
D109's hold. The key table and the Return timing are tested; the window
itself was not run (see "Not checked").

- **Decision:** while the TV Remote window is in front, the keys of the
  pad a person reaches for have a Mac key: all but Power, Exit, Stop, the
  channels, the digits and the colors. What D105 gave
  stays: arrows (a held one repeats), Return = OK, Esc or ⌫ = Back, and
  letters type on the TV. New:

  | TV key | Mac key |
  |---|---|
  | Home | ⇧⌘H (as in Apple's Simulator) |
  | Menu | ⇧⌘M |
  | Info | ⌘I |
  | Input | ⇧⌘I |
  | Volume up, down | ⌘↑, ⌘↓ |
  | Mute | ⌥⌘↓ (as in Music) |
  | Rewind, fast forward | ⌘←, ⌘→ |
  | Play | Space, while no text is being typed |
  | Pause | ⇧Space, the same |
  | Long OK | hold Return for half a second, where the remote can hold (D109) |

- **Why:** a person driving a TV from the Mac had to go back to the mouse
  for Home, the volume and the play keys.
- **How:**
  - **Only in the TV Remote window.** The shortcuts belong to its buttons,
    so they exist while that window is the key window and nowhere else:
    not in the main window, and not in the Log feed's strip, whose buttons
    get none. Plain letters stay text for the TV, so the new keys carry ⌘,
    except Space.
  - **None of them is taken.** Beaver uses ⌘F, ⌘G, ⇧⌘G, ⌘K, ⌘R, ⌘1–9,
    ⇧⌘C, ⌥⌘R, ⌥⌘F, ⌥⌘P, ⌥⌘N, ⌥⌘← and ⌥⌘→; macOS ⌘H, ⌘M, ⌘W, ⌘Q and
    the Edit menu's. A test holds the table against that list.
  - **A key the TV's remote lacks does nothing**: its button isn't shown
    (D104), and the shortcut goes with the button.
  - **While the window's text field has the focus** the shortcuts work,
    except those macOS uses inside a text: ⌘ with an arrow moves the
    cursor there, and Space is a space. AppKit offers a key to the
    window's buttons before the focused field gets it, so a button's
    shortcut would win: Beaver takes ⌘←, ⌘→, ⌘↑ and ⌘↓ off their buttons
    for as long as the field has the focus. ⇧⌘H, ⇧⌘M, ⌘I, ⇧⌘I and ⌥⌘↓
    stay on. The rule is in the table the tests cover.
  - **Space is Play only when no text is being typed.** Once a text has
    begun, a space belongs to it (D105: a space alone starts no text, so
    until then it was a key with no use).
  - **Return, where the remote can hold a key.** OK goes out when Return
    is let go, not when it goes down: Beaver has to know whether it will
    be a long press. Held for half a second, it becomes D109's hold, and
    letting go ends it (5 s at most; over ADB the TV gets one second or a
    length of its own, D109). The Log feed's strip gets the same Return,
    since it shares the handler and has D109's mouse hold; it gets none
    of the other new keys. If the window stops being in front
    while Return is down, a hold that has begun is ended and a press that
    hasn't is dropped. Where the remote can't hold (LG), and while text
    is being typed (Return is the TV keyboard's Enter), Return acts on the
    way down, as before.
    *Cost:* on those remotes a short OK is later by the length of the
    key press, some tens of milliseconds.
    - *Another key, text, or the mouse going down on a key, before
      Return is up:* OK goes out at that moment, first (or Return's long
      press ends). Otherwise ↓ would reach the TV before the OK it
      followed.
    - *Known limit:* macOS delivers no key-up while ⌘ is down. Return let
      go with ⌘ held is missed: its long press runs until another key, a
      change of focus or the 5 s.
  - **A held shortcut fires once**, except the volume, which repeats at
    the held arrow's pace. SwiftUI presses a button again for every
    repeat of its shortcut: ten Homes from one long ⇧⌘H are nobody's
    wish.
  - **In the text field, ⌘↑ and ⌘↓ no longer go to the TV as Up and
    Down** (plain ↑ and ↓ still do, D105): they move the cursor.
  - **A person can find them:** an ⓘ button in the window's top row,
    next to the pin, opens the list of keys for the selected TV, in three
    groups (moving, playback and volume, the rest), with only what that
    TV's remote has. It says that ⌘ with arrows edits the text while the
    text field has the focus, and that Power has no key on purpose. While
    it is open its Esc closes it and doesn't reach the TV as Back. Each
    button's tooltip names its key too, and the line under the pad keeps
    the basics and points at ⓘ.
  - **One table** (`RemoteStrip`, pure) gives the buttons their
    shortcuts, the tooltips their text and the ⓘ list its rows, so the
    three can't drift apart, and one test covers them.
  - **Agents need nothing new:** `remote_press` has every one of these
    keys.
- **Checked by hand** (2026-12-23, build 2f88794, the window driving a
  Samsung QN65S95BAFXZA): typing and ⌫, the arrows, ⇧⌘H, Return held,
  ⌘↑ and ⌘↓ held, and the ⓘ list.
- **Not checked:** the rest of the window's keys under a hand. The table
  and the Return timing are tested without a window. The view was run
  off screen once, in a test process of its own with key events handed
  to its window (never posted to the system): every shortcut, Space,
  Return's key-up and the ⓘ list's Esc behaved as written here; that
  check isn't kept, since the package's tests can't build the views.
  Only a hand at the window can tell:
  - each ⌘ shortcut but ⇧⌘H, ⌘↑ and ⌘↓ presses its button with the pad
    in focus, and none does anything in the main window;
  - with the text field in focus, ⌘ with an arrow moves the cursor and
    the TV gets nothing, while ⇧⌘H, ⇧⌘M, ⌘I, ⇧⌘I and ⌥⌘↓ still work;
  - Space and ⇧Space are Play and Pause before a text begins, and a
    space inside a text is a space;
  - a Return held while another window comes to the front doesn't stay
    down;
  - macOS takes none of them first (⌥⌘↓ is the one to watch, and ⇧⌘M,
    which is also Terminal's "Open man Page" service for a selected
    text);
  - after Return in the text field the keyboard is back on the pad (⌘←
    rewinds), and after the ⓘ list closes too, without a click;
  - the tooltips and the line under the pad read right.
- **Alternatives:** plain letters (taken by typing); F-keys (the Mac's
  own media keys go to Music, and F-keys need Fn on most keyboards);
  shortcuts in the app's menu (they would work in every window, and send
  keys to a TV from the Log feed); a mode key that turns letters into
  remote keys (one more thing to be in the wrong state of).
- **Later:** digits and colors.

## D111. The TV remote turns a TV on

**Status:** Accepted (2026-12-23). Adds to D105 and D108. Wake-on-LAN was
seen on one Samsung TV and one LG TV, sent by hand before this was built;
Beaver's own code is checked against the fake TVs only, and what it sends
to an Apple TV and an Android TV comes from protocol knowledge.

- **Decision:** `remote_power(action: "on")` and **Power On** in the TV
  Remote window turn on a TV on Beaver's list. Beaver sends every wake it
  has for that TV, waits up to 30 s for the TV to say it is on, and says
  what it saw. The window shows whether the selected TV is on.
- **Why:** D108 turned TVs off and left them off: testers drive the
  office TVs from home, and a TV that is off was the end of the session.
  And nobody at home can see the TV: the window has to say whether it is
  on before a key is sent to it.
- **How:**
  - **Magic packets (Wake-on-LAN), for any kind, when Beaver knows the
    TV's MAC address.** Six `FF` bytes and the MAC sixteen times, UDP
    port 9, to the broadcast address of the TV's subnet, to
    `255.255.255.255` and to the TV's own address: three times at once,
    and again before each of the first two times Beaver asks the TV
    whether it is on.
  - **The MAC is learned, not asked for.** `SavedTV` keeps it (optional;
    a list saved before loads without). Whenever Beaver has just reached
    a TV on its list, it reads the Mac's ARP cache for that address (the
    kernel's table, no `arp` process; at most once a minute per TV). So a
    TV paired before gets its MAC the first time it is used, with no new
    pairing, and a TV on a cable gets the MAC of the port it uses (a TV
    names its Wi-Fi MAC in its description either way). The MAC is in no
    tool result, journal line or log.
    *Only on the Mac's own network:* the address must be IPv4 and inside
    one of the Mac's subnets. Beyond a router the ARP cache has no entry
    for the TV, and a magic packet wouldn't get there.
  - **The kind's own command, where a TV answers while it is off:**
    - *Apple TV:* the Companion HID command Wake (13), as pyatv's
      `turn_on`.
    - *Android over ADB:* `KEYCODE_WAKEUP` (224), which does nothing to a
      TV that is on. Never `KEYCODE_POWER` (26), a toggle.
    - *Google TV:* the same `KEYCODE_WAKEUP` through its remote service.
      Not `KEYCODE_POWER`, which the Google TV phone app and Home
      Assistant send: it is a toggle, and a TV that is starting and still
      says it is off would turn off again at a second Power On.
      `KEYCODE_SLEEP` turns a TV off through this service, and HOME alone
      woke a SHIELD through it, so a wake key is taken there.
    - *Samsung, LG:* none. `KEY_POWER` is a toggle and is never sent to
      turn a TV on; an LG has no such call.
    No kind's own command is a toggle.
  - **A TV that says it is on gets nothing** (`alreadyOn`). What each
    kind says: Samsung `PowerState` in its description (no pairing
    needed), LG its power state, Google TV `remote_start`, Android
    `mWakefulness`, Apple TV its attention state. A TV that answers and
    doesn't say gets its own command, and the result says "sent". A
    Samsung needs no pairing to be asked or turned on; an LG that isn't
    paired can't be asked, so it gets the packets and the result is
    "sent".
  - **Then Beaver waits, up to 30 s,** asking every 2 s, and answers
    `on` with the seconds it took, or `noAnswerYet` with the setting to
    check on that kind of TV. The packets go out before the first two
    questions again. A TV that answers "off" gets its own command again,
    after each of the first four such answers: an Apple TV HD (tvOS
    26.6.1) that had just been turned off dropped the first Wake and came
    on at the second (2026-12-28, by hand; that it was still going to
    sleep is a reading, not proven, and four is a guess). Not once it said
    on, and not a TV that doesn't say. Only in the first half of the wait,
    and a wake the TV leaves unanswered is the last one: an Apple TV or an
    ADB TV keeps Beaver waiting 10 s for such an answer, and the call must
    still end by its 30 s.
  - **No way to turn it on is an error that says what to do:** no MAC yet
    (Beaver learns it the next time it reaches the TV while it is on:
    turn it on by its remote once), or the TV isn't on this Mac's
    network. The second is said whether or not a MAC is stored: a MAC is
    only ever learned for an IPv4 address on one of the Mac's subnets, so
    a TV saved by host name, or reached across a router or a VPN, would
    be promised something that never comes. The MAC is taken when the TV
    itself said on or off, not when a port merely took a connection: at
    a TV's old address that may be another device.
  - **A TV on the list that was never seen on** (paired before this
    decision, and off) has no MAC kept. The Mac's ARP table often still
    has one for its address, so Power On reads it then and there and
    sends the packets to it; it is kept only once the TV itself answers.
    Only for a TV on the list or paired: an address alone never makes
    Beaver wake a device. `canTurnOn` counts it. The table is read before
    the TV is asked whether it is on: a connection to an address that
    answers no more can cost the table its entry. (An agent that saves an
    address as a TV and then turns it on wakes whatever the table has
    there: two explicit calls, and a wake-up is all it is.)
  - **"On" is the TV's word.** `isOn` is nil when the TV answers and
    doesn't say: an LG that refuses `getPowerState` (the unsigned
    manifest may not carry the permission, D101) or names no state, a
    Samsung from before 2019 that names no `PowerState`. Power off takes
    nil for on, as D108 did. Power on doesn't: such a TV gets the packets
    and the result is "sent", not "says it is on already", and
    `remote_status` reads `power: "unknown"`. The window shows On for
    one that answers.
  - **The 20 s after a power off (D108) are about toggles; an explicit
    "on" works inside them.** It never sends a toggle. A TV told to turn
    off a moment ago that still says it
    is on is asked again 3 s later before Beaver believes it. Once a TV
    was seen on, the 20 s are over: the next power off goes out.
  - **In the window: one power button, and its title is the state**
    (2026-12-28; before, a Power key that turned off, and a separate Turn
    On beside the indicator: two buttons for one thing). **Power Off**
    while the TV says On, or was asked and can't say; it asks first
    (D108). **Power On** while the indicator says Off or No answer. No
    confirmation: turning a TV on loses nothing. Before the TV's first
    answer it reads **Power** and is disabled: either title would be a
    guess. It is disabled too while a power on runs, for the 3 s after a
    power off, and, as **Power Off**, where Beaver has nothing to turn
    the TV on with (`canTurnOn`): its tooltip says to use the TV's own
    remote. A click does what its title said, whatever Beaver has learned
    since; the registry still asks the TV first, and sends nothing to one
    that is already there.
  - **Power On is in the ⋯ menu as well.** The power button is disabled
    with the rest of the keys while the TV isn't paired or a key failed.
    The menu's works for a TV that isn't paired or can't be reached,
    since that is what a TV that is off looks like. While Beaver
    waits the window says "Turning on…" with Cancel and sends no keys;
    what waited for the TV is dropped.
  - **The indicator:** in the line under the TV list, a dot and a word,
    so it doesn't rest on color: green **On** and gray **Off** when the
    TV itself said so (or Beaver's own power off just went out), gray
    **No answer** when nothing answers, since off and away from the
    network look the same. Nothing until the first answer. An answer that
    tells nothing takes On away and leaves Off standing: over ADB the
    connection is gone after Beaver's own power off, and the TV it just
    turned off stays Off until something is learned.
  - **The indicator asks only the selected TV, and only in a way that
    shows nothing on it, wakes nothing and pairs nothing** (the list of
    TVs has a question of its own, D113)**:**
    - *Samsung,* paired or not: its description over REST.
    - *Google TV, Apple TV,* paired: the paired connection a key press
      would make. A TV that forgot Beaver refuses it; neither asks to
      pair.
      *Cost:* that connection stays open while the window shows the TV,
      not just for 5 minutes after the last key, and some Google TVs
      show "Use keyboard on mobile device screen" at a text field while
      a remote is connected (D107).
    - *LG,* paired: over a connection Beaver already has. With none it
      opens no session, because an LG that forgot Beaver's key would show
      its pairing prompt: it connects to the remote's port and closes.
      No answer is No answer; an answer is On, unless the indicator
      already says Off.
      *Cost:* an LG turned off by its own remote, in a standby that keeps
      the network up (Quick Start+), reads On until a key is sent; one
      Beaver turned off and its own remote turned on reads Off until
      then, and so does an Android TV over ADB, whose connection Beaver
      dropped with the power off.
    - *A remote of another kind kept for that address* (a pairing waiting
      for its code, a connection in use after the TV was added as another
      kind): nothing is asked. Asking would make the registry let go of
      that remote, and the TV would take its code down.
    - *An Apple TV that leaves the question unanswered* on a session it
      has just taken isn't asked again while Beaver keeps that remote:
      every check would otherwise cost the connection keys use.
    - *Android over ADB:* only over a connection that is signed in.
      Never a bare connect to port 5555 (D104: a Fire TV seemed to stop
      serving after one). With none, nothing is asked or shown.
    - *Any other unpaired TV:* nothing is asked or shown.
  - **When it asks:** when the window opens, when another TV is chosen,
    after a key fails, after a power on, 3 s after a power off, and
    every 10 s while the window is visible (every 30 s while a check
    that has to open a connection got no answer). Not while the window
    is closed, minimized or hidden. This replaces D105's "opening the
    window contacts nobody" for the one TV selected. The strip in the
    Log feed has no indicator and asks nothing.
  - **Agents get the same fact:** `remote_status(host:)` names `power`
    (`on`, `off` or `unknown`): the TV's own word where it is paired and
    reached, else what the quiet check tells, so a Samsung in standby
    reads `off` though its remote can't be reached. The list of TVs has
    `canTurnOn`, and `power` since D113.
  - **An Apple TV may take its TV with it.** Over HDMI-CEC its sleep can
    put the TV it is plugged into in standby and its waking can turn
    that TV on, as seen below. The question before a power off and
    `remote_power`'s result say so for an Apple TV, as "may".
  - **What Beaver says about turning a TV back on is per TV:** the
    question before a power off, `remote_power`'s result and
    `remote_status` (`canTurnOn`) say that it can when it has a MAC for
    the TV and the TV is on this Mac's network, or the TV answers, is
    paired and its kind has its own command; otherwise that someone has
    to press the TV's remote.
- **Limits:**
  - The Mac and the TV are on one local network. No magic packet crosses
    a router, and neither does the ARP read.
  - The TV has to allow it: "Power On with Mobile" on a Samsung, "Turn on
    via Wi-Fi" (Mobile TV On) on an LG, "Remote start" or network standby
    on an Android TV. These names are from the vendors' menus as known,
    not read off the TVs.
  - A TV that was off for long may come back at another address (DHCP).
    It turns on, and Beaver's wait sees no answer.
  - `remote_power` is one tool and is marked destructive for its "off":
    a client that asks its user before such calls asks before "on" too.
- **Checked on a TV** (2026-12-23, Samsung QN65S95BAFXZA, Tizen 6.5, on
  Wi-Fi), by hand, before the code: after Beaver's power off the TV said
  `PowerState: standby` in 2 s and stopped answering after about 18 s.
  Three magic packets (UDP 9, to the subnet's broadcast address and to
  the TV's address) turned it on: `standby` 3 s later, `on` after 5 s.
  The TV names its MAC as `device.wifiMac` (`networkType: wireless`), and
  the Mac's ARP cache had the same one while the TV was off.
  An Apple TV 4K (tvOS 27.2.1) plugged into that TV, the same day:
  asleep, it still answers ping and `remote_status` (paired, its OS
  version), so "it answers" doesn't mean "it is on" for an Apple TV.
  HOME alone woke it. Its waking turned the Samsung on in about 6 s, as
  its sleep had put the Samsung in standby (HDMI-CEC).
  A SHIELD Android TV, the same day, through the Google TV kind: asleep
  it still answers ping, port 6466 and `remote_status`, and HOME alone
  woke it. Whether it says it is off while asleep wasn't read.
  The same SHIELD over ADB: asleep it answers, and HOME doesn't wake it
  (its screenshot was still black 4 s and some 10 s later). So over ADB
  only `KEYCODE_WAKEUP` counts, and "on" is said only from the TV's own
  power state, never because it answers.
  LG 32SQ780S-WY, on Wi-Fi, the same day, by hand: off, it is off the
  network (unlike the Apple TV and the SHIELD). Magic packets to the
  subnet's broadcast address, to `255.255.255.255` and to the TV's own
  address, port 9, repeated for a few seconds: port 3000 was open 4 s
  later, the screen came on, and Beaver was still paired. Its MAC came
  from the Mac's ARP cache while the TV was on.
- **Checked on TVs** (2026-12-28, build 73f79f2): off and on from the
  window on the Samsung S95B (one that is on is sent nothing), the LG
  32SQ780S-WY and an Apple TV HD; a SHIELD over ADB off, "it says it is
  off", on in 2 s (its very first off didn't hold: awake 7 s later, and
  Beaver said so; not seen again); as Google TV `KEYCODE_WAKEUP` woke it
  in 2 s. The Samsung, paired before this decision, had no MAC kept:
  hence the ARP table above.
- **Only a TV can tell:** all of Beaver's own power on, on every kind.
  What an LG says while it starts;
  that an Apple TV wakes on HID 13 (asleep it answers, and HOME woke
  it), and what its attention state says before and after; that an Android TV
  asleep still answers ADB, and what a Fire TV does with 224; that a
  Google TV asleep says it is off and wakes from `KEYCODE_WAKEUP`
  through its remote service (HOME woke one); that a TV on a cable wakes from the MAC
  the ARP cache gave. For the indicator: that none of its checks shows
  anything on a TV; what an LG's port does while the TV is off, with and
  without Quick Start+; how soon each TV says it is off.
- **Alternatives:** asking the TV for its MAC (each kind names it
  differently, a wired TV may name the wrong interface, and an LG needs
  one more permission); a MAC field in Add TV… (a person rarely knows
  it, and Beaver can read it); `POWER` as a toggle key (D108 refused
  it); Samsung's `KEY_POWERON` (not on every model, and the TV's remote
  socket is gone a few seconds after it turns off); `KEYCODE_POWER` to a
  Google TV that says it is off (what Home Assistant does; a toggle);
  asking a Google TV only over a connection Beaver already has (no
  indicator until the first key).
- **Later:** typing a MAC by hand for a TV Beaver never reached while it
  was on; turning on a TV in another subnet (a relay on that network).

## D112. The TV Remote window shows when it has the keyboard

**Status:** Accepted (2026-12-23). Adds to D110. Not seen on screen.

- **Decision:** while the TV Remote window is the key window, a thin line
  in the accent color (1.5 pt) runs along its edge, inside the content
  and following the window's corners. No line when it isn't.
- **Why:** since D110 the Mac's keys go to the TV while this window has
  the keyboard: an arrow moves the TV's focus, Return presses OK. A
  small window beside the Log feed is easy to take for inactive, or to
  leave active. The line says where the next key goes.
- **How:** the line is an overlay that takes no clicks and moves nothing.
  It follows the window's own key state, from AppKit's notifications:
  SwiftUI's active state stays on for a window that has lost the
  keyboard to its own sheet. So it goes the moment another window or
  app comes to the front, and while a sheet or the question before a
  power off is up, since keys don't reach the TV then. Under the ⓘ list
  it stays if the window keeps the keyboard, and then keys do go to the
  TV (Esc closes the list first, D110). The ⓘ list says what the line
  means. No setting.
  *The corners are a guess:* a rounded rectangle of 16 pt on macOS 26
  (10 before), since SwiftUI gives a window's corner shape to nobody.
- **Only a hand at the window can tell:** that the line follows the
  window's corners, in light and dark; that it goes at once when the
  window loses the keyboard, and while the power question is up;
  whether it stays under the ⓘ list; that it never covers a control.
- **Alternatives:** a label "Keys go to the TV" (one more line in a
  small window); nothing, as before (an arrow meant for the Log feed
  moves the TV's focus, and nothing on the Mac shows why).

## D113. The TV list says which TVs are on

**Status:** Accepted (2026-12-28). Adds to D105 and D111. Checked against
the fake TVs only.

- **Decision:** in the TV Remote window's list each TV's name is followed
  by its state: `Living Room · On`, `Off`, `No answer`, `Not paired`,
  `Other network`, or nothing when nothing is known. `remote_status()`
  without a host has `power` for each TV.
- **Why:** to find the TV that is on, a person had to choose one after
  another and wait for the indicator. With several TVs in an office, that
  is the first thing to know.
- **How:**
  - **What is asked:** `TVRemotes.listed`, the quiet question of D111:
    nothing shows on the TV, wakes or pairs. All TVs at once, so an
    address where nothing answers holds up no other, every 30 s and only
    while the window can be seen; at once when the window becomes the key
    one or a TV is added. The chosen TV isn't asked by the list: its row
    says what the indicator says, which asks every 10 s. A TV that was
    the chosen one goes on with what its indicator said last.
  - **Nothing is kept.** A connection made only to ask is closed right
    after. One Beaver has already is asked over, and that is no use of
    it: it still closes 5 minutes after the last real one. A TV held by
    a call is skipped, and one where another kind's remote is kept (a
    pairing waiting for its code) isn't asked.
  - **What each kind can say.** *Samsung:* On or Off, from its
    description. *Apple TV:* On or Off, over a connection with the stored
    key, closed right after. *Google TV:* nothing, unless Beaver is
    connected to it: some Google TVs put "Use keyboard on mobile device
    screen" in place of their own keyboard while a remote is connected
    (D107), and whoever is typing on a TV nobody chose would see that
    every 30 s (`RemoteDriver.showsWhenConnected`). *LG:* with no connection only whether its port answers,
    which reads On: registering could bring up the pairing prompt of a TV
    that forgot Beaver. *Android TV over ADB:* nothing, unless Beaver is
    connected to it (D104: no bare connect to 5555).
  - **"Not paired" and "Other network" send nothing.** The second is an
    IPv4 address in none of this Mac's subnets. A TV saved by host name
    is asked, since a name doesn't say where it is.
  - **A state older than a minute isn't shown.** A question that taught
    nothing (the TV was held, or can't be asked now) doesn't renew an old
    answer.
  - **A word, not a dot:** a menu's row can't be relied on to draw one,
    a word doesn't rest on color, and VoiceOver reads it with the name.
  - **The tool** asks the same way, only a paired TV whose probe answered:
    `on`, `off`, else `unknown` (an LG or a Google TV with no connection,
    a TV that doesn't answer).
- **Limits:**
  - A TV reached over a VPN or a router reads Other network though its
    keys may work; choose it and the indicator asks it.
  - An LG in a standby that keeps the network up (Quick Start+) reads On.
  - One TV that takes long to answer delays the next round for all, by a
    few seconds.
- **Only a TV can tell:** that being connected to for a moment every 30 s
  shows nothing on an Apple TV and wakes none. And only a hand at the window can tell
  that the list opens with the latest states, and that an open one stays
  open when a state in it changes.
- **Alternatives:** a second connection beside one Beaver keeps (could
  end a pairing that waits for its code); a list of our own with colored
  dots (keyboard, VoiceOver and looks of a menu to build again, for a
  dot); asking unpaired TVs too (only a Samsung answers without a
  pairing, and a TV that isn't paired can't be driven whatever it says).

