// Runs tests/enrich/spec_codec.lua, spec_capture.lua, spec_relay.lua, spec_coexist.lua, spec_enrich.lua, spec_kill.lua, spec_loot.lua, spec_lootshare.lua and the others in the list below, each in its own Lua VM (fengari, Lua 5.3) after refusing syntax and library
// calls the 3.3.5a client's Lua 5.1 lacks, in src/Enrich/*.lua.
// Usage, from the addon folder: NODE_PATH=<folder with fengari> node tests/enrich/run.js
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..', '..');
process.chdir(root);

// Banned-syntax scan (runs before fengari is loaded). Comments and string contents are ignored,
// except the string-format checks, which look at the raw code part of the line.
const banned = [
  [/\bgoto\b/, 'goto'],
  [/\/\//, '// operator'],
  [/<<|>>/, 'shift operator'],
  [/&/, '& operator'],
  [/\|/, '| operator'],
  [/\\z/, '\\z escape'],
  [/~[^=]/, '~ bit operator'],
  [/\btable\.unpack\b/, 'table.unpack (5.2+; use unpack)'],
  [/\btable\.pack\b/, 'table.pack (5.2+)'],
  [/\bstring\.pack\b|\bstring\.unpack\b/, 'string.pack/unpack (5.3)'],
  [/\butf8\b/, 'utf8 (5.3)'],
  [/\bmath\.tointeger\b|\bmath\.type\b/, 'math.tointeger/type (5.3)'],
  [/\bbit32\b/, 'bit32 (5.2)'],
  [/\bload\s*\(/, 'load( (5.1 has loadstring)'],
  [/\bmath\.pow\b|\bmath\.ldexp\b/, 'math.pow/ldexp (removed in 5.3)'],
];
const rawBanned = [
  [/%d/, '"%d" format (wraps past 2^31 on the 32-bit client; use %.0f)'],
  [/%[0-9]*x/i, '"%x" format (unreliable above 2^31 on the 32-bit client)'],
];
const dir = 'src/Enrich';
const files = fs.readdirSync(dir).filter((f) => f.endsWith('.lua')).map((f) => `${dir}/${f}`).concat(['src/ButtonRow.lua']);
let bad = 0;
for (const file of files) {
  fs.readFileSync(path.join(root, file), 'utf8').split('\n').forEach((line, i) => {
    const noComment = line.replace(/--.*$/, '');
    const code = noComment.replace(/"(?:[^"\\]|\\.)*"/g, '""').replace(/'(?:[^'\\]|\\.)*'/g, "''");
    for (const [re, name] of banned) {
      if (re.test(code)) { console.log(`${file}:${i + 1} uses ${name}`); bad += 1; }
    }
    for (const [re, name] of rawBanned) {
      if (re.test(noComment)) { console.log(`${file}:${i + 1} uses ${name}`); bad += 1; }
    }
  });
}
console.log(bad ? `syntax scan: ${bad} problem(s) in ${files.length} files` : `syntax scan: clean (${files.length} files)`);
if (bad) process.exit(1);

const { lua, lauxlib, lualib, to_luastring, to_jsstring } = require('fengari');
for (const spec of ['spec_codec.lua', 'spec_capture.lua', 'spec_relay.lua', 'spec_drain.lua', 'spec_sendwindow.lua', 'spec_coexist.lua', 'spec_enrich.lua', 'spec_kill.lua', 'spec_loadout.lua', 'spec_guild.lua', 'spec_lanes.lua', 'spec_bosses.lua', 'spec_positions.lua', 'spec_pets.lua', 'spec_loot.lua', 'spec_lootshare.lua', 'spec_buttonrow.lua', 'spec_ui_layout.lua']) {
  const L = lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  if (lauxlib.luaL_dofile(L, to_luastring(`tests/enrich/${spec}`)) !== lua.LUA_OK) {
    console.error(`${spec}: ${to_jsstring(lua.lua_tostring(L, -1))}`);
    process.exit(1);
  }
}
