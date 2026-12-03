-- KPW1 混合兼容 · 五源错峰模块（从 desktop/sync.lua 外置）
--
-- 作用：把「书架同步」按数据源错开到不同档位，避免开机/唤醒瞬间 local / kindle /
-- copymanga / fanqie 等重源和轻源一起发请求、挤占 KPW1 那条慢速串行链路。
--
-- 后台 Sync.open 与手点 Sync.refresh 共用本模块；timer 句柄记在
-- desktop._sync_source_ticks，供 abort / onClose / refresh 撤销。
local logger = require("utils.log")

local SOURCE_STAGGER = {
    ["local"] = 0,
    kindle = 0,
    ["ext.mydocs"] = 4,
    copymanga = 8,
    fanqie = 16,
}
-- 未列出的第三方源（legado / iread 等）压在最后，避免挤进前四个档位。
local SOURCE_STAGGER_DEFAULT = 20

local Stagger = {}

function Stagger.delayFor(source_id)
    return SOURCE_STAGGER[source_id] or SOURCE_STAGGER_DEFAULT
end

-- 按源错峰调度 run()。delay<=0 的源（local/kindle）立即执行。
function Stagger.run(desktop, source, run)
    local delay = Stagger.delayFor(source.id)
    if delay <= 0 then
        run()
        return
    end
    desktop._sync_source_ticks = desktop._sync_source_ticks or {}
    local tick
    tick = function()
        if desktop._sync_source_ticks[source.id] == tick then
            desktop._sync_source_ticks[source.id] = nil
        end
        if desktop.closed or desktop.active == false then return end
        run()
    end
    desktop._sync_source_ticks[source.id] = tick
    require("ui/uimanager"):scheduleIn(delay, tick)
    logger.info("book shelf refresh stagger", source.id, delay, "s",
        desktop._sync_manual and "manual" or "background")
end

-- 撤销所有在飞的错峰 timer（abort / onClose / refresh 开头调用）。
function Stagger.cancelAll(desktop)
    local ticks = desktop._sync_source_ticks
    if not ticks then return end
    local UIManager = require("ui/uimanager")
    for _id, tick in pairs(ticks) do UIManager:unschedule(tick) end
    desktop._sync_source_ticks = {}
end

return Stagger
