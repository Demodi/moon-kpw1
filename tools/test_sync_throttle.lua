-- 桌面同步节流窗口回归测试（0.8.4 适配版，fengari 离线跑）
-- 覆盖：
--   A 1 小时内重复 Sync.open → 书架只同步一次
--   B 超过 1 小时 → 重新同步
--   C 单源模式（library_mixed=false）也节流（§4.1：去掉 is_mixed 分支）
--   D 半联网重试（from_retry=true）不受节流
--
-- 用法：node tools/fengari_run.js tools/test_sync_throttle.lua book.koplugin/desktop/sync.lua

local clock = 1000
os.time = function() return clock end

local function advance(secs) clock = clock + secs end

local sync_calls, stats_calls = 0, 0
local MIXED = false
local NET_OK = true

-- 极简 mock：Sync.open 只需要这些依赖
package.preload["ffi/util"] = function() return { template = function(f) return f end } end
package.preload["gettext"] = function() return function(s) return s end end
package.preload["utils.log"] = function()
    return { info=function() end, dbg=function() end, warn=function() end, err=function() end }
end
package.preload["utils.mem"] = function() return { threshold = function() return true end } end
package.preload["utils.settings"] = function()
    return { get = function(_section) return { library_mixed = MIXED } end }
end
package.preload["ui/network/manager"] = function()
    return { isConnected = function() return NET_OK end }
end
-- v5.4 移植后 sync.lua 依赖这两个模块：测试里直接放行，专测节流本身。
package.preload["http.reachability"] = function()
    return {
        allowed = function() return NET_OK end,
        linkUp = function() return NET_OK end,
        status = function() return NET_OK and "online" or "link_down" end,
    }
end
package.preload["http.source_stagger"] = function()
    return {
        delayFor = function() return 0 end,
        run = function(_desktop, _source, fn) fn() end,
        cancelAll = function() end,
    }
end
package.preload["ui/uimanager"] = function()
    return { scheduleIn=function(_s, fn) if fn then fn() end end, unschedule=function() end, nextTick=function(f) f() end }
end
package.preload["ui.themes.widgets.toast"] = function()
    return { new = function() return { show=function() end, close=function() end } end }
end
package.preload["ui.themes.widgets.confirm"] = function()
    return { new = function() return { show=function() end } end }
end
package.preload["ui.themes.widgets.text_viewer"] = function()
    return { new = function() return { show=function() end } end }
end
package.preload["source.auth"] = function() return { expired = function() return false end } end
package.preload["source.base"] = function()
    return { SourceCapabilities = {
        supportsStatsPull = function() return true end,
    } }
end
package.preload["source.local.setting"] = function() return { open = function() end } end
package.preload["source.registry"] = function()
    return { listEnabled=function() return {} end, resolve=function() return nil end, isEnabled=function() return false end }
end
package.preload["workers.tasks"] = function()
    return { add = function() end, get = function() return nil end }
end
package.preload["workers.ui.task_dialog"] = function()
    return { follow=function() end, rejected=function() end }
end
package.preload["desktop.pages.setting.source"] = function()
    return { openAccount = function() end }
end

local MODULE_SRC = assert(_G.CHAPTER_SRC, "运行器需注入模块源码")
local loader = loadstring or load
local Sync = assert(loader(MODULE_SRC, "@sync.lua"))()

local total, failed = 0, 0
local function check(name, cond, extra)
    total = total + 1
    if cond then print("  PASS " .. name)
    else failed = failed + 1; print("  FAIL " .. name .. (extra and ("  [" .. tostring(extra) .. "]") or "")) end
end

local source = setmetatable({
    id = "test",
    name = "Test",
    configured = function() return true end,
    capabilities = function() return { stats_pull = true } end,
    syncBooksAsync = function(_self, _opts, cb)
        sync_calls = sync_calls + 1
        if cb then cb({ skipped = true }) end
        return { cancel = function() end }
    end,
    syncStatsAsync = function(_self, _opts, cb)
        stats_calls = stats_calls + 1
        if cb then cb({ pulled = 0, pushed = 0 }) end
        return { cancel = function() end }
    end,
}, {})

local function make_desktop()
    return {
        source = source, tab = "home",
        _books_sync = {}, _stats_sync = {},
        updateView = function() end, onEvent = function() end,
    }
end

local function reset()
    clock = 1000
    sync_calls, stats_calls = 0, 0
    MIXED, NET_OK = false, true
end

----------------------------------------------------------------------
print("[A] 单源模式：1 小时内重复 Sync.open → 只同步一次（§4.1 去掉 is_mixed）")
reset()
local desk = make_desktop()
Sync.open(desk)
check("首次同步发起", sync_calls == 1, "calls=" .. sync_calls)
Sync.open(desk)
check("1h 内被节流", sync_calls == 1, "calls=" .. sync_calls)

----------------------------------------------------------------------
print("[B] 超过 1 小时 → 重新同步")
advance(3601)
Sync.open(desk)
check("窗口外放行", sync_calls == 2, "calls=" .. sync_calls)

----------------------------------------------------------------------
print("[C] 混合模式也走同一节流")
reset()
MIXED = true
package.preload["source.registry"] = function()
    return {
        listEnabled = function() return { { id = "test" } } end,
        resolve = function(id) return id == "test" and source or nil end,
        isEnabled = function() return true end,
    }
end
package.loaded["source.registry"] = nil
-- 重新加载 sync.lua，让它拿到新的 registry mock
Sync = assert(loader(MODULE_SRC, "@sync.lua"))()
desk = make_desktop()
Sync.open(desk)
check("混合首次同步", sync_calls == 1, "calls=" .. sync_calls)
Sync.open(desk)
check("混合 1h 内节流", sync_calls == 1, "calls=" .. sync_calls)

----------------------------------------------------------------------
print("[D] 半联网重试 from_retry=true 不受节流")
reset()
-- 场景 C 重载过模块，这里也重载一份干净的，避免上一场景的 books_at 戳串场
Sync = assert(loader(MODULE_SRC, "@sync.lua"))()
desk = make_desktop()
Sync.open(desk)
Sync.open(desk, true)
check("重试绕过节流", sync_calls == 2, "calls=" .. sync_calls)

print(string.format("\n%d/%d PASS", total - failed, total))
return failed
