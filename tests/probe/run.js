// Runs tests/probe/spec.lua in a Lua VM (fengari), after refusing syntax the 3.3.5a client's Lua 5.1 lacks.
// Usage, from the addon folder: NODE_PATH=<folder with fengari> node tests/probe/run.js
// (same pattern as d:\Wow Project\WowLogsAs\tests\run.js; fengari is not installed in this repo.)
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..', '..');
process.chdir(root);

// Banned-syntax scan (runs before fengari is loaded, so it works without it).
const banned = [
  [/\bgoto\b/, 'goto'],
  [/\/\//, '// operator'],
  [/<<|>>/, 'shift operator'],
  [/&/, '& operator'],
  [/\|/, '| operator'],
  [/\\z/, '\\z escape'],
];
const files = ['src/Probe.lua'];
let bad = 0;
for (const file of files) {
  fs.readFileSync(path.join(root, file), 'utf8').split('\n').forEach((line, i) => {
    const code = line.replace(/--.*$/, '').replace(/"(?:[^"\\]|\\.)*"/g, '""');
    for (const [re, name] of banned) {
      if (name && re.test(code)) { console.log(`${file}:${i + 1} uses ${name}`); bad += 1; }
    }
  });
}
console.log(bad ? `syntax scan: ${bad} problem(s)` : 'syntax scan: clean');
if (bad) process.exit(1);

const { lua, lauxlib, lualib, to_luastring, to_jsstring } = require('fengari');
const L = lauxlib.luaL_newstate();
lualib.luaL_openlibs(L);
if (lauxlib.luaL_dofile(L, to_luastring('tests/probe/spec.lua')) !== lua.LUA_OK) {
  console.error(to_jsstring(lua.lua_tostring(L, -1)));
  process.exit(1);
}
