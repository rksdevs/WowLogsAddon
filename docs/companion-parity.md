# Companion parity: how our data delivery compares to the Frostmourne Logs Companion

Owner rule (2026-12-18): the Frostmourne Logs Companion (ALC) has been used by players since 2018, so every rule in it
probably answers a real problem a player hit. Our addon copies its behaviour; where it differs, this file says why.
One or two owner tests cannot find those problems, so "we think it is fine" is not a reason to differ.

Reference versions: Companion v0.77.0 (the `Transport/SpellFailedRelay.lua`, `Core/Constants.lua`,
`UI/KeystoneDrain.lua`, `Capture/*` files named below; line numbers are from that version) and, for comparison only, the
older LegacyPlayers collector `AdvancedWotLKCombatLog` (it ships no license file, so nothing from it was used). All code
in this addon is our own; behaviour, lists of game globals and numbers are matched, source text is not.

What stays ours on purpose (allowed by the owner): the wire format (`[[WLOG_E1_...]]` sentinel, chunk size, CRC); a full
stand-down while the Companion is active (`src/Enrich/Coexist.lua`: two writers on the same globals break both);
nothing for other game servers; no telemetry of any kind.

How to read the tables: "Ours before" is the 1.3.0 test build before this change, "Ours after" the build in this repo.
`=` means identical to the Companion's rule.

## 1. Rows changed

### 1.1 Which game texts are rewritten (the "hijacked globals")

| Topic | Companion | Ours before | Ours after | Why |
|---|---|---|---|---|
| The list | 43 `SPELL_FAILED_*` names, most seen first (`Core/Constants.lua:626-683`) | 7 names (`INTERRUPTED, OUT_OF_RANGE, LINE_OF_SIGHT, NO_TARGETS, BAD_TARGETS, MOVING, NOT_BEHIND`) | the same 43 names in the same order (`Relay.GLOBALS`; a test compares the count and the key names) | Owner rule. In the real log used below the old list could carry 0.7 % of all failed casts, the new one about 70 %. |
| `SPELL_FAILED_NOT_READY` ("Not yet recovered") | first on the list; "cooldown spam; dominant" (`:628`) | left out "until taint is measured" | on, first | 93 % of the failed casts in a real log are this text. The taint risk the old file worried about is what the Companion's eager restore (1.3 below) answers. |
| `SPELL_FAILED_EQUIPPED_ITEM_CLASS` ("Must have a %s equipped") | added in 0.67.1 for the drain button: "0 of 13 fishing failures carried a chunk before adding it, 7 of 7 after" (`:673-681`) | absent | on, last | The drain button's failed cast would otherwise carry the game's own text and lose the chunk. |
| Names that are not strings in this client | no filter, `setglobal` wrapped in pcall | filtered at start | filtered at start (also never restored over) | kept: a non-string global is never touched. |
| Texts built in C ("Not enough rage / energy / mana", "Can't do that while horrified") | cannot be carried; handled by re-applying (`:614-625`) | same, with a 40-miss limit | same, no limit (1.3) | The Companion's note. LegacyPlayers also lists `ERR_OUT_OF_MANA/ENERGY/RAGE/...`; see 5.3. |

### 1.2 When the relay is active

| Topic | Companion | Ours before | Ours after | Why |
|---|---|---|---|---|
| Logging | `LoggingCombat()` must be on, "non-negotiable" (`SpellFailedRelay.lua:185-187`) | = | = | |
| Where | raid and party instances only (`:204-207`) | = | = | |
| Combat | only while the player is in combat (`:208`) | in combat only | in a raid/party instance, **in or out of combat**, plus a **120 s** keepalive after leaving the instance when the queue is not empty (none when it is empty) | **Owner decision 2026-12-18**, superseding the earlier combat-only rule. Reason: the post-kill fight result (E) and the drops (D) only left via the pop-up; a real VoA log had 26 naturally failed casts in the 3 min before the first pull, 11 between bosses and 3 in the 17 s after the last kill, so out-of-combat casts carry the data without any prompt. **Difference from the Companion**, which stays combat-only. Cost: the relay and its combat-log handler are registered the whole time in an instance (the handler returns at once for every subevent but `SPELL_CAST_FAILED`). |
| Keepalive | a caller can open a time-boxed window (45 s) that outranks the instance and combat tests, never the logging test (`:172-179`, `:202`; `KS_KEEPALIVE_S` `Constants.lua:508`) | none | `Relay.requestKeepalive(45)`, same precedence; 2 Hz pump exists only while a window is open | Needed for the drain button (the player has usually left the instance by then). |
| What triggers a scope check | events: regen on/off, zone, entering world (`:485-497`); CLEU is registered always and ignored while inactive (`:502-508`) | those events + a 1 s timer while active | the same events (regen events are now harmless: combat no longer gates the scope; zone change / entering world are what matter), **no timer**; CLEU registered only while active (difference, see 2); the scope is also re-checked on every failed cast, so logging switched off or the Companion appearing mid-fight ends it at the next failed cast | Timers and a permanent CLEU handler cost every player every frame; our rule "nothing registered while off/idle" stays. |
| Stand-down | none (it is the other writer) | full stand-down when ALC present and its relay enabled | same, now covering all 43 names, the keepalive and the drain button; tests prove no global is written | allowed difference. |

### 1.3 How a chunk is applied, confirmed, re-applied, restored

| Topic | Companion | Ours before | Ours after | Why |
|---|---|---|---|---|
| First chunk of a scope | nothing is written at activation; the first failed cast only applies the head, the second carries it (`onSpellCastFailed` `:258-308`) | applied at activation / on the 1 s tick | = | Keeps globals clean until a fail actually happens. Costs one failed cast per scope. |
| Applying | all names set to the same chunk with `setglobal` (`:81-89`) | all names set (originals captured at apply time) | all names set; originals captured when the set first turns dirty, written back byte-identical | originals at apply time (not at init) survive another addon changing a global in between. |
| Landing evidence | the next `SPELL_CAST_FAILED` whose fail reason (CLEU arg 12) starts with the family prefix proves the pending chunk landed (`:273-292`) | the same, but only failed casts whose **source GUID is the player** counted | same prefix test; **any source counts** (`Relay.lua` `onCleu`) | a pet's or another unit's failure carries our text too; the old filter turned those into "eaten". |
| Not landed (a C-built text, or a global not on the list) | the same chunk stays head and is applied again on the next failed cast (`:293-297`, counter `chunks_re_applied`) | re-applied; dropped after **40** misses | re-applied, **never dropped for misses** (counter `re-applied`) | The Companion never gives up on a chunk; a chunk leaves only by landing or by its age limit. Our 40-miss rule was a guess. |
| Age limit | ring entries expire after 600 s (`RELAY_CHUNK_TTL_S`, `:592`), ring holds 400 chunks (`:591`) | per lane (E 30 min, C 10 min, G 30 min, D 30 min, L 30 min, H 60 s, N 10 min, P 2 min) | unchanged (difference, see 2) | our messages are multi-chunk and de-duplicated; the lanes keep E and C safe from floods. |
| Pacing / re-arm | none: the next chunk is applied in the same step as the landing (`:301-307`) | 1 s pause after each landing, 20 s dirty timeout, "wait for the next failed cast" after a timeout | none of these | Owner rule; the pause and timeout wasted failed casts, which are the scarce resource. |
| Which chunk is acknowledged | the lane the pending chunk came from (`pendingSource`, `:282`) | the head of the queue | the exact entry that was applied (`Queue.ack(entry)`) | A higher-priority message queued while a chunk is pending must not be marked sent in its place. |
| Restore | the moment the queue is empty ("eager restore", `:99-120`), and on scope exit, logout (`:91-97`, `:497`) | after each landing, timeout, scope exit, zoning, logout, error | the moment the queue is empty, scope exit, stand-down, leaving world, logout, stop, taint | = |
| Why eager restore | lingering chunks were re-read on later failures (duplicates) and, on the secure auto-cast path, taint propagated for bears mashing Swipe/Maul (`:99-113`) | | = | |
| Pull start | the **ring** is cleared at every `PLAYER_REGEN_DISABLED`, the priority lane survives (`SnapshotPipeline.lua:426-466`), because its CI is rebuilt each pull | not cleared | not cleared (difference, see 2) | Our records are built once and de-duplicated by checksum; clearing would lose them. Each record carries its own `wallMs` so the server does not depend on the arrival time. |
| Landed hook | `addLandedHook` (`:61-71`) | none | `Relay.hooks.onLanded(kind)` | drives the button's progress. |

### 1.4 Red text, taint, errors

| Topic | Companion | Ours before | Ours after | Why |
|---|---|---|---|---|
| Red on-screen text | `UIErrorsFrame.AddMessage` is replaced once; any text starting with the family prefix is dropped (`:350-361`) | same, removed again on stop | = | |
| Taint | hides the "tainted the call" Lua error by hooking `seterrorhandler`, hides the `ADDON_ACTION_*` popups by overriding the Blizzard popup tables and a `hooksecurefunc` on `StaticPopup_Show`, and keeps relaying (`:363-478`) | a breaker: `ADDON_ACTION_BLOCKED/FORBIDDEN` naming us stops the relay for the session and prints one line | breaker kept (**difference**) | Owner asked to keep the breaker. The Companion's hiding means a taint popup is invisible while the problem continues; replacing a global `seterrorhandler` and the Blizzard popup tables is itself invasive. With NOT_READY now covered a trip is more likely: if players report trips, the next step is the Companion's hiding, not removing the breaker. |
| pcall guards | `pcall` around every `setglobal` and the landed hooks | every handler under pcall, counted in `errors` | = | |
| Errors never strand a dirty set | none specific | covered by tests | covered by tests (an error inside the ack leaves the head in place; the next failed cast recovers) | |

### 1.5 The forced failed cast (the drain button)

| Topic | Companion (`UI/KeystoneDrain.lua`) | Ours before | Ours after | Why |
|---|---|---|---|---|
| Idea | programmatic casting is protected and taints; a hardware click on a `SecureActionButtonTemplate` is not; the click casts Fishing, which fails at once (`:1-41`) | none | `src/Enrich/Drain.lua`, same idea | Measured by the Companion: 7 of 7 clicks' log-visible failures carried a chunk once the global was on the list. |
| The cast | `Fishing`, attribute `spell`, English name hard-coded (`:50`, `:121-122`) | | the spell is looked up by id (7620) so the localized name is used; falls back to "Fishing" | an English-only name fails on other-language clients. |
| Fishing not learned | not handled: the click casts nothing, no log line is written, and the window says nothing different | | detected (a by-name `GetSpellInfo` is nil when the spell is not in the spellbook; **to be confirmed in game**); the window turns to "Press an ability on cooldown" and tells the player to press any ability on cooldown ("Not yet recovered", `SPELL_FAILED_NOT_READY`, which every class can produce out of combat and which the relay rewrites), or to learn Fishing. The keepalive keeps running in this state. The button stays enabled. | **difference**: a real 25-man Warmane log (2026-12-18) showed a character without Fishing unable to finish: four of five boss records landed only when the next pull produced a failed cast, 9 s to 196 s late, and the last never. Moving to cancel a cast wrote no `SPELL_CAST_FAILED` out of combat. The addon never picks or casts a cooldown ability itself: one whose cooldown ended could succeed. |
| What triggers an offer | a Mythic+ key finishing: +1 s after `MYTHIC_PLUS_COMPLETE`, only when the outcome chunk is still pending (`KeystoneScan.lua:1008-1022`) | an E or D record opened a pop-up after 2 s / 20 s | **no automatic prompt any more** (owner decision 2026-12-18). An E or D record only asks for the 45 s keepalive and bumps the "N waiting" count in the main window | **Difference.** The pop-up opened after every boss (a result plus one message per drop, 5 to 6 per boss in a 25-man ToC test) and once on top of the Release Spirit dialog of a dead player: `inCombat()` only tested the player, and a dead player is not in combat. |
| Where | its own 420 x 166 window, `FULLSCREEN_DIALOG`, draggable, brand line, title, body, 260 x 30 button "Send to Combat Log", progress text, close button (`:75-163`) | its own 420 x 190 window | a small "N waiting" text and a plain greyed **Send** placeholder on the main window's top row, after the "Enrich logs" checkbox, laid out by `WowLogsButtonRow.Layout`. The **secure** button is parented to `UIParent` (own strata), anchored over the placeholder and shown only while the main window is shown and the player is out of combat; hidden with its points cleared on `PLAYER_REGEN_DISABLED` and when the window hides; restored on `PLAYER_REGEN_ENABLED` if the window is shown | **Difference.** A protected frame in the main window's tree (child or anchor) would make the window restricted in combat: opening or closing it would be blocked and trip our taint breaker. Show/Hide/SetPoint/SetAttribute/Enable/Disable on the secure button only out of lockdown. |
| When it may be clicked | out of combat only (`:63-75`, `:271-283`) | out of combat only | greyed out, reason in the tooltip, while the player is dead or a ghost (`UnitIsDeadOrGhost`), in combat, any raid/party member is in combat (`UnitAffectingCombat` over raid1..n / party1..n), or a boss encounter is active (`Encounter.isActive()`); also when nothing is waiting. Pure function `Drain.sendState` | covers the death bug: a dead player in a boss fight can no longer get a window. Evidence: ToC 25-man test, 2026-12-18. |
| Build time | lazily, only when first needed (`:171-175`) | lazily | the secure button is created lazily, out of combat, the first time the main window is shown out of combat (so if first shown in combat, at `PLAYER_REGEN_ENABLED`). Attributes are set once, never changed | secure-frame rule. |
| Click | n/a | n/a | `PreClick` (insecure) asks for a 45 s relay keepalive, renewed per click, so the failed cast of the click is already in scope outside the instance | |
| Exit window and logout (2026-12-19) | none: the Companion's window opens when a keystone finishes | (none) | `src/Enrich/SendWindow.lua`: a small window with the same secure Send button, shown when the player leaves a raid/party instance with E/D waiting (alive, out of combat; if dead, when alive again outside), and on the logout / quit countdown (`PLAYER_CAMPING`, `PLAYER_QUITING`) with E/D waiting; hidden at `PLAYER_REGEN_DISABLED`, when "All sent" (after 3 s), on re-entering the instance and by its Close button; not reopened for the same batch after a close. See `docs/enrichment.md`. | **Difference; the exit-window trigger replaces the per-boss pop-up.** Evidence, a real 25-man ToC log (2026-12-19): between bosses the logger produced no failed casts out of combat, so drops left only at the next pull; the last boss's drops never left because the player logged out within a minute. One prompt at the point where the player stops playing, instead of one per boss. |
| Combat logging toggle (2026-12-19) | does not change `LoggingCombat` | (none) | a Send click turns combat logging on when it is off (remembering that we did) and turns it off again when the queue is empty, the window closes, the keepalive lapses, 10 minutes pass, enrichment stops or the player logs out; never touched when it was already on | **Goes beyond the Companion.** The relay needs logging on, and a player who stopped logging before leaving (as in the ToC log above) otherwise could not send at all. Only what we turned on is turned off. |
| Persistence (2026-12-19) | in-memory queue only | in-memory only | lanes E and D saved at `PLAYER_LEAVING_WORLD` / `PLAYER_LOGOUT` in `WowLogsAddonCharDB.pending` (per character) with a `time()` stamp, restored at the first `PLAYER_ENTERING_WORLD` for the same GUID within each lane's TTL (30 min); a partly sent message resumes at its first unsent chunk if saved at most 120 s ago, else from chunk 1 (`src/Enrich/Persist.lua`) | **Goes beyond the Companion.** A momentary disconnect after Faction Champions in the same log wiped the in-memory queue and that boss's drops were lost. Direct quit, Alt-F4 and crashes remain accepted risks (saved variables are written only on a normal logout or reload). |
| Pacing | 1 s cooldown swipe after every click, button never disabled during it (`:125-144`) | | = (`CLICK_PACE_SEC`); the tooltip says "click about once a second until it says nothing waiting", and tells a character without Fishing to press any ability on cooldown | "43 clicks at 4.9/s gave one usable event; steady clicking converts better than hammering". |

### 1.6 Inspect loop (gear and talents of others)

| Topic | Companion (`Capture/InspectLoop.lua`) | Ours before (`Loadout.lua`) | Ours after | Why |
|---|---|---|---|---|
| Tick | one tick every 0.5 s on Frostmourne (`INSPECT_MIN_INTERVAL_S_BY_PROFILE`, `Constants.lua:546-561`); measured: replies at 0.3 s close range | 2 s between inspects | 0.5 s (`MIN_GAP`; tick 0.5 s) | Owner rule; measured by the Companion on the same server family. |
| In combat | yes: no combat test in the loop; a new boss re-queues everybody (`:1042-1074`, `pickNext` rule 2) | no: nothing in combat, a pull threw the read away | yes | A chunk can only leave in combat, so waiting for calm made the data arrive late or never. |
| Instance only | the loop runs always | only inside a raid/party instance | unchanged (**difference**) | our records are only useful for logs, and the timer would otherwise run in cities. |
| Who is a candidate | visible, connected, not attackable either way, `CanInspect`, has a class, `CheckInteractDistance(unit, 4)` (28 yd) (`:226-235`) | visible, connected, `CanInspect`, `CheckInteractDistance(unit, 1)` (28 yd) | the Companion's full test | |
| Order | rule 1 never captured; rule 2 not captured for this boss and pull (while a boss is pinned); rule 3 whoever is due (`:296-360`) | round robin | the same three rules; "boss pinned" = our `Encounter.isActive()` | |
| Out of range | costs nothing: filtered at selection, tested again on the very next tick; a 10 s lockout was tried in 0.70.3 and made coverage worse (`:262-295`, `:391-410`) | out of range: wait 10 s | no lockout | the Companion's measured lesson. |
| Re-scan interval | 5 minutes while a boss is pinned, 1 minute otherwise (`INSPECT_RESCAN_MS`, `INSPECT_NOBOSS_RESCAN_MS`, `:568-569`) | everybody every 10 minutes | 5 / 1 minutes (a rescan sends nothing when the checksum is unchanged) | gear swaps between bosses are what the data is for. |
| Timeout and failures | 5 s timeout; back-off `2^streak` seconds capped at 60 s, no give-up; "a live raid has plenty of transient causes" (`:380-390`, `INSPECT_TIMEOUT_S` `:562`) | 5 s; 3 tries then a 2-minute pause | 5 s; `2^fails` capped at 60 s; no give-up | |
| Empty gear | an empty read never replaces known gear; up to 2 quick retries (5 s) (`:502-523`, `:569-584`) | a read with an unloaded item was retried and never sent incomplete | empty read: retry twice, never replaces; **a set with unloaded items is retried twice and then sent as it is** | The Companion sends what it has; our "never a half-empty set" meant a player with one slow item was never sent at all. |
| Missing talents | one partial retry, then accepted (`:535-567`) | failed try | one retry, then sent without talents (level 10 and up) | |
| Buffer theft by other addons / the user | gate on `CharacterFrame` or `InspectFrame` shown; no `ClearInspectPlayer` while they are (`:38-41`, `:651-661`); talents read synchronously at `INSPECT_TALENT_READY` and checked against the class's tab names (`:731-752`) | InspectFrame only; a 5 s quiet period after any foreign inspect; a foreign inspect cancels ours | **CharacterFrame and InspectFrame** gate the loop and the clear; the 5 s quiet period is removed; the cancel-on-foreign-inspect stays (**difference**) | The tab-name test only knows English names, so on another-language client every read would be thrown away. A hook on `NotifyInspect` is locale-free and stronger. |
| Inspect timing: when the gear is read | `GetInventoryItemLink` returns the unit's visible (transmog) item first and flips to the real item about 290 ms after `INSPECT_TALENT_READY`, with no event; talents snapshotted at the event, gear read `INSPECT_FLIP_DELAY_S = 0.4` s later after re-validating the in-flight inspect and unit GUID, then a second gear read when the populated slot count grew (`InspectLoop.lua:400-450`, `:693-790`, `Constants.lua:707`) | gear and talents read at the event | talents read at the event; gear read `FLIP_DELAY` = 0.4 s later by the 0.5 s tick (so 0.5 s in practice), the inspect staying pending and ours meanwhile (a foreign `NotifyInspect`, a roster change or a zone change drops it; `ClearInspectPlayer` only after the read); a read with missing items gets one more look `SETTLE_SEC` = 1 s later and the fuller read is used (**difference**: ours looks again only when items are missing, the Companion when the slot count grew; ours has no `C_Timer`, the tick is the timer) | Evidence 2026-12-18 (Warmane, 25-man): all 26 inspected players had 0 gems in every slot while the logger's own character had 19, and model-visible slots held low-level items (hidden slots neck, rings, trinkets and cloak were correct): that is the visible-item data. We did not copy the Companion's `vanity_item_id` (the link vs `GetInventoryItemID` divergence): the L record has no field for it. A "looks like visible-item data" check was not added: an item with sockets and no gems is legitimate (an ungemmed character), and the visible entry is a real item, so no rule separates them without false positives. |
| Roster | rebuilt on roster events; unresolved slots re-walked every 5 s; stale entries purged unconditionally (`:57-99`, `:815-830`, `:981-1021`) | rebuilt on events | = (`Roster.expected()` compares slots with resolved GUIDs) | "a stable raid fires no event" (measured). |
| Persistence | the inspect cache is saved across sessions | none | none (**difference**) | A re-inspect after `/reload` is cheap with 0.5 s pacing and checksum de-duplication. |

### 1.7 Gear, talents, guild details

| Topic | Companion | Ours before | Ours after | Why |
|---|---|---|---|---|
| Item links | `GetInventoryItemLink` for slots 1-19, item string split into id, enchant, 4 gems, suffix, unique (`GearScan.lua:39-143`) | slots 1-3, 5-18; id, enchant, 4 gems, suffix | = | shirt and tabard have no stats; the unique id is not on our wire. |
| Link nil but the slot is occupied (item not loaded) | not detected; the empty-gear guard and a second read when the populated count grew (`InspectLoop.lua:434-437`) | detected through `GetInventoryItemID`, item requested with `GetItemInfo`, set retried | detected and requested as before; retried twice, then sent partial | see 1.6. |
| Talents of others | whole tab ranks of both groups, active group via `GetActiveTalentGroup(true, false)` (`StockTalentScan.lua:50-112`) | both groups, one digit per talent | = | |
| Guild | `GetGuildInfo(unit)` at inspect time: name, rank name, rank index, on every capture; guildless = nothing (`LocalScan.lua:60-69`) | separate record G, no inspect; guildless confirmed by a repeated empty answer 4 s later | G also runs **in combat** (the combat test was removed); the rest is unchanged (**difference**) | The G record exists on our wire; "nothing" cannot tell "no guild" from "not loaded yet", so we confirm. |
| Rank | rank index as the game returns it (0 = guild master) | = | = | |
| Own character | read at login, zone-in and on equipment/talent events | = | = (also in combat) | |

### 1.8 Queue priorities and limits

| Topic | Companion | Ours before | Ours after | Why |
|---|---|---|---|---|
| Lanes | one priority lane (key outcome, level clears) ahead of one ring of 400 chunks (`:41-45`, `:591`) | eight lanes by value: E, C, G, D, L, H, N, P with message caps and ages | unchanged (**difference**) | A flood of one kind cannot push another out; E and C are never evicted by D/L/G/N/P. |
| Overflow | oldest ring chunk dropped | only the lane's own oldest message | = | |
| Telemetry pressure | the telemetry cadence stretches from 2 s to 20 s as the queue fills (`Constants.lua:740-744`) | the P and H lanes are tiny (4 messages / latest wins) so they cannot flood | = | same goal by another means. |
| A started message | n/a (single chunks) | a started message is finished first | = | the decoder drops a message whose chunks are not all there within 10 minutes. |
| Priority of E | `enqueueFront` for the outcome (`:164-168`) | E first | E first, and an E record opens the keepalive and the button | |

## 2. Rows kept different, and why

1. Wire format and sentinel (`[[WLOG_E1_...]]`): allowed, the decoder is ours.
2. Full stand-down while the Companion is active: allowed, unchanged.
3. CLEU registered only while the relay is in scope (the Companion registers it always and ignores events while idle).
4. Scope re-check on each failed cast instead of timers.
5. Lanes and per-lane ages instead of one 400-chunk ring; no queue clearing at pull start; chunks are acknowledged by the entry that was applied.
6. Taint breaker instead of the Companion's error/popup hiding.
7. Inspect loop only inside raid/party instances, no cross-session cache, `NotifyInspect` hook instead of the English tab-name check.
8. Guild as its own record G (with a guildless confirmation) rather than a field on each loadout.
9. The Send button: in the main window, manual only (no automatic prompt since 2026-12-18), counts E and D messages, greyed while dead / in combat / group in combat / encounter active, localized Fishing name, tooltip for a character without Fishing; `/wla enrich drain` opens the main window.
10. No Ascension/other-tenant features (keystone, Manastorm, mystic enchants, character advancement, glyph server whisper, primary stat) and no usage telemetry, version check or metrics upload.

## 3. Throughput: how many failed casts can carry data

Method: `E:/temp/wowlogs-wlog-e2e/orig/WoWCombatLog.txt` (a log written without our addon, 46.7 minutes, one logger).
Every `SPELL_CAST_FAILED` line is the logger's own (one source GUID in the whole file), 18 993 lines. No names are printed
here. "In combat" is estimated as "a damage event of the logger within 6 s" (the log has no combat flag): 11.6 minutes by
that test, 29.7 minutes when 60 s are added after each fight (our old scope).

| Fail reason (enUS) | Lines | Before (7 names) | After (43 names) |
|---|---|---|---|
| Not yet recovered | 17 752 | no | yes |
| You can't do that yet | 459 | no | yes if the client uses `CASTER_AURASTATE` (our assumption; not verified in game) |
| Another action is in progress | 260 | no | yes |
| Out of range | 128 | yes | yes |
| Can't do that while disoriented | 102 | no | no (no matching name on the Companion's list) |
| Not enough mana | 90 | no | no (built in C) |
| Target not in line of sight | 74 | yes | yes |
| A more powerful spell is already active | 43 | no | yes |
| Can't do that while stunned | 39 | no | yes |
| Invalid target / No target | 15 / 3 | maybe | yes |
| Nothing to dispel, polymorphed, silenced, interrupted, too many of that item | 14, 9, 2, 2, 1 | interrupted only | silenced, interrupted, too many yes |

| Usable failed casts (can carry a chunk) | Before, old scope (combat + 60 s) | After, new scope (combat only) |
|---|---|---|
| Count | 131 to 137 of 18 993 (0.7 %) | 7 477 to 7 681 of 18 993 (about 40 %; 13 398 to 13 791 = 70 % in the old, wider scope) |
| Per minute of scope | 4.4 to 4.6 | 646 to 663 |
| Per minute of the whole log | 2.8 to 2.9 | 160 to 165 |

(The range is the uncertain "You can't do that yet" row and "Invalid target / No target".) This logger spams a cooldown,
so the absolute numbers are high; a calm player fails less. The ratio is what matters: about 140 times as many usable
failed casts per minute of scope.

What that means for the records (chunk counts from the specs: tests/enrich/spec_lanes.lua, spec_positions.lua, spec_guild.lua):

| Record | Chunks | Before (about 4.5 usable per minute) | After (about 650 per combat minute; even 1 per second is 60) |
|---|---|---|---|
| L baseline, 25-man | 25 (typical) to 50 (worst) | 6 to 11 minutes of combat, i.e. it reaches the log over the first few bosses | inside the first pull, a few seconds at 1 per second |
| G, 25-man | 2 | about half a minute | 2 seconds |
| E (boss result) | 1 to 3 | waited for the next fight, or was lost when the 60 s window ended | the keepalive and the button cover the gap after the fight; inside the next pull at the latest |
| P (positions, one message a minute) | 1 to 7 per minute | 1 to 7 of the 4.5 per minute: P alone could take the whole channel, lane P drops its oldest | 1 % of the capacity |
| H (boss health, latest wins) | 1 | competed with everything above | 1 per 5 s is under 1 % of the capacity |
| N (pet pairs, capture only) | 1 per message (10 pets), 2 for a 40-man | not applicable | a few failed casts at the first pull, then only changes (a few per session) |
| D (boss drops) | 1 per window message and 1 per chat batch: about 2 for a boss with six epics | not applicable | 2 failed casts per boss with drops, 10 bosses about 20 per raid; lane D is capped at 6 messages |

## 4. What our addon captures (inventory)

Everything below only runs with `/wla enrich on`, only inside a raid or party instance (the C record is the one thing built
on zone-in), and not at all while the Companion is active. Nothing is registered while off.

### 4.1 Events and API reads

| Module | Events it registers | API it reads | When it fires |
|---|---|---|---|
| Context (C) via Capture | `PLAYER_ENTERING_WORLD`, `ZONE_CHANGED_NEW_AREA`, `PLAYER_DIFFICULTY_CHANGED`; also at every boss start | `GetInstanceInfo`, `GetRealZoneText`, `GetRaidDifficulty` / `GetDungeonDifficulty`, `UnitGUID("player")` | on zone-in and changes (not again within 120 s unless the data changed), and once per boss pull |
| Encounter (H and E) via Capture | `INSTANCE_ENCOUNTER_ENGAGE_UNIT`, `PLAYER_REGEN_DISABLED`, `PLAYER_REGEN_ENABLED`, `PLAYER_TARGET_CHANGED`, `PLAYER_FOCUS_CHANGED`, `CHAT_MSG_MONSTER_YELL`; DBM `kill` and `wipe` callbacks if DBM is installed; one `OnUpdate` only while an attempt is active (5 s sample) | `UnitExists`, `UnitGUID`, `UnitHealth`, `UnitHealthMax`, `UnitIsDead`, `UnitAffectingCombat`, `UnitClassification`, `UnitName` on `boss1..4` (fallback `target`, `focus` when world-boss classified) | every 5 s during an attempt (H), at the end of an attempt (E) |
| Kill evidence (E, late) via Capture | `UNIT_FACTION` (only while an attempt of the five bosses runs or a read is pending), `LOOT_OPENED` | `UnitCanAttack`, `UnitReaction`, `UnitIsFriend` on the boss tokens; the mouse-over tooltip's first line for the chest name; `GetLootSourceInfo` if the client has it | 3 s and 10 s after the end of Hodir, Thorim, Freya, Mimiron and Algalon attempts, a stock defeat yell, a chest being opened within 10 minutes |
| Loadout (L) | `PLAYER_ENTERING_WORLD`, `ZONE_CHANGED_NEW_AREA`, `RAID_ROSTER_UPDATE`, `PARTY_MEMBERS_CHANGED`, `PLAYER_EQUIPMENT_CHANGED`, `PLAYER_TALENT_UPDATE`, `ACTIVE_TALENT_GROUP_CHANGED`, `GLYPH_ADDED/REMOVED/UPDATED`, `INSPECT_TALENT_READY`, `PLAYER_REGEN_DISABLED`; a post-hook on `NotifyInspect`; one 0.5 s `OnUpdate` | `NotifyInspect`, `ClearInspectPlayer`, `CanInspect`, `CheckInteractDistance`, `UnitIsVisible/IsConnected/CanAttack/Class/Race/Level/Name/GUID`, `GetInventoryItemLink/ID`, `GetItemInfo`, `GetNumTalentTabs/Groups`, `GetActiveTalentGroup`, `GetNumTalents`, `GetTalentInfo`, `GetNumGlyphSockets`, `GetGlyphSocketInfo` (own only) | own character 3 s after zone-in and after gear/talent/glyph changes; others as in 1.6; resent when the checksum changed and every 60 minutes |
| Guild (G) | `PLAYER_ENTERING_WORLD`, `ZONE_CHANGED_NEW_AREA`, `RAID_ROSTER_UPDATE`, `PARTY_MEMBERS_CHANGED`, `PLAYER_GUILD_UPDATE`; one 1 s `OnUpdate` | `GetGuildInfo(unit)`, `IsInGuild`, `UnitIsConnected`, `UnitIsVisible` | 5 s after zone-in, 3 s after roster changes, unresolved members every 6 s for 3 minutes, a baseline every 60 minutes |
| Positions (P) | none; one 2.5 s `OnUpdate` only while a boss attempt is active | `GetPlayerMapPosition` for the player and group members (never enemies), `GetMapInfo`, `GetCurrentMapContinent/Zone/DungeonLevel`; `SetMapToCurrentZone`, `SetMapZoom`, `SetDungeonMapLevel` only when the player's own read is 0,0 and the world map is closed | one message a minute during boss attempts |
| Pets (N) | `UNIT_PET` (group tokens only), `RAID_ROSTER_UPDATE`, `PARTY_MEMBERS_CHANGED`, `PLAYER_REGEN_DISABLED`; a 2 s debounce `OnUpdate` that exists only while something is pending | `UnitGUID("pet" / "raidNpet" / "partyNpet")`, `UnitName` of that pet, `UnitGUID` of the owner, `GetInstanceInfo` | a sweep of the group at every pull start (everyone in range) and 2 s after a roster change; one pet slot on `UNIT_PET`; a pair is sent once per session, again when the owner's pet changes, and again after 30 minutes |
| Loot (D) | `CHAT_MSG_LOOT` (own frame, only while enrichment is on), `LOOT_OPENED` (Capture's frame, shared with Kill); a 2 s debounce `OnUpdate` that exists only while chat items are pending | `UnitName("player")`, `UnitGUID`, `UnitName` of group units (Roster, cached per roster signature), `GetInstanceInfo`, `GetNumLootItems`, `GetLootSlotLink`, `GetLootSlotInfo`, `LootSlotIsCoin`, the container name (`Kill.readLootSource`); reads the `LOOT_ITEM*` globals, writes none | every group loot chat line in a raid/party instance, every loot window opened there; epic and legendary items only, emblems excluded |
| Send window, Persist | `PLAYER_ENTERING_WORLD`, `ZONE_CHANGED_NEW_AREA`, `PLAYER_ALIVE`, `PLAYER_UNGHOST`, `PLAYER_CAMPING`, `PLAYER_QUITING`, `PLAYER_REGEN_DISABLED/ENABLED`, `PLAYER_LEAVING_WORLD`, `PLAYER_LOGOUT` (only while enrichment runs) | `IsInInstance`, `UnitIsDeadOrGhost`, `InCombatLockdown`, `LoggingCombat(true/false)` after a Send click, `time()`; reads and writes `WowLogsAddonCharDB.pending` | section 1.5 |
| Relay and Drain | `PLAYER_REGEN_DISABLED/ENABLED`, `PLAYER_ENTERING_WORLD`, `ZONE_CHANGED_NEW_AREA`, `PLAYER_LEAVING_WORLD`, `PLAYER_LOGOUT`, `ADDON_ACTION_BLOCKED/FORBIDDEN`; `COMBAT_LOG_EVENT_UNFILTERED` only while in scope; `PLAYER_REGEN_ENABLED` for the Send button only while it waits for combat to end to be built | `LoggingCombat`, `IsInInstance`, `UnitAffectingCombat`, `InCombatLockdown`, `GetSpellInfo(7620)`; writes the 43 globals | see sections 1.2 to 1.5 |
| Coexistence | `ADDON_LOADED`, `PLAYER_ENTERING_WORLD`, `ZONE_CHANGED_NEW_AREA` (watching only) | `GetNumAddOns`, `GetAddOnInfo`, `IsAddOnLoaded`, the globals `ALC`, `ALC_Config` (read only) | |

### 4.2 Record contents

| Record | Fields written |
|---|---|
| C | observer (your character GUID), instance name, instance type, zone name, difficulty index and name (raw), max players, raid/dungeon difficulty setting, dynamic flag, time |
| H | observer, time, up to 8 boss units: GUID, current and maximum health (raw numbers) |
| E | observer, time, start time, boss GUID, npc id, name, last health in permille, instance max players, raid member count, hard-mode flag (always false), pull serial, up to 16 signals each with name, time, optional GUID/npc id. Signal names: `ENGAGE_UNIT`, `ALL_DEAD`, `OUT_OF_COMBAT`, `DEFEAT_YELL`, `WIPE_YELL`, `DBM_KILL`, `DBM_WIPE`, `TURNED_FRIENDLY`, `BOSS_UNATTACKABLE`, `BOSS_GONE`, `LOOT_CACHE` |
| L | observer, time, GUID, name, class token, race token, level, gear rows (slot, item id, enchant, 4 gems, suffix), talent ranks per tab for each talent group and the active group, point totals, glyph spell ids (own character only), checksum |
| G | observer, time, guild names, per member: GUID, guild index (or -1 = guildless), rank index, rank name |
| N | observer, time, per pair: owner GUID, pet GUID, pet name ("" until the client has loaded it). The pet's npc id is not sent (the decoder derives it from the GUID). Capture only: nothing on the platform uses it |
| D | observer, time, kind (chat or window), per item: item id, item string (nine fields), quantity; chat items add recipient name, recipient GUID when known and a time offset; window messages add the container name. Display evidence on the platform, not a ranking input |
| P | observer, time, map file name, dungeon level, pull serial, encounter start, member GUID table, per sample time offsets and (x, y) in thousandths as differences, -9999 = unknown |

### 4.3 Never captured

Totems, mirror images, shadowfiends, treants and other guardians without a pet unit slot (the Companion's separate guardian scan is not done), vehicles, whispers and all chat except the group loot lines (D), bag/bank/guild-bank contents, friends and ignore lists, account data, loot below epic quality, emblems, rolls, anyone outside your raid or party, enemy positions, other players' glyphs (the client cannot read
them), spell or damage events (the combat log already has them), addon-channel traffic, usage statistics.

## 5. Parity against the Companion and LegacyPlayers

"Yes" means the thing is captured. Decision: **add** (we should), **skip** (reason), **phase 3** (owner decision, now built for loot: D), **check**
(needs an in-game test first).

| Item | Ours | Companion v0.77.0 | LegacyPlayers collector | Decision |
|---|---|---|---|---|
| Instance name, type, difficulty, max players | yes (C) | yes (zone monitor, CI) | yes (ZONE_INFO) | none |
| Instance lockout id (`GetSavedInstanceInfo`) and map area id | no | no | yes | **add later**: lets the site join two logs of the same lockout; needs a new field in the decoder |
| Participant list of the instance | no (the L/G records list the group) | roster in CI | yes | skip: L and G already name the group |
| Character name, class, race, level | yes (L) | yes (CI, +realm) | yes | none |
| Gender | no | yes | yes | skip: not needed for ranks; would need a wire field |
| Realm name | no | yes | no | skip: GUID identifies the character |
| Gear, 17 slots with enchant, gems, suffix | yes | 19 slots incl. shirt/tabard, plus unique id | 19 slots with unique id | skip shirt, tabard and unique id (no stats; not on our wire) |
| Transmog/vanity overlay of worn items | no | yes (divergence of `GetInventoryItemID` / `GetInventoryItemTransmog`) | no | **check** with the site: only matters if the armory should show appearances |
| Talents of others (both groups, ranks) | yes | yes (+ class tab validation) | active group digits | none |
| Glyphs | own only | own; others only via a Triumvirate whisper | no | skip: the stock client cannot read others' glyphs; server whisper is another tenant |
| Arena teams | no | yes | yes | skip: PvE logs only |
| Guild name and rank | yes (G, all members, guildless explicit) | yes (per inspect) | yes | none |
| Pets: owner and pet GUID pairs (`UnitGUID("raidNpet")`) | **captured** (N, capture only since 2026-12-18) | yes (PetTracker, PP record) | yes (PET_SUMMON) | **done as capture only**: same triggers and coverage as the Companion (unit-slot pets; `UNIT_PET`, roster events, pull start). The platform decodes and counts them and does not use them; they exist to be compared with the server's own pet resolution after real raids |
| Guardians with no unit slot (tooltip scan "X's Minion") | no | yes (GuardianTracker) | no | skip for now; decide after the pet comparison, only if the server cannot infer owners |
| Boss health samples | yes (H) | yes (Telemetry) | no | none |
| Encounter end, kill/wipe signals | yes (E, plus five Ulduar bosses' late evidence) | boss tracking only for inspects | no | none (ours is ahead) |
| Positions of group members | yes (P, every 2.5 s) | yes (TS: every 2 s, plus vitals, targets, hostile NPC list) | no | none |
| Vitals, targets, hostile NPC ledger | no | yes (TS) | no | skip: the log carries damage and health events; high volume |
| Boss change triggers a fresh inspect of everyone | yes (rule 2) | yes | no | none |
| Periodic re-inspect | yes (5 min / 1 min) | yes | on roster/target/mouseover events only | none |
| Inspect on `UNIT_INVENTORY_CHANGED`, mouseover, target | no | no (measured unreliable: "only fires for loaded frames") | yes | skip |
| Collected from mouseover/target (non-group players) | no | no | yes | skip: group only, privacy |
| Peers share their own data over the addon channel | no | yes (AddonChannel; each player with the addon broadcasts) | yes (helper addon, 6 messages per player) | skip for now: needs every player to run it; revisit when the addon is widespread; also adds visible network traffic |
| Persisted cache across sessions | no | yes (inspect cache, trimmed) | yes (SavedVariables) | skip: see 1.6 |
| Loot (receive/create messages forwarded, loot strings rewritten) | **captured** (D, since 2026-12-18): epic and legendary drops from the group loot chat and the loot window, parsed in the client; the chest name for five bosses stays in E | no | yes (`CHAT_MSG_LOOT` forwarded as a LOOT extra message; `LOOT_ITEM*` globals rewritten so every line carries `x1`) | **done, without rewriting the globals**: LegacyPlayers rewrites the `LOOT_ITEM*` globals (and `TRADESKILL_LOG_FIRSTPERSON`) so the combat log text always has a quantity and the player name; we write no global string other than the carrier texts in the relay (the Frostmourne Companion-style rule, and a rewritten global is a taint and coexistence risk for every addon that reads them). We read the globals only, build the patterns from them at start (so any client language works) and parse in the client, which yields the same facts; epic/legendary filter and emblem exclusion are our decision, see `docs/enrichment.md` "Boss drops (D)" |
| Auto `/combatlog` on entering instances | no (status line says when it is off) | yes (zone monitor with prompts) | yes (`LoggingCombat(IsInInstance())`) | skip in the addon: the player's choice or the uploader's; an optional switch could come later |
| Hide the red text of the carrier failure | yes (only our text) | yes (only its text) | hides all red error text for good | none (LegacyPlayers' blanket hiding is a bad side effect) |
| Carrier list | 43 names | 43 names | 265 names incl. `ERR_OUT_OF_MANA/ENERGY/RAGE/FOCUS/RUNES/RUNIC_POWER/HEALTH`, `ERR_OUT_OF_RANGE` and nearly every `SPELL_FAILED_*` | **check**: run `/wla probe globals` in game; if those power texts exist as globals add them (in the sample log "Not enough mana" is 0.5 % of failed casts, and a few more reasons such as "disoriented" are uncovered) |
| Priority lane / keepalive for end-of-fight data | E lane + keepalive + button | priority lane + keepalive + button (keystone) | none | none |
| Forced failed cast by the player | yes (Fishing button) | yes (Fishing button) | no | none |
| Keystone / Manastorm / mystic enchants / character advancement / primary stat | no | yes (other tenant) | no | skip (out of scope) |
| Version check broadcast, usage metrics | no | yes | no | skip (owner: no telemetry) |
| Taint hiding | breaker | hiding | hides its own error popup | see 1.4 |

## 6. Can only be confirmed in game

1. A click on the button really casts Fishing through the secure path on our target servers (the Companion measured it on a 3.3.5 server) and the failed cast shows in the log as `SPELL_CAST_FAILED` with our text.
2. `GetSpellInfo("Fishing")` returns nothing for a character that has not learned Fishing (the tooltip's no-Fishing fallback line depends on it).
3. Which text a character with a pole equipped but no water gets (we expect `SPELL_FAILED_NOT_HERE`, "You can't use that here").
4. That "You can't do that yet" really is `SPELL_FAILED_CASTER_AURASTATE` on the target servers (the throughput estimate counts it as covered; without it the usable share drops by about 2.4 points).
5. Whether covering "Not yet recovered" produces taint popups for hold-to-cast users (the Companion saw them on bear druids and answered with eager restore and hiding; our breaker stops the relay for the session if one appears naming this addon).
6. That `CheckInteractDistance(unit, 4)` and `(unit, 1)` agree (both are documented as 28 yards).

Unverified in game (2026-12-19 additions): whether `PLAYER_CAMPING` / `PLAYER_QUITING` fire as expected and whether a Send click cancels the logout countdown; that `PLAYER_LEAVING_WORLD` fires on a disconnect so the save happens; that `LoggingCombat(true)` / `(false)` behave as documented on the target servers; that the window's position clears the StaticPopup dialogs at every UI scale.
