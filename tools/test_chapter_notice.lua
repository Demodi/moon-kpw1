-- 切章过渡提示的惰性化回归测试（0.8.4 适配版，fengari 离线跑）
-- 覆盖：
--   A 缓存命中快路径（cb 立即回）→ 不弹提示、不整屏重绘、不留定时器
--   B 慢路径（cb 迟到 >400ms）→ 400ms 时弹提示，切文档前重绘一次
--   C 提示开关关掉 → 慢路径也不弹、也不重绘（旧代码这里照样白刷一屏）
--   D 中途关书/取消 → 定时器被撤掉，不会再冒出提示
--
-- 用法（fengari 离线，需 node + fengari）：
--   node tools/fengari_run.js tools/test_chapter_notice.lua book.koplugin/reader/session/chapter.lua
-- 退出码 = 失败用例数，0 表示全通过。

local clock = 0
local timers = {}
local shown = {}
local repainted = 0
local SETTING = true
local session_ref

local function advance(secs)
    local target = clock + secs
    while true do
        local idx, best
        for i = 1, #timers do
            local t = timers[i]
            if t.at <= target and (best == nil or t.at < best) then idx, best = i, t.at end
        end
        if not idx then break end
        local t = table.remove(timers, idx)
        clock = t.at
        t.fn()
    end
    clock = target
end

local UM = {}
local switch_calls = {}
local ReaderUI = {
    instance = {
        switchDocument = function(_self, path) switch_calls[#switch_calls + 1] = path end,
    },
}
function UM:scheduleIn(secs, fn) timers[#timers + 1] = { at = clock + secs, fn = fn } end
function UM:unschedule(fn)
    for i = #timers, 1, -1 do
        if timers[i].fn == fn then table.remove(timers, i) end
    end
end
function UM:nextTick(fn) fn() end
function UM:close(w) w.closed = true end
function UM:show(w) shown[#shown + 1] = w.text end
function UM:forceRePaint() repainted = repainted + 1 end
function UM:setDirty() end

local Toast = {}
-- 插件里是 `toast:new{...}` 冒号调用，第一参是类本身
function Toast.new(_cls, spec)
    spec = spec or _cls
    local w = { text = spec.text }
    function w:show() shown[#shown + 1] = self.text; self.shown = true end
    function w:close() self.closed = true end
    return w
end

local Progress = {
    applyLocalPending = function() end,
    position = function() return { chapter_idx = 1 } end,
    onTocReady = function() end,
    gotoFraction = function() end,
}

local Guard = {
    call = function(_label, fn, ...) return fn(...) end,
    wrap = function(_label, fn) return function(...) return fn(...) end end,
}

local Perf = {}
function Perf.now() return clock * 1000 end
function Perf.begin()
    local span = {}
    function span:lap() return span end
    function span:finish() return span end
    return span
end
function Perf.slow() end
function Perf.elapsedMs() return 0 end

local TOC = { { title = "1" }, { title = "2" } }

local shared = {
    ["ui/uimanager"] = UM,
    ["ui.uimanager"] = UM,
    ["apps/reader/readerui"] = ReaderUI,
    ["apps.reader.readerui"] = ReaderUI,
    ["ui.themes.widgets.toast"] = Toast,
    ["ui/themes/widgets/toast"] = Toast,
    ["ui.guard"] = Guard,
    ["ui/guard"] = Guard,
    ["utils.perf"] = Perf,
    ["utils.log"] = { info = function() end, dbg = function() end, warn = function() end },
    ["utils.settings"] = { get = function() return { chapter_switch_notice = SETTING } end },
    ["gettext"] = function(s) return s end,
    ["ffi/util"] = { template = function(fmt) return fmt end },
    ["reader.session.snapshot"] = { refresh = function() end },
    ["reader/session/snapshot"] = { refresh = function() end },
    ["reader.session"] = { current = function() return session_ref end },
    ["reader/session"] = { current = function() return session_ref end },
    ["reader.session.progress"] = Progress,
    ["reader/session/progress"] = Progress,
    ["ui/network/manager"] = { isConnected = function() return true end, isWifiOn = function() return true end },
    ["http.reachability"] = { linkUp = function() return true end },
    ["libs/libkoreader-lfs"] = { attributes = function() return "file" end },
    -- 0.8.4 新增依赖 mock
    ["desktop"] = { open = function() end },
    ["ui.themes.widgets.progress_dialog"] = { new = function() return {
        show = function() end, close = function() end, setText = function() end,
    } end },
    ["ui/themes/widgets/progress_dialog"] = { new = function() return {
        show = function() end, close = function() end, setText = function() end,
    } end },
    ["ui.event"] = { on = function() end, off = function() end },
    ["ui/event"] = { on = function() end, off = function() end },
    ["utils.paths"] = { join = function(a, b) return tostring(a) .. "/" .. tostring(b) end },
    ["utils/paths"] = { join = function(a, b) return tostring(a) .. "/" .. tostring(b) end },
    ["utils.text"] = { split = function() return {} end },
    ["utils/text"] = { split = function() return {} end },
    ["book.progress_db"] = { get = function() return nil end },
    ["source.toc"] = {
        peek = function() return TOC end,
        allowRefresh = function() return false end,
        readAsync = function() end,
    },
}

for name, mod in pairs(shared) do
    package.preload[name] = function() return mod end
end

local loader = loadstring or load
-- 模块源码由 fengari 运行器注入到全局 CHAPTER_SRC（fengari 的 io 库不支持真实文件）
local MODULE_SRC = assert(_G.CHAPTER_SRC, "运行器需注入 CHAPTER_SRC：node tools/fengari_run.js <spec> <module.lua>")
local Chapter = assert(loader(MODULE_SRC, "@chapter.lua"))()

local total, failed = 0, 0
local function check(name, cond, extra)
    total = total + 1
    if cond then
        print("  PASS " .. name)
    else
        failed = failed + 1
        print("  FAIL " .. name .. (extra and ("  [" .. tostring(extra) .. "]") or ""))
    end
end

local pending
local source = {
    prefetchChaptersAsync = function() return { cancel = function() end } end,
    openBookAsync = function(_self, _identity, _opts, cb)
        if pending ~= nil then pending = cb else cb("/chapter/2.cbz", nil, nil) end
        return { cancel = function() end }
    end,
}

local function reset()
    shown, timers, repainted, pending = {}, {}, 0, nil
    switch_calls = {}
    clock = 10
    SETTING = true
end

local function make_session()
    local identity = { source_id = "copy", stable_id = "abc", chapter_idx = 1, source = source }
    local session = {
        identity = identity,
        ui = { document = { file = "/chapter/1.cbz" }, handleEvent = function() end },
    }
    session_ref = session
    -- 先走一次 ReaderReady，把模块内的 chapter_session 立起来（真实流程就是这样）。
    Chapter.onReaderReady({ ui = session.ui }, session)
    return session
end

----------------------------------------------------------------------
print("[A] 缓存命中快路径：立即回包")
reset()
local s = make_session()
check("gotoChapter 受理", Chapter.gotoChapter(s, 2, {}) == true)
advance(1)
check("不弹提示", #shown == 0, "shown=" .. #shown)
check("不整屏重绘", repainted == 0, "repaint=" .. repainted)
check("不留定时器", #timers == 0, "timers=" .. #timers)

----------------------------------------------------------------------
print("[B] 慢路径：回包迟到 800ms")
reset()
s = make_session()
pending = false   -- 占位，令 openBookAsync 只捕获回调不立刻调
Chapter.gotoChapter(s, 2, {})
advance(0.35)
check("400ms 前不弹", #shown == 0, "shown=" .. #shown)
advance(0.1)   -- 累计 0.45s
check("越过 400ms 弹一次", #shown == 1, "shown=" .. #shown)
check("提示文案正确", shown[1] == "正在切换章节，请稍候…", shown[1])
advance(0.4)
check("只弹一次", #shown == 1, "shown=" .. #shown)
local cb = pending
check("回调已捕获", type(cb) == "function")
cb("/chapter/2.cbz", nil, nil)
check("切文档前重绘一次", repainted == 1, "repaint=" .. repainted)
check("定时器已清", #timers == 0, "timers=" .. #timers)

----------------------------------------------------------------------
print("[C] 提示开关关闭：慢路径也不弹不刷（旧代码会白刷）")
reset()
SETTING = false
s = make_session()
pending = false
Chapter.gotoChapter(s, 2, {})
advance(0.45)
check("不弹提示", #shown == 0, "shown=" .. #shown)
check("不装定时器", #timers == 0, "timers=" .. #timers)
if pending then pending("/chapter/2.cbz") end
check("不重绘", repainted == 0, "repaint=" .. repainted)

----------------------------------------------------------------------
print("[D] 提示已弹后关书：定时器与窗口一并收掉")
reset()
s = make_session()
pending = false
Chapter.gotoChapter(s, 2, {})
advance(0.45)
check("先弹了提示", #shown == 1, "shown=" .. #shown)
Chapter.clearActiveChapter(s)
check("定时器清空", #timers == 0, "timers=" .. #timers)
advance(2)
check("不再重复弹", #shown == 1, "shown=" .. #shown)

----------------------------------------------------------------------
print(string.format("\n%d/%d PASS", total - failed, total))
return failed
