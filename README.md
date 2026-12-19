# WoW Logs Addon (v1.0.2)

A powerful in-game utility for players on the **wow-logs.co.in** platform. This addon provides real-time ranking data, performance trends, and tooltip enhancements for World of Warcraft 3.3.5a.

## Features

- **Real-time Rankings**: View the top 20 players for every class, spec, and raid difficulty directly in-game.
- **Performance Trends**: Premium users can see personal performance gains/dips and their latest parse dates.
- **Enhanced Tooltips**: Hover over any player to see their global rank and performance snippets.
- **Followed Players**: Highlights your favorite players or rivals at the top of the ranking lists.

## Installation & Setup

1. **Download**: Clone or download this repository and place the `WowLogsAddon` folder into your `Interface/AddOns/` directory.
2. **Uploader**: Ensure you have the [Native Uploader](https://github.com/rksdevs/uploader-client-native) installed.
3. **Sync**:
   - Open the Native Uploader.
   - Select your server and click **Update Rankings**.
   - In-game, run `/reload` to load the fresh data.

## Premium Features & API Tokens

To access advanced features like **Performance Trends** and **Followed Players**, you must link an API token in the Native Uploader. There are two types of tokens:

### Personal API Tokens
For individual premium subscribers to track their own performance and followers.
1. **Generate**: Log in to [wow-logs.co.in](https://wow-logs.co.in) -> **Profile Settings** -> **API Access** -> **Generate Token**.
2. **Setup**: In the Native Uploader, expand **Premium Settings** and paste into **Personal API Token**.
3. **Save & Sync**: Click **Save Token**, then **Update Rankings**.

### Guild API Tokens
Guild Masters can share a token to provide premium rankings and trends to their entire roster.
1. **Generate (GM/Staff only)**: Navigate to your **Guild Management** page on the website and click **Generate Addon Token**.
2. **Share**: Share this token with your guild members via Discord or Guild Message.
3. **Setup (Member)**: In the Native Uploader, expand **Premium Settings** and paste into **Guild API Token**.
4. **Save & Sync**: Click **Save Token**, then **Update Rankings**.

*Note: After any token change, you must run `/reload` in-game to see the updated data.*

## Slash Commands

- `/wla` or `/wowlogs`: Toggle the ranking window.
- `/wla refresh`: Display instructions for updating data.
- `/wla status`: View the current database status and last update time.
- `/wla enrich on|off|status|config`: opt-in combat-log enrichment. Off by default; also a checkbox under Interface -> AddOns -> WoW Logs. When on, it writes boss health and how each boss fight ended, and the gear, talents, guild name and guild rank (and character name, class, race, level) of you and the players in your raid or party, where your group members stand on the map during boss fights (every 2.5 s; never enemies), which pet belongs to which group member (GUIDs and the pet's name; the site only counts these for now), and the epic and legendary items that drop from bosses and who received them (from the group loot chat lines and your loot window; emblems and lesser items are left out), into your combat log, so the website can use them. Gear and talents of others are read by inspecting them. No chat other than the group loot lines, no whispers or bag contents. `/wla enrich positions on|off` switches the positions alone (on by default while enrichment is on). `/wla enrich status` shows counters for each kind of record. See `docs/enrichment.md`.
  - **Which game texts change:** while you are in combat in a raid or party instance with `/combatlog` on, 43 failed-cast error texts ("Not yet recovered", "Out of range", "Interrupted", "Can't do that while stunned", "Must have a ... equipped", ...) are replaced by the data so your next failed cast writes it into the log; they are put back as soon as nothing is left to send. The red on-screen text for those is hidden. It is the same method the Frostmourne Logs Companion uses, and this addon stands down while that addon is active.
  - **The Send button:** after a boss fight the last records can have no failed cast left to ride. The main window (`/wla`) has a small "N waiting" text and a **Send** button after the "Enrich logs" checkbox. The button casts Fishing, which fails at once (take off a fishing pole first) and carries the data. Click about once a second until it says nothing waiting. If the character has not learned Fishing the button casts nothing; the tooltip then says to press any ability that is on cooldown ("Not yet recovered") instead. It never casts by itself and nothing pops up by itself; the real (secure) button sits on top of a greyed placeholder and is hidden during combat so the window can always be opened and closed; it is greyed out while you are dead, you or anyone in your group is in combat, or a boss fight is going on. `/wla enrich drain` just opens the main window. See `docs/companion-parity.md` for why each rule is the way it is.
  - **Send window, logging and relogs:** when you leave a raid or party instance with boss results or drops still waiting (and you are alive and out of combat), a small window with a Send button appears below the centre of the screen; it also appears when you start to log out or quit with data waiting. Click Send about once a second until it says all sent. If combat logging is off, a Send click switches it on just for this and the addon switches it off again afterwards (it never touches it if it was already on). Waiting boss results and drops are kept in the addon's saved variables for 30 minutes, so a disconnect or a relog does not lose them. **Known limits:** data that is still waiting is lost if you close the game directly (Alt-F4, the window's X, Task Manager), if the client crashes or the PC loses power; log out normally to be safe. See `docs/enrichment.md`. Boss drops are recorded when a group-loot roll starts and when someone opens the corpse; they are shared with the group only if someone who opens the corpse runs WoW Logs (with enrichment on), and trades after the loot is handed out are not tracked.
- `/wla probe`: Temporary B0 diagnostic (inert until `/wla probe on`; see `docs/probe-runsheet.md`). Subcommands: `on`, `off`, `status`, `snap`, `boss`, `globals`, `relay <GLOBAL> <len>`, `inspect`, `note <text>`, `dump`, `selftest`, `clear`.

## Releases (how the uploader keeps the addon up to date)

The Native Uploader can install new versions of this addon by itself. It only installs a **release asset** named `WowLogsAddon-vX.Y.Z.zip` from this repository's latest GitHub release, never the auto-generated source zip.

To publish a release:

1. Bump `## Version:` in `WowLogsAddon.toc` (e.g. `1.4.0`) and commit.
2. Push a tag with the same number and a leading `v` (`v1.4.0`). The `Release` workflow (`.github/workflows/release.yml`) fails if the tag and the `.toc` version differ, builds the zip and creates the release.

If you build the zip by hand, use exactly this layout (one top-level folder, nothing else):

```
WowLogsAddon-v1.4.0.zip
  WowLogsAddon/
    WowLogsAddon.toc      (## Interface: 30300 and ## Version: 1.4.0)
    src/...
    libs/...              (if present)
```

No `tests/`, `docs/`, `.git*` or `RankingsPayload.last-commit.json`. Only `.lua .toc .xml .tga .blp .ttf .txt .md .json` files are accepted by the uploader. The uploader keeps `src/RankingsPayload.lua` and `src/RankingsPayload.last-commit.json` from the player's existing install, and skips folders that are a git clone, so a cloned addon is updated with `git pull` instead.

## License

MIT License. Open source and community-driven.
