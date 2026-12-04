-- 启动日志版本标记回归测试（fengari 离线跑）
-- 覆盖：优化版包在 book.log 与 KOReader crash.log 都标出 moon 版本 + optimized；
--       官方原版包标 upstream；logger 缺失时启动横幅本身不崩。

local PASS, FAIL = 0, 0
local function check(cond, msg)
    if cond then PASS = PASS + 1 else FAIL = FAIL + 1; print("FAIL: " .. msg) end
end

-- fengari 的 io 库没有 open；这里只需让 start() 走「日志文件不可用」分支，
-- 版本行到 crash.log 的同步与此无关。
io.open = function() return nil end

local BOOK_VERSION = "0.8.4-v54-port"
local KO_LINES = {}
local KO_LOGGER_OK = true

package.preload["utils.paths"] = function()
    return {
        ensureDir = function() end,
        logPath = function() return "/tmp/moon-book-test.log" end,
        root = function() return "/tmp" end,
    }
end
package.preload["libs/libkoreader-lfs"] = function()
    return { attributes = function() return nil end }
end
package.preload["ui/uimanager"] = function()
    return { nextTick = function() end, scheduleIn = function() end, unschedule = function() end }
end
package.preload["bookversion"] = function() return BOOK_VERSION end
package.preload["version"] = function() return { getShortVersion = function() return "v2026.07.1" end } end
package.preload["device"] = function() return { model = "Kindle" } end
package.preload["utils.mem"] = function() return { startupMode = function() return "normal" end } end
package.preload["logger"] = function()
    return {
        info = function(...)
            if not KO_LOGGER_OK then error("simulated KOReader logger failure") end
            local parts = {}
            for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end
            KO_LINES[#KO_LINES + 1] = table.concat(parts, " ")
        end,
    }
end

local loader = loadstring or load
assert(CHAPTER_SRC, "runner needs utils/log.lua as source")
local function boot()
    package.loaded["bookversion"] = nil
    package.loaded["logger"] = nil
    local Log = assert(loader(CHAPTER_SRC, "@log.lua"))()
    local ok, err = pcall(Log.boot)
    check(ok, "boot must not crash (got " .. tostring(err) .. ")")
end

-- 优化版
boot()
check(#KO_LINES == 1, "one version line mirrored to crash.log")
check(KO_LINES[1]:find("0.8.4%-v54%-port", 1, false) ~= nil, "optimized version in crash.log")
check(KO_LINES[1]:find("optimized", 1, false) ~= nil, "optimized marked in crash.log")
check(KO_LINES[1]:find("v5.4", 1, false) ~= nil, "port note in crash.log")

-- 官方原版
KO_LINES = {}
BOOK_VERSION = "0.8.4"
boot()
check(KO_LINES[1]:find("upstream", 1, false) ~= nil, "upstream package marked upstream")
check(KO_LINES[1]:find("optimized", 1, false) == nil, "upstream package not marked optimized")

-- KOReader logger 缺失：月读自己的 boot 不应被拖垮
KO_LOGGER_OK = false
package.preload["logger"] = function() error("logger module unavailable") end
boot()

print(string.format("boot version: %d/%d PASS", PASS, PASS + FAIL))
return FAIL == 0 and 0 or 1
