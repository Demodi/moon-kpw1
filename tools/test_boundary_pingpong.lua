-- 章末↔章首乒乓抑制回归测试（0.8.4 适配版，fengari 离线跑）
-- 复现 2026-11-30 22:41 日志：A(5)末 onEndOfBook(+1)→B(6)首，
-- B 首一次往前翻 → wrapBoundary 判章首回切(-1) → 落回 A(5)末 → 又 +1 → B...
-- 40s 内 ReaderUI 重建 6 次，每次 Koobone init + 重新载入 cbz。
-- 覆盖：
--   A 上一跳 next(A→B)，紧接着反向 prev(B→A) → 吞掉，不切章
--   B 上一跳 prev(B→A)，紧接着反向 next(A→B) → 吞掉，不切章
--   C 超过 20s 窗口的反向切章 → 放行（正常"读了一会儿再回看"）
--   D 非反向（继续 next 到 C）→ 放行（正常连续往下读）
--   E 目录跳转(gotoChapter)不受抑制影响

local clock = 1000
-- 产品代码用 os.time() 做乒乓窗口判定，测试时钟必须同步过去
os.time = function() return clock end
local timers = {}
local requests = {}      -- 记录 openBookAsync 的 idx
local switch_calls = {}
local pending = nil

local function advance(secs) clock = clock + secs end

local UM = {}
function UM:scheduleIn(s, fn) timers[#timers + 1] = { at = clock + s, fn = fn } end
function UM:unschedule(fn)
    for i = #timers, 1, -1 do if timers[i].fn == fn then table.remove(timers, i) end end
end
function UM:nextTick(fn) fn() end
function UM:close() end
function UM:show() end
function UM:forceRePaint() end
function UM:setDirty() end

local Toast = {}
function Toast.new(_c, spec) return { text = (spec or _c).text, show = function() end, close = function() end } end

local ReaderUI = {
    instance = { switchDocument = function(_s, path) switch_calls[#switch_calls + 1] = path end },
}

local Progress = {
    applyLocalPending = function() end,
    position = function() return { chapter_idx = 1 } end,
    onTocReady = function() end,
    gotoFraction = function() end,
}
local Guard = {
    call = function(_l, fn, ...) return fn(...) end,
    wrap = function(_l, fn) return function(...) return fn(...) end end,
}
local Perf = {}
function Perf.now() return clock * 1000 end
function Perf.begin() local s = {}; function s:lap() return s end; function s:finish() return s end; return s end
function Perf.slow() end
function Perf.elapsedMs() return 0 end

local TOC = {}
for i = 1, 12 do TOC[i] = { title = "ch" .. i } end

local session_ref
local source = {
    prefetchChaptersAsync = function() return { cancel = function() end } end,
    openBookAsync = function(_self, _identity, opts, cb)
        requests[#requests + 1] = opts.chapter_idx
        cb("/chapter/" .. opts.chapter_idx .. ".cbz", nil, nil)
        return { cancel = function() end }
    end,
}

local shared = {
    ["ui/uimanager"] = UM, ["ui.uimanager"] = UM,
    ["apps/reader/readerui"] = ReaderUI, ["apps.reader.readerui"] = ReaderUI,
    ["ui/event"] = { new = function(_cls, name, a, b) return { name = name, a = a, b = b } end },
    ["ui.themes.widgets.toast"] = Toast, ["ui/themes/widgets/toast"] = Toast,
    ["ui.guard"] = Guard, ["ui/guard"] = Guard,
    ["utils.perf"] = Perf,
    ["utils.log"] = { info = function() end, dbg = function() end, warn = function() end },
    ["utils.settings"] = { get = function() return { chapter_switch_notice = false } end },
    ["gettext"] = function(s) return s end,
    ["ffi/util"] = { template = function(f) return f end },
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
    ["ui.themes.widgets.progress_dialog"] = { new = function() return { show=function() end, close=function() end, setText=function() end } end },
    ["ui/themes/widgets/progress_dialog"] = { new = function() return { show=function() end, close=function() end, setText=function() end } end },
    ["ui.event"] = { on=function() end, off=function() end, new=function(_c,n,a,b) return {name=n,a=a,b=b} end },
    ["ui/event"] = { on=function() end, off=function() end, new=function(_c,n,a,b) return {name=n,a=a,b=b} end },
    ["utils.paths"] = { join=function(a,b) return tostring(a).."/"..tostring(b) end },
    ["utils/paths"] = { join=function(a,b) return tostring(a).."/"..tostring(b) end },
    ["utils.text"] = { split=function() return {} end },
    ["utils/text"] = { split=function() return {} end },
    ["book.progress_db"] = { get = function() return nil end },
    ["source.toc"] = {
        peek = function() return TOC end,
        allowRefresh = function() return false end,
        readAsync = function() end,
    },
}
for name, mod in pairs(shared) do package.preload[name] = function() return mod end end

local loader = loadstring or load
-- 模块源码由 fengari 运行器注入到全局 CHAPTER_SRC
local MODULE_SRC = assert(_G.CHAPTER_SRC, "运行器需注入 CHAPTER_SRC")
local Chapter = assert(loader(MODULE_SRC, "@chapter.lua"))()

local total, failed = 0, 0
local function check(name, cond, extra)
    total = total + 1
    if cond then print("  PASS " .. name)
    else failed = failed + 1; print("  FAIL " .. name .. (extra and ("  [" .. tostring(extra) .. "]") or "")) end
end

local function make_session(idx)
    local identity = { source_id = "copy", stable_id = "abc", chapter_idx = idx, source = source }
    local session = {
        identity = identity,
        ui = {
            document = {
                file = "/chapter/" .. idx .. ".cbz",
                getPageCount = function() return 41 end,
            },
            handleEvent = function() end,
            link = { addCurrentLocationToStack = function() end },
        },
    }
    session_ref = session
    Chapter.onReaderReady({ ui = session.ui }, session)
    return session
end

local function reset(idx)
    requests, switch_calls, timers, pending = {}, {}, {}, nil
    -- 累加时钟：让模块级 last_boundary_step 在组间自然过期（>20s），避免测试互相污染
    clock = clock + 100
end

local function idx_of(s, n)
    s.identity.chapter_idx = n
    s.ui.document.file = "/chapter/" .. n .. ".cbz"
    -- 模拟切章落地：走一次 onReaderReady，applyChapterTarget 会清掉 target/switching，
    -- 否则 chapter.target 一直挂着，onChapterBoundary 开头的防重入会把后续全吞掉。
    Chapter.onReaderReady({ ui = s.ui }, s)
end

----------------------------------------------------------------------
print("[A] next(A5→B6) 后紧接着 prev(B6→A5) → 吞掉，不切章")
reset()
local s = make_session(5)
check("首跳 next 受理", Chapter.onChapterBoundary(s, 1) == true)
check("切到 6", requests[#requests] == 6, tostring(requests[#requests]))
idx_of(s, 6)  -- 模拟落地 B 章
local n_before = #requests
check("反向 prev 被吞(返回true)", Chapter.onChapterBoundary(s, -1) == true)
check("没有真正切章", #requests == n_before, "requests=" .. #requests)

----------------------------------------------------------------------
print("[B] prev(B6→A5) 后紧接着 next(A5→B6) → 吞掉")
reset()
s = make_session(6)
check("首跳 prev 受理", Chapter.onChapterBoundary(s, -1) == true)
check("切到 5", requests[#requests] == 5, tostring(requests[#requests]))
idx_of(s, 5)
n_before = #requests
check("反向 next 被吞", Chapter.onChapterBoundary(s, 1) == true)
check("没有真正切章", #requests == n_before, "requests=" .. #requests)

----------------------------------------------------------------------
print("[C] 超过 20s 窗口的反向切章 → 放行")
reset()
s = make_session(5)
Chapter.onChapterBoundary(s, 1)   -- A5→B6
idx_of(s, 6)
advance(21)                        -- 读了一会儿
n_before = #requests
check("窗口外 prev 放行", Chapter.onChapterBoundary(s, -1) == true)
check("真正切回 5", requests[#requests] == 5, "requests=" .. tostring(requests[#requests]))

----------------------------------------------------------------------
print("[D] 非反向：继续 next 到下一章 → 放行")
reset()
s = make_session(5)
Chapter.onChapterBoundary(s, 1)   -- A5→B6
idx_of(s, 6)
n_before = #requests
check("继续 next 受理", Chapter.onChapterBoundary(s, 1) == true)
check("切到 7", requests[#requests] == 7, "requests=" .. tostring(requests[#requests]))

----------------------------------------------------------------------
print("[E] 目录跳转 gotoChapter 不受抑制影响")
reset()
s = make_session(5)
Chapter.onChapterBoundary(s, 1)   -- 制造一次 next 记录
idx_of(s, 6)
n_before = #requests
check("gotoChapter 受理", Chapter.gotoChapter(s, 2, {}) == true)
check("切到 2", requests[#requests] == 2, "requests=" .. tostring(requests[#requests]))

----------------------------------------------------------------------
print(string.format("\n%d/%d PASS, %d FAIL", total - failed, total, failed))
return failed
