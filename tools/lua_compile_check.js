// Lua 语法编译校验：node tools/lua_compile_check.js [目录 ...]
// 用 fengari 前端逐个 loadbuffer，不做 IO 副作用，只验证语法。
const fs = require('fs');
const path = require('path');
function locateFengari() {
  const candidates = [process.env.FENGARI_PATH, path.join(__dirname, 'node_modules', 'fengari'),
    path.join(__dirname, '..', 'node_modules', 'fengari')];
  const driveRoot = 'D:/data/workbuddy';
  if (fs.existsSync(driveRoot)) {
    for (const name of fs.readdirSync(driveRoot)) {
      candidates.push(path.join(driveRoot, name, 'node_modules', 'fengari'));
      candidates.push(path.join(driveRoot, name, name, 'node_modules', 'fengari'));
    }
  }
  for (const c of candidates) {
    if (!c) continue;
    const p = path.resolve(c);
    if (fs.existsSync(p)) return p;
  }
  throw new Error('fengari not found. Set FENGARI_PATH');
}
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = require(locateFengari());

const roots = process.argv.slice(2);
if (roots.length === 0) roots.push('book.koplugin');
const files = [];
function walk(p) {
  const st = fs.statSync(p);
  if (st.isFile()) { if (p.endsWith('.lua')) files.push(p); return; }
  for (const name of fs.readdirSync(p)) walk(path.join(p, name));
}
roots.forEach(walk);

let failed = 0;
for (const file of files) {
  const L = lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  const buf = fs.readFileSync(file);
  const rc = lauxlib.luaL_loadbuffer(L, buf, buf.length, to_luastring('@' + file));
  if (rc !== lua.LUA_OK) {
    failed++;
    console.error('SYNTAX ERR:', file, to_jsstring(lua.lua_tostring(L, -1)));
  }
}
console.log(`lua compile: ${files.length - failed}/${files.length} OK`);
process.exit(failed === 0 ? 0 : 1);
