local logger = require("utils.log")

local Reachability = {}

-- 连通性闸门（v5：链路优先，探测只做参考）
--
-- v4 及以前是「单点探测 api.ankio.net 决定一切」：
--   unknown -> 探一次，探测期间 return false（重启后第一次请求必失败）
--   offline -> 冷却期内全短路（最长 600s）
-- 在 KPW1 上有两个后果：
--   1) api.ankio.net 一个域名不通（或只是慢），词库/镜像/拷贝漫画全被判“网络不可用”；
--   2) allowed() 探测是异步的，却同步 return false —— 用户点一次下载就失败一次，
--      连只是 online TTL(60s) 刚过期也会失败一次。
--
-- 现在改成：
--   * 先用同步、无网络 IO 的 linkUp() 回答「Wi-Fi 到底连上没有」；
--   * 链路在就放行，让真实请求去自证；探测只在后台刷新状态，不阻塞本次请求；
--   * 只有「真实请求刚失败过」的短退避窗口内，才拦后台请求（用户手点的永远放行）；
--   * 探测多点轮询，任一可达即 online；
--   * 状态变化写 INFO 日志，出问题能在 book.log 里直接看到。
--
-- v5.1 追加「后台启动任务」专用闸门：allowed() 在 unknown/TTL过期/退避过期时放行，
-- 这对用户手点是对的（不能误伤），但冷启动那 0~3 秒 state=unknown，pushDirty /
-- 多源 Sync.open / 天气等后台任务会一起放行，把 KPW1 主线程拖住。
-- backgroundReady() 在这些「未确认在线」的状态一律先拒绝，任务走 whenBackgroundReady()
-- 等探测确认后再按 key 错峰开跑；手点路径继续走 allowed()，完全不受影响。

-- v5.4.1：首选换成国内直连的 baidu——api.ankio.net 在本机日志里 11 次全超时
-- （2s connect / 3s total），每次唤醒都先吃满超时才轮到后备，白白拖住后台闸门。
-- 探测只判断「链路通不通」，任何 HTTP 响应都算通，与业务 API 是否可达无关。
local PROBE_URLS = {
    "https://www.baidu.com/",
    "https://api.ankio.net/",
    "https://fastly.jsdelivr.net/gh/AnkioTomas/moon@main/assets/weather/sunny.png",
}
local PROBE_TIMEOUT = 3      -- 单点总超时，远小于普通请求的 30s
local PROBE_CONNECT = 2
local ONLINE_TTL = 120       -- online 结果复用时长
local COOLDOWN_BASE = 15     -- 真实失败后的退避起点（只影响后台请求）
local COOLDOWN_MAX = 120     -- 退避上限
local LINK_TTL = 2           -- 链路检查结果缓存，避免高频读 /proc

local state = "unknown"
local checked_at = 0
local offline_at = 0
local fail_count = 0
local probing = false
local probe_gen = 0   -- 探测代次：reset / reportFailure 作废旧探测回调，避免覆盖新状态
local retry_tick = nil
local waiters = {}
local reporting = false

-- 后台启动任务的排队状态：按 key 分档错峰放行，避免多任务同帧冲出。
local bg_waiters = {}     -- key -> cb
local BG_SPREAD = 2       -- 同档内相邻任务的错峰间隔（秒）
local BG_SLOT_MAX = 6     -- 同档内最多排 6 个（最后一位再延后 (6-1)*2=10 秒）

-- v5.4：后台任务按「网络代价」分档，数值越小越先跑。
-- 时间/天气等轻量首页组件走 whenOnline + 自身 1~11s stagger，不在本表；
-- 这里只排 whenBackgroundReady 的自启动任务：
--   push_dirty 推脏行最轻（2s），sync_open 一轮扫 5 源含番茄/拷贝最重（6s）。
-- 关键：即便 state=online 且 TTL 内（原会 delay 0 立即放行），也按档位延后，
-- 杜绝开机探测一回来所有后台任务挤在同一两秒冲出去。
local BG_TIER_DELAY = {
    push_dirty = 2,
    sync_open  = 6,
}
local BG_TIER_DEFAULT = 4

local link_value, link_at = nil, -1

local function now() return os.time() end

local function cooldown()
    if fail_count <= 1 then return COOLDOWN_BASE end
    return math.min(COOLDOWN_BASE * (2 ^ math.min(fail_count - 1, 4)), COOLDOWN_MAX)
end

local function readDefaultRoute()
    local ok, found = pcall(function()
        local f = io.open("/proc/net/route", "r")
        if not f then return nil end
        local hit = false
        for line in f:lines() do
            local iface, dest = line:match("^(%S+)%s+(%S+)")
            if iface and dest == "00000000" and iface ~= "lo" then hit = true; break end
        end
        f:close()
        return hit
    end)
    if ok then return found end
    return nil
end

-- 同步、无网络 IO 地判断「Wi-Fi 有没有连上」：
--   1) NetworkMgr:isConnected()  有 IP 才算连上（KOReader 标准口径）
--   2) isWifiOn() 明确关掉 -> 断
--   3) /proc/net/route 有无默认路由兜底
-- 三种都判不出来时返回 true：不确定就不拦人，让真实请求去自证。
function Reachability.linkUp()
    local t = now()
    if link_value ~= nil and t - link_at >= 0 and t - link_at < LINK_TTL then
        return link_value
    end
    local value
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then
        local okc, connected = pcall(NetworkMgr.isConnected, NetworkMgr)
        if okc and connected then
            value = true
        else
            local okw, wifi_on = pcall(NetworkMgr.isWifiOn, NetworkMgr)
            if okw and wifi_on == false then
                value = false
            else
                value = readDefaultRoute()
            end
        end
    else
        value = readDefaultRoute()
    end
    if value == nil then value = true end
    link_value, link_at = value, t
    return value
end

local function scheduleRetry(seconds)
    if retry_tick then return end
    retry_tick = function()
        retry_tick = nil
        Reachability.probe(true)
    end
    require("ui/uimanager"):scheduleIn(seconds, retry_tick)
end

local function cancelRetry()
    if not retry_tick then return end
    require("ui/uimanager"):unschedule(retry_tick)
    retry_tick = nil
end

-- 后台启动任务排队放行：探测确认在线后，按 key 稳定排序每隔 BG_SPREAD 秒放一个，
-- 而不是同一帧把所有后台任务（推脏行、多源同步、回前台扫盘）全放出去。
-- delay 由本批的序号决定（0/2/4...），与上批无关，避免唤醒后单任务也被累计延后。
local function fireBackground(ok, key, cb, delay)
    local runner = function()
        local ran, err = pcall(cb, ok)
        if not ran then logger.warn("book reachability background task failed", key, err) end
    end
    if ok and delay and delay > 0 then
        -- v5.2 可观测性：排队放行本身此前完全静默，日志看不出削峰有没有生效。
        -- 只在「真的排到延迟槽」时打一条 INFO，0 槽的立即放行不打，避免刷屏。
        logger.info("book bg queue fire", key, "delay", delay, "s")
        require("ui/uimanager"):scheduleIn(delay, runner)
    else
        if ok then
            logger.info("book bg queue fire", key, "delay", 0, "s")
        end
        runner()
    end
end

-- v5.4：把待放行的后台任务按 key 稳定排序，逐档错峰。
-- 档位由 BG_TIER_DELAY 决定（轻的靠前、重的靠后），同序号冲突再加槽位间隔。
-- 无论探测回来（notifyWaiters）还是当轮已就绪（whenBackgroundReady）都走这里，
-- 保证「online TTL 内立即放行」这条旧路径也被削峰。
local function fireBackgroundBatch(ok)
    if next(bg_waiters) == nil then return end
    local keys = {}
    for key in pairs(bg_waiters) do keys[#keys + 1] = key end
    table.sort(keys)
    local pending = bg_waiters
    bg_waiters = {}
    local tier_slot = {}   -- 同一档位内已排的任务数，用于档内再错峰
    for i = 1, #keys do
        local key = keys[i]
        local tier = BG_TIER_DELAY[key] or BG_TIER_DEFAULT
        local delay = 0
        if ok then
            -- 档位为基准延迟；同档多任务时按档内序号再 +2s，封顶避免拖太久。
            local slot = tier_slot[tier] or 0
            tier_slot[tier] = slot + 1
            delay = tier + math.min(slot, BG_SLOT_MAX - 1) * BG_SPREAD
        end
        fireBackground(ok, key, pending[key], delay)
    end
end

local function notifyWaiters(ok)
    local list = {}
    for cb in pairs(waiters) do list[#list + 1] = cb end
    waiters = {}
    for i = 1, #list do
        local ran, err = pcall(list[i], ok)
        if not ran then logger.warn("book reachability waiter failed", err) end
    end
    -- 后台任务按 key 分档错峰放行，顺序可预期、可测。
    fireBackgroundBatch(ok)
end

local function setState(next_state, reason)
    local previous = state
    state = next_state
    if previous ~= next_state then
        -- INFO 级：交日志时能直接看到闸门什么时候翻的脸。
        logger.info("book network state", previous, "->", next_state, reason or "")
    end
end

local function settle(ok, gen)
    if gen ~= nil and gen ~= probe_gen then return end  -- 旧探测回调已作废
    if not probing then return end
    probing = false
    local t = now()
    if ok then
        checked_at, fail_count = t, 0
        setState("online", "probe")
        cancelRetry()
    else
        fail_count = fail_count + 1
        offline_at = t
        setState("offline", "probe")
        scheduleRetry(cooldown())
    end
    notifyWaiters(ok)
end

function Reachability.probe(force)
    if probing then return end
    local t = now()
    if not force then
        if state == "online" and t - checked_at < ONLINE_TTL then return end
        if state == "offline" and t - offline_at < cooldown() then return end
    end
    if not Reachability.linkUp() then
        -- 链路都不在，不用发请求，直接判离线；不排重试——等 network_connected / resume 再探。
        probe_gen = probe_gen + 1
        probing = false
        offline_at = t
        setState("offline", "link_down")
        notifyWaiters(false)
        return
    end
    probe_gen = probe_gen + 1
    local gen = probe_gen
    probing = true
    local index = 1
    local function try()
        if gen ~= probe_gen then return end
        local url = PROBE_URLS[index]
        if not url then
            settle(false, gen)
            return
        end
        index = index + 1
        local launched, err = pcall(function()
            return require("http.request").request({
                url = url,
                method = "HEAD",
                timeout = PROBE_TIMEOUT,
                connect_timeout = PROBE_CONNECT,
                bypass_gate = true,
                cache_ttl = 0,
            }, function(res, probe_err)
                if gen ~= probe_gen then return end
                -- 任意 HTTP 响应都算链路通（404/522 说明链路在，只是上游有问题）。
                if res ~= nil and probe_err == nil then
                    settle(true, gen)
                else
                    try()
                end
            end)
        end)
        if not launched then
            logger.warn("book reachability probe crashed", err)
            try()
        end
    end
    try()
end

-- 是否允许发请求。
--   user_initiated = true 表示用户手点的（下载、手动同步），任何情况都不拦——
--   唯一例外是 Wi-Fi 本身没连上，那时给的是“请先连接 Wi-Fi”，不会再出现
--   “Wi-Fi 明明连着却说网络不可用”这种自相矛盾。
function Reachability.allowed(user_initiated)
    if not Reachability.linkUp() then return false end
    local t = now()
    if state == "online" and t - checked_at < ONLINE_TTL then return true end
    if state == "offline" and t - offline_at < cooldown() then
        if user_initiated then return true end
        return false
    end
    -- unknown / TTL 过期 / 退避已过：放行，后台顺手探一次刷新状态，不阻塞本次请求。
    Reachability.probe()
    return true
end

-- 后台启动任务专用闸门（v5.1）：只在「已确认在线」时才放行。
-- 与 allowed() 的差别：allowed() 在 unknown / TTL 过期 / 退避已过时也放行，
-- 这是为了不误伤用户手点（真实请求自证）；但开机那 0~3 秒 state=unknown，
-- 若后台任务也照此放行，就会一股脑冲出去拖住 KPW1。
--   * linkUp()==false          -> 拒绝（Wi-Fi 没连 / 未关联 AP）
--   * state=="offline" 退避期   -> 拒绝（后台等退避，手点仍走 allowed 放行）
--   * state=="online" 且 TTL 内 -> 放行
--   * unknown / TTL 过期 / 退避已过 -> 触发探测，本轮拒绝，探测回来再错峰放行
-- v5.2 节流日志：backgroundReady 在探测期间会被多个入口反复调用，
-- 同一原因 10 秒内只打一条，既能看到「后台为什么没冲」，又不刷屏。
local last_bg_reason, last_bg_reason_at = nil, -1
local function bgDeny(reason)
    local t = now()
    if reason ~= last_bg_reason or t - last_bg_reason_at >= 10 then
        logger.info("book bg gate hold", reason)
        last_bg_reason, last_bg_reason_at = reason, t
    end
end

function Reachability.backgroundReady()
    if not Reachability.linkUp() then
        -- 链路断开：直接把状态与等待者结清。不走 probe()——它内部会二次读 linkUp()，
        -- 那 2 秒缓存可能还停在 true，导致误发探测请求、且刚挂的后台回调永远悬着。
        probe_gen = probe_gen + 1
        probing = false
        cancelRetry()
        offline_at = now()
        setState("offline", "link_down")
        bgDeny("link_down")
        notifyWaiters(false)
        return false
    end
    local t = now()
    if state == "online" and t - checked_at < ONLINE_TTL then return true end
    if state == "offline" and t - offline_at < cooldown() then
        bgDeny("cooldown")
        return false
    end
    -- unknown / TTL 过期 / 退避已过：本轮不冲，触发一次探测，回来后由 waiter 错峰放行。
    bgDeny("probe_pending")
    Reachability.probe()
    return false
end

-- 后台启动任务的入口：不就绪就把 cb 挂进 bg_waiters，探测确认后逐槽错峰回调。
-- key 用来稳定排序（不同任务按名字排，便于日志/测试预期顺序）；同一 key 只挂一个。
-- cb(ok=true) 表示可以开跑；cb(ok=false) 表示链路断开，本轮放弃（等下次 network_connected/resume）。
function Reachability.whenBackgroundReady(key, cb)
    if type(cb) ~= "function" then return end
    key = tostring(key or "background")
    -- 先挂入队列再判断：链路断开时 backgroundReady 会立即 notifyWaiters(false)，
    -- 若此时本任务还没挂进去，就收不到回调、永远悬着。
    bg_waiters[key] = cb
    if Reachability.backgroundReady() then
        -- v5.4：即便当轮已就绪（online 且 TTL 内），也不再 delay 0 立即放行。
        -- 统一走分档错峰，轻量任务（推脏行 2s）先于重量任务（扫盘 6s），
        -- 避免 state=online 时多个后台入口挤在同一秒冲出去。
        fireBackgroundBatch(true)
    end
    -- 未就绪：留在 bg_waiters；探测回来由 notifyWaiters 统一分档错峰放行。
end

-- 需要在“确认能上网之后”才做事的调用方（首页联网组件、回前台扫盘）用这个。
function Reachability.whenOnline(cb)
    if type(cb) ~= "function" then return end
    -- 先挂入再判断：与 whenBackgroundReady 同理，链路断开时 backgroundReady 会
    -- 立即 notifyWaiters(false)，未挂入的回调会悬空。
    waiters[cb] = true
    if Reachability.backgroundReady() then
        waiters[cb] = nil
        cb(true)
    end
    -- 未就绪：留在 waiters；unknown / TTL过期 / 退避到期时 backgroundReady 已触发探测，
    -- 探测回来由 notifyWaiters 统一回调（调用方自带 stagger，这里不再叠加削峰）。
end

local NETWORK_ERRORS = {
    "timed out", "timeout", "dns resolv", "could not connect",
    "network is unreachable", "no route to host", "network is down",
    "host is unreachable", "connection refused", "网络不可用", "连接超时",
}

local function isNetworkError(err)
    local text = tostring(err or ""):lower()
    for i = 1, #NETWORK_ERRORS do
        if text:find(NETWORK_ERRORS[i], 1, true) then return true end
    end
    return false
end

-- 真实请求失败时被动学习：进入短退避，只压后台请求，用户手点的不受影响。
function Reachability.reportFailure(err)
    if reporting then return end
    if not isNetworkError(err) then return end
    reporting = true
    local t = now()
    fail_count = fail_count + 1
    offline_at = t
    -- 作废旧探测回调：否则在飞探测成功会把刚标记的离线改回来。
    probe_gen = probe_gen + 1
    probing = false
    setState("offline", "request_failed")
    scheduleRetry(cooldown())
    logger.info("book network request failed", tostring(err))
    reporting = false
    notifyWaiters(false)
end

function Reachability.reportSuccess()
    local t = now()
    if state == "online" and t - checked_at < ONLINE_TTL then return end
    checked_at, fail_count = t, 0
    setState("online", "request_ok")
    cancelRetry()
end

-- WiFi 真正连上时由 BookPlugin:onNetworkConnected 调用，清掉退避立刻重探。
function Reachability.reset()
    cancelRetry()
    -- WiFi 刚连上时可能有旧探测在飞：作废它，否则它的失败回调会覆盖新状态。
    probe_gen = probe_gen + 1
    probing = false
    checked_at, offline_at, fail_count = 0, 0, 0
    link_value, link_at = nil, -1
    setState("unknown", "reset")
    Reachability.probe(true)
end

-- 回前台/从休眠唤醒：Wi-Fi 常常是「一直连着、只是外网断过又好了」，
-- 收不到 NetworkConnected 事件，不软复位就会一直卡在 offline。
function Reachability.onResume()
    link_value, link_at = nil, -1
    if state == "offline" and now() - offline_at >= cooldown() then
        cancelRetry()
        probe_gen = probe_gen + 1
        probing = false
        fail_count = 0
        setState("unknown", "resume")
        Reachability.probe(true)
    end
end

-- 半联网标记：链路在（有 IP / 有默认路由），但真实请求刚失败过、还在退避窗口内。
-- 这个状态下用户手点请求仍按 allowed() 放行（不能把人的操作拦掉），
-- 但请求本身必须快速失败：默认 60s 整包 / 40s 连接超时在 KPW1 上就是肉眼可见的假死。
-- 只压这一段的超时，state=unknown（开机第一次）或 online 时一律不动，避免误伤正常下载。
function Reachability.degraded()
    return Reachability.linkUp() and state == "offline"
        and now() - offline_at < cooldown()
end

-- 给顶栏/设置页/日志用的可读状态。
function Reachability.status()
    if not Reachability.linkUp() then return "link_down" end
    return state
end

function Reachability.describe()
    local s = Reachability.status()
    if s == "link_down" then return "Wi-Fi 未连接" end
    if s == "online" then return "网络可用" end
    if s == "offline" then return "网络异常，等待重试" end
    return "网络状态未知"
end

return Reachability
