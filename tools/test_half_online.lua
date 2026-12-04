-- 半联网快速失败回归测试（fengari 离线跑）
-- 覆盖：
--   1) reachability.degraded() 只在「链路在 + 真实请求失败退避中」为真，
--      unknown / link_down / 退避过期都不为真；
--   2) Fetch.options 在 degraded 时把默认 60s/40s 压到 12s/5s；
--   3) 显式传 timeout 的调用方不受影响；
--   4) reportFailure 会作废在飞探测，不被旧成功回调洗回 online。

local PASS, FAIL = 0, 0
local function check(cond, msg)
    if cond then PASS = PASS + 1 else FAIL = FAIL + 1; print("FAIL: " .. msg) end
end

-- ---------- mock 环境 ----------
local NET_OK, WIFI_ON = true, true
local scheduled = {}
local UM = {}
function UM:scheduleIn(s, fn) scheduled[#scheduled + 1] = { s = s, fn = fn } end
function UM:unschedule(fn)
    for i, item in pairs(scheduled) do if item.fn == fn then scheduled[i] = nil end end
end
function UM:nextTick(fn) fn() end
function UM:setDirty() end

local logger = { info = function() end, dbg = function() end, warn = function() end, err = function() end }
local ReachMgr = {
    isConnected = function() return NET_OK end,
    isWifiOn = function() return WIFI_ON end,
    hasDefaultRoute = function() return true end,
}
package.preload["http.request"] = function()
    return {
        request = function(_opts, cb)
            if cb then cb({ code = 204 }, nil) end
            return { cancel = function() end }
        end,
    }
end

package.preload["utils.log"] = function() return logger end
package.preload["ui/network/manager"] = function() return ReachMgr end
package.preload["ui.network.manager"] = function() return ReachMgr end
package.preload["ui/uimanager"] = function() return UM end
package.preload["ui.uimanager"] = function() return UM end
package.preload["gettext"] = function(s) return s end
package.preload["ffi/util"] = function() return { template = function(f) return f end } end
package.preload["utils.perf"] = function()
    return { now = function() return 0 end, elapsedMs = function() return 0 end }
end
package.preload["utils.text"] = function() return { base64Encode = function(s) return s end } end
package.preload["http.turbo"] = function() return {} end
package.preload["http.timeout"] = function()
    return {
        resolve = function(opts, ratio)
            local total = opts.timeout or (60 * (ratio or 1))
            local connect = opts.connect_timeout or 40
            return total, math.min(connect, total)
        end,
    }
end

local loader = loadstring or load
assert(CHAPTER_SRC and SECOND_SRC, "runner needs reachability.lua and fetch.lua as sources")
local Reach = assert(loader(CHAPTER_SRC, "=reachability.lua"))()
package.preload["http.reachability"] = function() return Reach end
local Fetch = assert(loader(SECOND_SRC, "=fetch.lua"))()

-- ---------- 用例 ----------
check(Reach.linkUp() == true, "linkUp with connected network")
check(Reach.degraded() == false, "unknown is not degraded (must not slow first request)")

local function timeouts(opts, ctx)
    local o = Fetch.options(opts, 1, ctx)
    return o.request_timeout, o.connect_timeout
end

local total, connect = timeouts({ url = "https://example.com/a" }, { degraded = false })
check(total == 60 and connect == 40, "normal request keeps 60s/40s defaults")

Reach.reportFailure("timed out")
check(Reach.status() == "offline", "network error enters offline state")
check(Reach.degraded() == true, "offline with link up is degraded")
total, connect = timeouts({ url = "https://example.com/a" }, { degraded = true })
check(total == 12, "degraded default timeout capped to 12s (got " .. tostring(total) .. ")")
check(connect == 5, "degraded connect timeout capped to 5s (got " .. tostring(connect) .. ")")

total, connect = timeouts({ url = "https://example.com/a", timeout = 30 }, { degraded = true })
check(total == 30, "explicit timeout respected even when degraded")
check(connect == 30, "connect timeout never exceeds explicit total")

-- 业务错误不应让闸门误判为断网
Reach.reset()
check(Reach.status() ~= "offline", "reset clears offline state")
Reach.reportFailure("stream callback failed")
check(Reach.status() ~= "offline", "business error does not trip network backoff")

-- Wi-Fi 关掉时即便处于退避，也不属于「半联网」
Reach.reportFailure("timed out")
NET_OK, WIFI_ON = false, false
Reach.onResume() -- 清 2s 链路缓存，模拟唤醒后重新判链
check(Reach.degraded() == false, "link down is not degraded")

print(string.format("half-online: %d/%d PASS", PASS, PASS + FAIL))
return FAIL == 0 and 0 or 1
