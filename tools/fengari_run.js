// fengari Lua 运行器：node fengari_run.js <script.lua> [args...]
const fs = require('fs');
const path = require('path');
// fengari 位置自动探测：环境变量 > 仓库内 node_modules > 常见工作区路径
// （目录治理后工程迁到 D:\data\workbuddy\<名>\，硬编码绝对路径会随迁移失效）
function locateFengari() {
  const candidates = [];
  if (process.env.FENGARI_PATH) candidates.push(process.env.FENGARI_PATH);
  const here = __dirname;
  candidates.push(path.join(here, 'node_modules', 'fengari'));
  // 上溯两层找仓库根，再看同级工程
  candidates.push(path.join(here, '..', 'node_modules', 'fengari'));
  const driveRoot = 'D:/data/workbuddy';
  if (fs.existsSync(driveRoot)) {
    for (const name of fs.readdirSync(driveRoot)) {
      candidates.push(path.join(driveRoot, name, 'node_modules', 'fengari'));
      candidates.push(path.join(driveRoot, name, name, 'node_modules', 'fengari'));
    }
  }
  for (const c of candidates) {
    const p = path.resolve(c);
    if (fs.existsSync(p)) return p;
  }
  throw new Error('fengari not found. Set FENGARI_PATH=<abs path to node_modules/fengari>');
}
const FENGARI = locateFengari();
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = require(FENGARI);
const file = process.argv[2];
const L = lauxlib.luaL_newstate();
lualib.luaL_openlibs(L);
// 把命令行参数传给 Lua 脚本
const scriptArgs = process.argv.slice(2).map(s => to_luastring(s));
lua.lua_newtable(L);
scriptArgs.forEach((s, i) => { lua.lua_pushlstring(L, s, s.length); lua.lua_rawseti(L, -2, i); });
lua.lua_setglobal(L, to_luastring('arg'));
// 注入 CHAPTER_SRC：命令行第二个参数是模块源码文件
const moduleFile = process.argv[3];
if (moduleFile) {
  // 用 Buffer 原生 UTF-8 字节，避免 to_luastring 的 UTF-16 长度截断中文
  const modBuf = fs.readFileSync(moduleFile);
  lua.lua_pushlstring(L, modBuf, modBuf.length);
  lua.lua_setglobal(L, to_luastring('CHAPTER_SRC'));
}
// 可选第二个模块源码（测试需要同时加载模块与其依赖时用）
const secondFile = process.argv[4];
if (secondFile) {
  const secondBuf = fs.readFileSync(secondFile);
  lua.lua_pushlstring(L, secondBuf, secondBuf.length);
  lua.lua_setglobal(L, to_luastring('SECOND_SRC'));
}
const src = fs.readFileSync(file, 'utf8');
const rc = lauxlib.luaL_loadbuffer(L, to_luastring(src), to_luastring('@' + file));
if (rc !== lua.LUA_OK) { console.error('LOAD ERR:', to_jsstring(lua.lua_tostring(L, -1))); process.exit(1); }
const rc2 = lua.lua_pcall(L, 0, 1, null);
if (rc2 !== lua.LUA_OK) { console.error('RUN ERR:', to_jsstring(lua.lua_tostring(L, -1))); process.exit(1); }
const ret = lua.lua_tointeger(L, -1);
process.exit(ret || 0);
