// Writes (or with --check, compares) the Lua-encoded WLOG fixtures.
// Usage, from anywhere: NODE_PATH=<folder with fengari> node tests/enrich/gen_fixtures.js <testdata/wlog dir> [--check]
// The output directory is the Go decoder's enrich/testdata/wlog (a CLI argument, never the cwd).
// --check regenerates in memory and exits 1 if any committed lua_*.chunks.txt / lua_*.json differs or is missing.
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..', '..');
process.chdir(root);

const args = process.argv.slice(2);
const check = args.includes('--check');
const dirArg = args.find((a) => !a.startsWith('--'));
if (!dirArg) {
  console.error('usage: node tests/enrich/gen_fixtures.js <testdata/wlog dir> [--check]');
  process.exit(2);
}
const outDir = path.resolve(dirArg);

const { lua, lauxlib, lualib, to_luastring, to_jsstring } = require('fengari');
const L = lauxlib.luaL_newstate();
lualib.luaL_openlibs(L);

const out = new Map();
lua.lua_pushjsfunction(L, (state) => {
  const name = to_jsstring(lua.lua_tostring(state, 1));
  out.set(`${name}.json`, to_jsstring(lua.lua_tostring(state, 2)));
  out.set(`${name}.chunks.txt`, to_jsstring(lua.lua_tostring(state, 3)));
  return 0;
});
lua.lua_setglobal(L, to_luastring('emit'));

if (lauxlib.luaL_dofile(L, to_luastring('tests/enrich/gen_fixtures.lua')) !== lua.LUA_OK) {
  console.error(to_jsstring(lua.lua_tostring(L, -1)));
  process.exit(1);
}

let bad = 0;
for (const [file, content] of [...out.entries()].sort()) {
  const p = path.join(outDir, file);
  if (check) {
    let have = null;
    try { have = fs.readFileSync(p, 'utf8').replace(/\r/g, ''); } catch (e) { /* missing */ }
    if (have !== content) { console.log(`STALE or missing: ${file}`); bad += 1; }
  } else {
    fs.writeFileSync(p, content);
    console.log(`wrote ${file}`);
  }
}
if (check) {
  console.log(bad ? `fixture check: ${bad} stale of ${out.size}` : `fixture check: ${out.size} files match the current encoder`);
  process.exit(bad ? 1 : 0);
}
