
local StatsDB = require("book.stats_db")
local logger = require("utils.log")

local SessionStats = {
    session = nil,
}

local MAX_PAGE_SECONDS = 120
-- 会话内缓冲：翻页只记内存，每 60s 或关书/锁屏时批量落库一次。
-- 原来每翻一页 INSERT 一行，阅读越多 reading_stats 越膨胀，首页统计全表聚合越来越慢。
local FLUSH_SECONDS = 60

local pending = {}
local flush_tick = nil


local function capture(current)
    local duration = math.min(os.time() - current.started_at, MAX_PAGE_SECONDS)
    if duration < 1 or current.page < 1 then return nil end
    return {
        source_id = current.identity.source_id,
        stable_id = current.identity.stable_id,
        page = current.page,
        start_time = current.started_at,
        duration = duration,
        total_pages = current.total_pages,
        chapter_idx = current.chapter_idx,
        chapter_fraction = current.chapter_fraction,
    }
end


local function stopTimer()
    if not flush_tick then return end
    require("ui/uimanager"):unschedule(flush_tick)
    flush_tick = nil
end


local function startTimer()
    if flush_tick then return end
    flush_tick = function()
        flush_tick = nil
        if #pending == 0 then
            -- 会话还在但暂时没有新页：继续挂一个周期，stop 时仍会兜底落库。
            startTimer()
            return
        end
        local rows = pending
        pending = {}
        local ok = StatsDB.addReadingBurst(rows)
        if not ok then
            logger.warn("book.stats burst write failed", #rows)
            -- 写失败放回队首，下个周期重试，不能静默丢统计。
            for i = #rows, 1, -1 do table.insert(pending, 1, rows[i]) end
        end
        startTimer()
    end
    require("ui/uimanager"):scheduleIn(FLUSH_SECONDS, flush_tick)
end


local function flush(done)
    stopTimer()
    if #pending == 0 then
        if done then done() end
        return
    end
    local rows = pending
    pending = {}
    local ok = StatsDB.addReadingBurst(rows)
    if not ok then
        logger.warn("book.stats final burst write failed", #rows)
        for i = #rows, 1, -1 do table.insert(pending, 1, rows[i]) end
    end
    if done then done(not ok and "failed to record reading stats" or nil) end
end


function SessionStats.stop(done)
    local current = SessionStats.session
    SessionStats.session = nil
    stopTimer()
    if current then
        -- 关书/锁屏时把当前这一页也结算进去，不留到下一个会话。
        local row = capture(current)
        if row then pending[#pending + 1] = row end
        current.started_at = os.time()
    end
    flush(done)
end


function SessionStats.start(snapshot)
    SessionStats.stop()
    -- ephemeral 源（订阅）不记统计
    local identity = snapshot and snapshot.identity
    if not identity or identity.ephemeral then return end
    SessionStats.session = {
        identity = snapshot.identity,
        page = tonumber(snapshot.page) or 0,
        total_pages = tonumber(snapshot.total_pages) or 0,
        chapter_idx = snapshot.identity.chapter_idx,
        chapter_fraction = snapshot.chapter_fraction,
        started_at = os.time(),
    }
    startTimer()
end


function SessionStats.onPage(snapshot)
    local current = SessionStats.session
    if not snapshot then return end
    local page = tonumber(snapshot.page)
    if not current or not page or page == current.page then return end
    local row = capture(current)
    if row then pending[#pending + 1] = row end
    current.page = page
    current.total_pages = tonumber(snapshot.total_pages) or 0
    current.chapter_fraction = snapshot.chapter_fraction
    current.started_at = os.time()
end

return SessionStats
