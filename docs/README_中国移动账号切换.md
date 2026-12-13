# 中国移动 APP 账号会话备份 / 来回切换（仅本机，不全局改机）

- 目标 APP：`cn.10086.app`（中国移动 12.5.9），越狱 iPhone（Dopamine）
- 连接：SSH `root@192.168.1.207`，密码 `zxcasd`
- 备份位置：手机本机 `/var/mobile/CMCC_Switch/profiles/<名称>/`，**不限制备份账号数量**
- 只操作这一个 APP 的数据容器，不动系统、不动其它 APP，不依赖 Mask/佐罗/雷蛇那套全息新机

## 控制器：`cmcc_switch.py`

在电脑上通过 SSH 执行，命令：

| 命令 | 作用 |
| --- | --- |
| `python cmcc_switch.py current` | 查看当前在用账号（登录态 / 手机号 / 掩码） |
| `python cmcc_switch.py list` | 列出所有已存备份，`*` 标记当前在用 |
| `python cmcc_switch.py backup [名称]` | 把当前已登录账号的会话存成快照；省略名称自动用时间戳 `YYYY-MM-DD-HH-mm-ss` |
| `python cmcc_switch.py reset` | 清空成全新未登录环境（退出当前账号，可重新上号） |
| `python cmcc_switch.py restore <名称>` | 还原指定备份，并重新拉起 APP |
| `python cmcc_switch.py delete <名称>` | 删除指定备份 |
| `python cmcc_switch.py kill` / `launch` | 手动结束 / 拉起 APP |

名称规则：字母、数字、`_`、`-`，长度 1–40；不填则用时间戳。

## 图形控制台：`console_server.py`（跑在电脑上，浏览器操作）

不往手机装任何 APP。电脑上启动：

```
python console_server.py
```

浏览器打开 `http://127.0.0.1:8765`，页面显示：

- 当前登录态 / 手机号 / 备份数量
- 备份列表（名称、手机号、大小、备份时间，当前在用行高亮）
- 按钮：立即备份（时间戳命名）、还原指定备份、删除指定备份、还原新环境

后台仍走上面的 SSH 通道；接口：`GET /api/status`、`POST /api/backup`、`POST /api/restore`、`POST /api/delete`、`POST /api/reset`。

## 标准循环流程（对应“备份 → 还原新环境 → 重新上号”）

1. 手机上登录好账号 A，电脑执行 `backup A`（会话快照落本机）。
2. 执行 `reset`，容器会话清空，回到未登录状态。
3. 手机上登录新账号 B，执行 `backup B`。
4. 需要切回 A：`restore A`；需要切回 B：`restore B`。
5. 反复 1–4，快照数量不限。

## 快照包含 / 排除

**纳入快照（会话与身份相关）**

- `Library/Preferences`（偏好、登录令牌、账号信息）
- `Library/Cookies`（会话 Cookie）
- `Library/HTTPStorages`、`Library/Application Support`、`Library/Saved Application State`、`Library/WebKit`
- `Documents`（按账号分库的 user_*.sqlite、userInfo.a 等）
- `Library/file`、`Library/DCPermanentCache`

**排除（可重建缓存，不随快照迁移）**

- `Library/Caches`、`Library/SplashBoard`、`tmp` 及其它遥测/下载缓存

## 已实测验证（2026-12-13）

- 备份当前账号 `13533117716`，快照约 10.35M，240 项。
- `reset` 后：偏好删除、读为未登录、无手机号。
- `restore` 后：回到 `13533117716` 已登录，文件属主全部 `mobile:mobile`，APP 正常拉起。
- 结论：该 APP 登录态存在容器内，**容器直换即可带住会话**；钥匙串里的条目为设备级稳定项，本方案不迁移钥匙串。

## 注意事项

- 切换前脚本会自动结束 APP；若 APP 正在写入数据库，建议先 `kill` 再 `backup`，避免快照到半写状态。
- 备份只迁应用数据，不迁安装包；还原前 APP 必须已安装。
- 若 10086 **服务端**对同一设备/身份证可登录或可管理的号码数量有上限（例如 5 个），这属于服务端策略，本地数据互换无法绕过；本工具只保证本地快照不限量、可随时还原指定备份。
- 钥匙串项未纳入备份；如后续发现某账号还原后仍需补登，再评估钥匙串按账号快照/还原。

## 常见问题（要不要服务器、能不能装成手机 APP、别人为何要设网络/系统版本）

**1. 需要公网服务器吗？**
不需要。本工具在同一局域网内经 SSH 直连手机（192.168.1.207），备份存在手机本机 `/var/mobile/CMCC_Switch`，不经过任何云端。所谓“服务器”只在需要手机脱离局域网、由外部中转下发指令时才用到；本机方案不涉及。

**2. 能不能装成一个带界面的手机 APP？**
原理上可以，但在当前这台 Windows 环境里做不了可安装的原生 iOS APP：需要 macOS + Xcode 编译，再用开发者证书或 AltStore 签名装到手机；而手机本身没有 Python/Node 运行时，强行常驻服务要先 `apt install python3`，稳定性一般。所以当前交付的是“电脑本地 Web 控制台”——浏览器打开即图形界面，功能与手机 APP 一致，且不往手机写额外东西。

**3. Mask / 佐罗 / 雷蛇为什么要设置网络、系统版本、机型、IDFA 等？**
它们做的是**整套设备指纹伪造/分身改机**：同一台手机要伪装成多台“全新设备”，服务端据此判设备是否唯一，所以必须逐项改标识符（机型、系统版本、设备名、UDID/IDFA、MAC/IP、网络环境、时区等）。这也是它们慢、易失败、收费贵的根源。
本工具定位不同：**不改设备指纹，只换这一个 APP 的会话容器**（登录态、Cookie、本地库）。因此不需要、也不该去动系统版本/网络/机型；代价是服务端按设备指纹做的风控不会被解除，账号能上几个仍受 10086 服务端策略约束。
