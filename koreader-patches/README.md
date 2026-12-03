# KOReader 侧补丁（自维护，不等上游）

适用范围：KPW1 / KOReader v2026.07.2。月读侧的 v5.4 全链移植在另一个分支，本目录只放 **KOReader 本体** 的两处修复。

## 修什么

| 编号 | 文件 | 改动 | 解决什么 |
|---|---|---|---|
| A | `frontend/device/kindle/device.lua` | `NetworkMgr.isConnected` 加默认路由判定 | 半联网（Wi-Fi 关联在、IP 在、外网不通）时判为断网，让月读闸门拦住请求，不再等满 60s 超时 × 重试 |
| B | `frontend/ui/uimanager.lua` | `widgetInvert` 加 `not widget.dimen` 守卫 | 休眠唤醒瞬间触摸事件先于 widget relayout 到达时，避免主循环无保护地崩进程 |

A 用的 `NetworkMgr:hasDefaultRoute()` 是 KOReader 上游已有的函数（`frontend/ui/network/manager.lua`，用 `socket:setpeername` 查本地路由表，**不发任何探测包**），pocketbook 平台早就在用，Kindle 只是没接上。

## 直接用一条命令（不需要上传文件）

粘贴到设备的 SSH / kterm：

```sh
D=/mnt/us/koreader/frontend/device/kindle/device.lua; M=/mnt/us/koreader/frontend/ui/network/manager.lua; U=/mnt/us/koreader/frontend/ui/uimanager.lua; if grep -q '^    NetworkMgr.isConnected = NetworkMgr.ifHasAnAddress$' "$D" && grep -q 'function NetworkMgr:hasDefaultRoute' "$M"; then [ -f "$D.bak-kpw1-20261204" ] || cp "$D" "$D.bak-kpw1-20261204"; sed -i 's|^    NetworkMgr.isConnected = NetworkMgr.ifHasAnAddress$|    NetworkMgr.isConnected = function(self) if not NetworkMgr:ifHasAnAddress() then return false end local ok, has = pcall(NetworkMgr.hasDefaultRoute, NetworkMgr) if not ok or has == nil then return true end return has end|' "$D"; echo "✓ A applied"; fi; if [ "$(awk '/^function UIManager:widgetInvert/{f=1} f && /if not widget then return end/{c++} f && /^end/{exit} END{print c+0}' "$U")" = "1" ]; then [ -f "$U.bak-kpw1-20261204" ] || cp "$U" "$U.bak-kpw1-20261204"; sed -i '/^function UIManager:widgetInvert/,/^end/ s|if not widget then return end|if not widget or not widget.dimen then return end|' "$U"; echo "✓ B applied"; fi; grep -n 'NetworkMgr.isConnected =\|if not widget or not widget.dimen then return end' "$D" "$U"
```

成功时打印两行 `✓ A applied` / `✓ B applied`，最后列出两处改动后的代码行。没有任何 `✓` 说明已经打过或版本不匹配。

如果 A 没打上（设备 KOReader 没有 `hasDefaultRoute`），B 仍会打上——这两项彼此独立。

## 用脚本（已上传到设备时）

```sh
KO=/mnt/us/koreader sh /path/to/apply.sh
```

脚本带前置检查、独立备份、后置验证与单项回滚；重复执行不会重复修改；缺 `hasDefaultRoute` 时跳过 A 但继续 B，退出码 2。

## 生效与回滚

重启 KOReader 生效。

```sh
cp /mnt/us/koreader/frontend/device/kindle/device.lua.bak-kpw1-20261204 /mnt/us/koreader/frontend/device/kindle/device.lua
cp /mnt/us/koreader/frontend/ui/uimanager.lua.bak-kpw1-20261204 /mnt/us/koreader/frontend/ui/uimanager.lua
```

## 验证

1. 半联网（Wi-Fi 连着但外网不通）触发任一书源请求：应看到「网络不可用，请先连接 Wi-Fi」提示，而不是无提示地卡住。
2. 多次休眠唤醒：不应再出现 `uimanager.lua ... widgetInvert ... dimen (a nil value)` 崩溃。

## 已本地验证

在模拟 KOReader 树上验证过：

- 首次执行：A、B 各只改 1 行（`diff` 各 4 行）
- 重复执行：两项均跳过，文件不变
- 移除 `hasDefaultRoute` 模拟旧版：A 跳过且 `device.lua` 未改动，B 仍应用
- 补丁后的两个文件均通过 Lua 语法编译校验

## 局限

A 只补回「链路判定」这一层，让 0.8.4 现成的裸闸门重新生效。它不能替代月读侧的失败退避、多源错峰、同步节流与 waiting 自检——那些在 `perf/0.8.4-v54-port` 分支里。
