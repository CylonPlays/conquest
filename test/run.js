// Runs the Lua test harness under fengari (a Lua 5.3 VM in JavaScript).
//
//   npm install fengari     # once, anywhere node can resolve it
//   node test/run.js
//
const path = require('path');

function loadFengari() {
  const candidates = ['fengari', path.join(__dirname, 'node_modules', 'fengari')];
  for (const c of candidates) {
    try { return require(c); } catch (e) { /* try next */ }
  }
  console.error(
    'Could not load "fengari".\n' +
    'Install it once with:  npm install fengari\n' +
    'Then re-run:           node test/run.js'
  );
  process.exit(2);
}

const { lua, lauxlib, lualib, to_luastring, to_jsstring } = loadFengari();

const repoRoot = path.resolve(__dirname, '..');
// The harness falls back to a relative 'conquest.lua' when no addon path is
// passed through, so run everything from the repo root regardless of where
// node was invoked from.
process.chdir(repoRoot);
const harness = path.join(__dirname, 'harness.lua');

const L = lauxlib.luaL_newstate();
lualib.luaL_openlibs(L);

// The harness reads the addon path from its vararg (...).
lua.lua_pushstring(L, to_luastring(path.join(repoRoot, 'conquest.lua')));

const status = lauxlib.luaL_dofile(L, to_luastring(harness));
if (status !== 0) {
  let err = '(unknown error)';
  try { err = to_jsstring(lua.lua_tojsstring(L, -1)); } catch (e) { /* keep default */ }
  console.error('\nHARNESS ERROR:\n' + err);
  process.exit(1);
}