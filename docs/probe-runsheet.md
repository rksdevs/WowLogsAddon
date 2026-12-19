# B0 probe run-sheet (WowLogsAddon `/wla probe`)

Purpose: answer the open questions in `live-logging-enrichment-recorder-spec.md` §B.10 on **Warmane** and **Whitemane FM S2**: how difficulty shows up, whether `boss1` and boss max HP exist on 3.3.5a, and which `SPELL_FAILED_*` strings land while Combat Log Enhancer (ALC) runs.

The probe is **inert** until you type `/wla probe on`. It never toggles `/combatlog`, never writes to the combat log, and changes no game string except in the optional relay test (step 9). Remove `src/Probe.lua` (and its TOC line and the two Core.lua hooks) after the run.

## 1. Install
1. Put the `WowLogsAddon` folder in `Interface\AddOns\` as usual (this build includes `src\Probe.lua`).
2. Do **not** run "Update Rankings" in the Native Uploader between the run and sending the file back (it rewrites the SavedVariables file).
3. In game: `/console scriptErrors 1`
4. `/wla probe selftest` — every line should say OK. Send back any `MISSING` lines.
5. `/wla probe on`

## 2. Warmane (Frostmourne companion running, `/combatlog` already on)
Keep ALC / the Frostmourne companion running and `/combatlog` on the whole time. Note the ALC version and whether DBM is loaded.
1. `/wla probe snap` in a city.
2. `/wla probe note Warmane city` (any free text marker; use notes liberally).
3. Zone into a raid. `/wla probe snap` again, then `/wla probe note <raid + difficulty, e.g. ICC 25 heroic>`.
4. Pull a boss. Mid-fight, target the boss and run `/wla probe boss`. (The probe also samples every 5 s in combat.)
5. After the kill: `/wla probe globals`, then `/wla probe dump` (copy the window text if you can; Ctrl+A, Ctrl+C).
6. Deliberately fail some casts out of combat or on a dummy: cast with not enough mana, out of range, facing away, while moving, on cooldown. A few of each; `/wla probe note failed casts done`.
7. `/wla probe globals` again, then `/wla probe dump`.

## 3. Whitemane FM S2 (Ulduar, Normal-flex vs Heroic)
1. In Ulduar set **Normal-flex**; `/wla probe snap`, `/wla probe note Ulduar Normal-flex`.
2. Pull a boss; mid-fight target it and `/wla probe boss`; `/wla probe note pull 1 normal-flex <boss>`.
3. Set **Heroic**; `/wla probe snap`, `/wla probe note Ulduar Heroic`. Pull a boss with `/wla probe boss` mid-fight; note it.
4. Write down the difficulty you chose for each pull; the probe cannot know which of your clicks was which.

## 4. Optional: inspect timing
Out of combat, with a party/raid member close by (inspect range): `/wla probe inspect`. At most one per 2 s. Records delay, talent groups, tab points, gear counts at 0, 0.5 and 2 s, glyph APIs.

## 5. Optional: relay test (NOT in progression raids)
Rewrites one `SPELL_FAILED_*` string to a `[[WLP_T_AAAA...` sentinel for 15 s to see how much text survives into the combat log. The original is restored on landing, after 15 s, on `clear`, and on `off`.
1. Out of combat, ideally in a city: `/wla probe relay SPELL_FAILED_NO_POWER 200` (any `SPELL_FAILED_*` name; length 1-900).
2. Within 15 s, fail a cast that uses that string (e.g. cast with no mana). The record shows the landed length.
3. Repeat with 400 and 900 if you want to find the ceiling.
4. Watch for a taint popup afterwards (`ADDON_ACTION_BLOCKED` is also recorded under `taint`).

## 6. Finish
1. `/wla probe status` (counts per section).
2. `/wla probe dump` one last time.
3. `/wla probe off`
4. `/reload` (flushes SavedVariables to disk), then log out.

## 7. What to send back (probe part; the kill night adds section 8)
- `WTF\Account\<ACCOUNT>\SavedVariables\WowLogsAddon.lua` (section `WowLogsAddonDB.probe`). It also contains rankings data and may be large.
- The session's `Logs\WoWCombatLog.txt`, or at least the lines around each boss pull and the failed casts.
- Server and date; difficulty chosen for every pull; the ALC version; whether DBM was loaded.
- Any `MISSING` lines from `selftest` and any Lua error text.


## 8. Kill night (Phase K: Hodir, Thorim, Freya, Mimiron, Algalon)

Purpose: fill the Phase K tables (`docs/enrichment-phaseK-plan.md`) with what the server really sends. Stock AzerothCore enUS yells and chest names are built in; this night confirms them on **Warmane** and **Whitemane FM S2** and settles the probe-dependent items. Do it in a normal raid on the five bosses (Normal or Heroic, 10 or 25; note which).

### Setup
1. `/console scriptErrors 1`, `/combatlog` on, and **`/chatlog` on** (writes `Logs\WoWChatLog.txt`: the probe cuts yells to 120 characters, the chat log has them whole; Algalon's and Mimiron's lines are long).
2. `/wla probe on` (boss tokens, yells, `UNIT_FACTION`) **and** `/wla enrich on`, so real E records are produced. `/wla enrich status` must say **On**. If it says "Standing down (Frostmourne Logs Companion detected)" no E records are written: disable the Companion's relay for this night, or say so in the notes.
3. Enrichment now also keeps its own notes in `WowLogsAddonDB.meta.enrich.killProbe` (full yell text of the five bosses that did not match the built-in table, chest names that were opened and which source found them, each settle read). Nothing to type for that.

### For each boss, every pull
1. Mid-fight: `/wla probe boss` once with the boss targeted and once without a target. Note which of `boss1..boss4` show the boss (for Mimiron: whether 33350 appears at all and in which phase; vehicles are 33432 / 33651 / 33670). On 25-man note the creature id the GUID shows (stock Hodir 32845 vs 32846, Thorim 32865 vs 33147, Freya 32906 vs 33360, Algalon 32871 vs 33070).
2. Kill: do not leave or loot for 15 seconds. `/wla probe boss` right after the kill (target the boss if he is still there) and again after 12 seconds. Write down what each token shows (exists / friendly / attackable) and the yells in order. Do the kill-time yells match the stock text (Hodir "I... I am released from his grasp... at last.", Thorim "Stay your arms! I yield!", Freya "His hold on me dissipates...", Mimiron "It would appear that I've made a slight miscalculation...", Algalon's first outro line "I have seen worlds bathed in the Makers' flames...")? Copy any difference from `WoWChatLog.txt`.
3. `UNIT_FACTION`: after the pull `/wla probe dump`, boss section: does an entry with event `UNIT_FACTION` appear at the moment the boss turns friendly? Also `/wla enrich status` shows a "UNIT_FACTION n" counter (0 = never fired for a boss token).
4. Chest: **move the mouse over the chest first**, then open it. Note the chest name exactly as the tooltip shows it (stock: "Cache of Winter" / "Rare Cache of Winter" for hard mode, "Cache of Storms", "Freya's Gift", "Cache of Innovation", "Gift of the Observer"). Then `/wla enrich status` and copy the kill-evidence line: it must show chest opens 1, matched 1 and a source (`tooltip`, or `lootsource` if the client has `GetLootSourceInfo`). Unmatched = the last name shown is what to send. Open it once with the mouse away from any tooltip as well (loot from the loot window only) and note what happened.
5. Loot chat lines: the loot lines in `WoWChatLog.txt` stay as they are (item links for the `CHAT_MSG_LOOT` map); no extra step.

### One deliberate wipe per boss
Wipe on purpose once per boss (run out, or let the raid die) and, right after, `/wla probe boss` and `/wla enrich status`; note the yells (Thorim "Failures! Weaklings!" is stock; Algalon's wipe line is "You are out of time."). **Algalon Ascend** if it is feasible: stay alive past the timer, note the time from engage to "You are out of time.", whether Algalon is still targetable afterwards and which token shows him.

### Finish
`/wla enrich status` (paste the whole output), `/wla probe status`, `/wla probe off`, `/reload`, log out.

### What to send back (kill night)
- `WTF\Account\<ACCOUNT>\SavedVariables\WowLogsAddon.lua` (sections `WowLogsAddonDB.probe` and `WowLogsAddonDB.meta.enrich.killProbe`).
- `Logs\WoWCombatLog.txt` and `Logs\WoWChatLog.txt` of the night (the combat log must contain the `[[WLOG_E1_` fail-reason lines).
- Per pull: boss, server, difficulty/size, kill or wipe, time, the creature id seen on 25-man, and the notes from steps 1-4 above (tokens, yells, `UNIT_FACTION`, chest name and source).
- The `/wla enrich status` output after each boss (it carries the counters), any Lua error text, and whether DBM / BigWigs / the Frostmourne Companion were loaded.
