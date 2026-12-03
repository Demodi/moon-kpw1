#!/bin/sh
# ============================================================
# KPW1 · KOReader 侧补丁（上游不收就自己维护）
# ------------------------------------------------------------
# 两处修复：
#   A. Kindle 的 NetworkMgr.isConnected 加上默认路由判定
#      - 上游已有 NetworkMgr:hasDefaultRoute()（manager.lua，用
#        socket:setpeername 查本地路由表，不发任何探测包），
#        pocketbook 平台早已使用；Kindle 只是没接上。
#      - 改后：半联网（Wi-Fi 关联在、IP 在、外网不通）判为断网，
#        月读 fetch.lua 的闸门就能拦住请求，不再等满 60s 超时。
#   B. UIManager:widgetInvert 加 dimen 判空
#      - 休眠唤醒瞬间触摸事件可能先于 widget relayout 到达，
#        widget.dimen 为 nil 会让主循环无 xpcall 兜底直接崩进程。
#
# 用法（在设备的 SSH / kterm 里直接粘贴，不需要上传本文件）：见 README.md
# 若已把本文件传到设备：
#     KO=/mnt/us/koreader sh /mnt/us/koreader-patches/apply.sh
#
# 设计：先检查再修改；任一前置条件不满足就跳过该项，绝不写坏文件。
#       每项独立备份，可单独回滚。
# ============================================================
set -e

KO="${KO:-/mnt/us/koreader}"
D="$KO/frontend/device/kindle/device.lua"
M="$KO/frontend/ui/network/manager.lua"
U="$KO/frontend/ui/uimanager.lua"
BAK=".bak-kpw1-20261204"

[ -f "$D" ] || { echo "✗ 找不到 $D"; exit 1; }
[ -f "$M" ] || { echo "✗ 找不到 $M"; exit 1; }
[ -f "$U" ] || { echo "✗ 找不到 $U"; exit 1; }

changed=0
abnormal=0

# ---------- A · Kindle 链路判定 ----------
target='^    NetworkMgr.isConnected = NetworkMgr.ifHasAnAddress$'
if grep -q "$target" "$D"; then
    if ! grep -q 'function NetworkMgr:hasDefaultRoute' "$M"; then
        echo "✗ A 跳过：该 KOReader 没有 hasDefaultRoute（版本不符），device.lua 未改动"
        abnormal=1
    else
    [ -f "$D$BAK" ] || cp "$D" "$D$BAK"
    sed -i 's|^    NetworkMgr.isConnected = NetworkMgr.ifHasAnAddress$|    NetworkMgr.isConnected = function(self) if not NetworkMgr:ifHasAnAddress() then return false end local ok, has = pcall(NetworkMgr.hasDefaultRoute, NetworkMgr) if not ok or has == nil then return true end return has end|' "$D"
    grep -q 'hasDefaultRoute' "$D" || { cp "$D$BAK" "$D"; echo "✗ A 补丁未生效，已回滚"; exit 4; }
    echo "✓ A 已应用：Kindle isConnected 加入默认路由判定"
    changed=1
    fi
else
    echo "· A 跳过：目标行不存在（已打过补丁或版本不同）"
fi

# ---------- B · widgetInvert 判空 ----------
has_guard=$(awk '/^function UIManager:widgetInvert/{f=1} f && /if not widget or not widget.dimen then return end/{c=1} f && /^end/{exit} END{print c+0}' "$U")
has_plain=$(awk '/^function UIManager:widgetInvert/{f=1} f && /if not widget then return end/{c++} f && /^end/{exit} END{print c+0}' "$U")
if [ "$has_guard" = "1" ]; then
    echo "· B 跳过：已存在 dimen 判空"
elif [ "$has_plain" = "1" ]; then
    [ -f "$U$BAK" ] || cp "$U" "$U$BAK"
    sed -i '/^function UIManager:widgetInvert/,/^end/ s|if not widget then return end|if not widget or not widget.dimen then return end|' "$U"
    grep -q 'if not widget or not widget.dimen then return end' "$U" || { cp "$U$BAK" "$U"; echo "✗ B 补丁未生效，已回滚"; exit 5; }
    echo "✓ B 已应用：widgetInvert 加入 dimen 判空"
    changed=1
else
    echo "✗ B 跳过：函数入口匹配 $has_plain 处（应为 1），uimanager.lua 未改动"
fi

echo
if [ "$changed" = "0" ]; then
    echo "没有任何改动。重启 KOReader 后生效（若已有改动则无需重启）。"
else
    echo "重启 KOReader 生效。"
fi
echo "回滚 A: cp \"$D$BAK\" \"$D\""
echo "回滚 B: cp \"$U$BAK\" \"$U\""
[ "$abnormal" = "0" ] || exit 2
