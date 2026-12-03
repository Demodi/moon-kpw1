-- 内核自动预取断网阀门回归测试（fengari 离线跑）
-- 覆盖：调度层 schedulePrefetch 在 isConnected()=false 时不预取（5 源统一），
--       isConnected()=true 时才调 source:prefetchChaptersAsync；
--       pcall 保护：闸门模块 require 失败时按放行处理，不影响预取。

local LINK_UP = true
local REQUIRE_FAIL = false
local prefetch_calls = 0
local session_ref

local UM = {}
function UM:nextTick(fn) fn() end
function UM:scheduleIn(_s, fn) fn() end
function UM:unschedule() end
function UM:setDirty() end

local Guard = {
    call = function(_label, fn, ...) return fn(...) end,
    wrap = function(_label, fn) return function(...) return fn(...) end end,
}

local TOC = { { title = "1" }, { title = "2" }, { title = "3" }, { title = "4" } }

local Reach = {
    -- REQUIRE_FAIL 时让 isConnected() 自身抛错，模拟「闸门模块在但取状态失败」，
    -- 这才是代码里 pcall(isConnected) 真正要兜的运行时异常场景。
    isConnected = function()
        if REQUIRE_FAIL then error("simulated network state error") end
        return LINK_UP
    end,
}

local shared = {
    ["reader.session.snapshot"] = { refresh = function() end },
    ["reader/session/snapshot"] = { refresh = function() end },
    ["utils.log"] = { info = function() end, dbg = function() end, warn = function() end },
    ["gettext"] = function(s) return s end,
    ["ffi/util"] = { template = function(fmt) return fmt end },
    ["ui/uimanager"] = UM,
    ["ui.uimanager"] = UM,
    ["ui.guard"] = Guard,
    ["ui/guard"] = Guard,
    ["ui.themes.widgets.toast"] = { new = function() return { show = function() end, close = function() end } end },
    ["ui/themes/widgets/toast"] = { new = function() return { show = function() end, close = function() end } end },
    ["apps/reader/readerui"] = { instance = { switchDocument = function() end } },
    ["apps.reader.readerui"] = { instance = { switchDocument = function() end } },
    ["reader.session"] = { current = function() return session_ref end },
    ["reader/session"] = { current = function() return session_ref end },
    ["reader.session.progress"] = {
        applyLocalPending = function() end,
        position = function() return { chapter_idx = 1 } end,
        onTocReady = function() end,
        gotoFraction = function() end,
    },
    ["reader/session/progress"] = {
        applyLocalPending = function() end,
        position = function() return { chapter_idx = 1 } end,
        onTocReady = function() end,
        gotoFraction = function() end,
    },
    ["libs/libkoreader-lfs"] = { attributes = function() return "file" end },
    ["book.progress_db"] = { get = function() return nil end },
    ["source.toc"] = {
        peek = function() return TOC end,
        allowRefresh = function() return false end,
        readAsync = function() end,
    },
    ["utils.settings"] = { get = function() return {} end },
}

-- 0.8.4 + v5.4 移植适配：闸门已改为 http.reachability.linkUp()，
-- 同时保留 ui/network/manager 的 mock 供模块内其它代码路径使用。
package.preload["ui/network/manager"] = function() return Reach end
package.preload["ui.network.manager"] = function() return Reach end
package.preload["http.reachability"] = function()
    return {
        linkUp = function()
            if REQUIRE_FAIL then error("simulated network state error") end
            return LINK_UP
        end,
    }
end
for name, mod in pairs(shared) do
    package.preload[name] = function() return mod end
end

local loader = loadstring or load
-- 模块源码由 fengari 运行器注入到全局 CHAPTER_SRC
local _MODULE_SRC = MODULE_SRC or _G.CHAPTER_SRC
assert(_MODULE_SRC, "运行器需注入 CHAPTER_SRC")
local Chapter = assert(loader(_MODULE_SRC, "@chapter.lua"))()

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

local source = {
    onEvent = function() end,
    prefetchChaptersAsync = function()
        prefetch_calls = prefetch_calls + 1
        return { cancel = function() end }
    end,
}

local function run_once()
    prefetch_calls = 0
    local identity = { source_id = "copy", stable_id = "abc", chapter_idx = 1, source = source }
    local session = {
        identity = identity,
        ui = { document = { file = "/chapter/1.cbz" }, handleEvent = function() end },
    }
    session_ref = session
    Chapter.onReaderReady({ ui = session.ui }, session)
    Chapter.afterBootstrap({ ui = session.ui }, session)
    return prefetch_calls
end

----------------------------------------------------------------------
print("[1] isConnected=true（Wi-Fi 已连）→ 预取 3 章")
LINK_UP, REQUIRE_FAIL = true, false
local n1 = run_once()
check("调用了预取", n1 == 1, "n=" .. tostring(n1))

----------------------------------------------------------------------
print("[2] isConnected=false（断网/飞行模式）→ 不预取")
LINK_UP, REQUIRE_FAIL = false, false
local n2 = run_once()
check("预取被跳过", n2 == 0, "n=" .. tostring(n2))

----------------------------------------------------------------------
print("[3] 闸门取状态抛错 → pcall 兜底按放行，仍预取")
LINK_UP, REQUIRE_FAIL = false, true
local n3 = run_once()
check("未因闸门异常而中断预取", n3 == 1, "n=" .. tostring(n3))

----------------------------------------------------------------------
print("[4] 联网恢复 → 重新预取")
LINK_UP, REQUIRE_FAIL = true, false
local n4 = run_once()
check("恢复后预取继续", n4 == 1, "n=" .. tostring(n4))

print(string.format("\n%d/%d PASS", total - failed, total))
return failed
