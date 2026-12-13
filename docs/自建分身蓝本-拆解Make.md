# 自建分身蓝本：拆解 Make（com.amg456.make 3.6.5）跑通的做法

> 目标：只为 `cn.10086.app`（中国移动 ChinaMobile 12.5.9）做多账号会话 + 设备画像管理，自建一套轻量工具，
> 替代 Make（切换 1–15 分钟、易失败、收费）。编译走 GitHub Actions（本机 Windows，无 Mac、无设备编译链）。
> 本文档是对设备上现有 Make 实测拆解后的复刻蓝本，不含 Make 加密配置的逆向内容。

## 一、设备现状（已实测）

- 机型 iPhone12,8 / SE 2 代，A13（arm64e），iOS 18.6.2 (22G100)，Dopamine rootless 半越狱。
- 注入框架已就位：ElleKit 1.2（TweakInject/Loader、libellekit、libhooker、libsubstrate、CydiaSubstrate.framework）。
- 第三方 dylib 目录：`/var/jb/Library/MobileSubstrate/DynamicLibraries`，每个 dylib 配一个 Filter plist 限定目标 bundle。
- 设备内**无**编译链（theos/ldid/clang/ld/swiftc/git 均 not found），也无 curl/python3/lua；所有编译必须在外部 CI 出包后 SSH 推送。
- dpkg-deb 可用，rootless `.deb` 可直接安装；`/var/jb/Applications` 放独立 `.app`。
- SSH：`root@192.168.1.207:22`，密码 `zxcasd`；`mobile` uid501 密码 `zxcasd`。

## 二、Make 的架构（成功要素拆解）

Make 由三部分组成，自建按同样分工复刻：

| 层 | Make 现状 | 自建对应物 | 能否纯独立 APP 完成 |
|---|---|---|---|
| 管理端 | Make.app（GUI/记录/画像）+ 本地 API `127.0.0.1:8081/cmd?fun=` | 独立管理 APP（或电脑 Web 控制台）：记录列表、备份/还原/删除/切换、看当前号 | 是，纯进程，文件层 + 进程启停 |
| 注入 dylib | `make.dylib`，ElleKit 运行时注入 `cn.10086.app`，按记录返回伪装设备值 | 一个轻量 tweak dylib，Filter 只绑 10086，Hook 系统取设备参数的函数 | **否**，必须注入目标进程 |
| 快照模型 | 每条记录 = 一套画像 + data 容器 + 多个 App Group 容器 + 钥匙串项 + 加密偏好 | 记录目录：画像 json + 容器快照 + 钥匙串引用 | 是（文件层），钥匙串项需配合导出导入 |

### 2.1 注入方式结论
- 当前为 enhanced（增强）模式，诊断 `injectedCount 0`：**不改主程序**，由 ElleKit 在进程启动时按 Filter 加载 `make.dylib`。
- `Make.app/TrollFools/` 备了 insert_dylib / optool / ldid / native-loader / ct_bypass，用于黑名单模式或改包注入，是备用通道。
- 主程序二进制内的 `inject`、`MobileSubstrate` 字符串属 10086 自身 SDK 的越狱/反注入检测，并非被插包痕迹。

### 2.2 dylib 链接的框架（Hook 面证据）
Foundation、UIKit、CoreTelephony、CoreLocation、AdSupport、SystemConfiguration、CoreFoundation、
Security、MobileGestalt、CFNetwork；钩子库 CydiaSubstrate / ElleKit / libhooker。

## 三、需要 Hook 的系统 API 清单（指纹层）

> 这些值独立 APP 改不了目标 APP 看到的结果，必须在注入 dylib 内替换。按 Make 画像字段反推。

### 3.1 设备标识
- `UIDevice.identifierForVendor`（IDFV）
- `ASIdentifierManager.advertisingIdentifier`（IDFA）
- OpenUDID、UDID（sysctl `kern.uuid` / IORegistry / MobileGestalt）
- DeviceToken（64 位 hex）、KeychainUUID、SandboxMarker、DeviceSerial、CAID（CaidDisk/CaidMemory/WyCaid）

### 3.2 机型 / 系统 / 硬件
- `UIDevice.model / name / localizedModel`、machineIdentifier、ProductType、DeviceBoard、DeviceColor
- `uname` / `sysctl(hw.machine, hw.model)`、ProductVersion、BuildVersion、UIDevice.systemVersion
- 内存、CPU、GPU、屏幕分辨率、摄像头、电池参数

### 3.3 网络 / SIM / 运营商
- `CTTelephonyNetworkInfo`：subscriberCellularProvider / serviceSubscriberCellularProviders（ISO、MCC、MNC、carrierName、networkType、SIMCount、SIMMode、Slot、PhoneNumber）
- WiFi：SSID、BSSID、MAC、信号；SystemConfiguration 取 WAN IP

### 3.4 位置 / 地区 / 时间
- CoreLocation：经纬度、定位名；LocaleIdentifier、TimeZone、Language、RegionCode
- 电量、时间、UserAgent

### 3.5 容器内持久标识（数据层即可替换）
容器 plist/本地库内已识别：`UUID`、`kShiXunUdid`、`fc_uuidForDevice`、`fc_uuidsOfUserDevices`、`UTDID`、
`OpenUDID`、`CMOSServiceSDKDeviceID`、`com.cmcc.unique.id`、`imei_uuid_sjyyt`、`TYRZDataAid`、
`ASSDKClientInfoKeyString`、UA、`CMCCSystemVersion`，以及 mPaaS/时讯/Assdk/Bugly/GIO/高德/咪咕等 SDK 标识。

## 四、快照数据模型（每份记录目录）

Make 备份目录 `/var/mobile/Media/make/backups/<时间戳>/`：

```
<preference>/          # 画像（Make 加密；自建用明文 json 即可）
  .api-worker
targetDataContainer/cn.10086.app/0/   # Documents / Library / tmp
targetAppGroupContainer/cn.10086.app/0|1|2/   # 多个 App Group 容器
key-references/<sha256>/
  preferences.key.wrapped
  profile-hardware-key.sealed
```

- 钥匙串目标访问组：`U746D2ER88.cn.10086.app`、`group.cmgreenpoint.sharedDefaultsNew`、
  `group.cn.10086.app.Clip`、`group.cn.10086.app.ScreenShareExtension`。
- 自建记录目录建议：`/var/mobile/cmcc-switch/<时间戳>/profile.json | data/ | groups/ | keychain/`。

## 五、Make 慢 / 失败根因 → 自建裁剪项

| Make 现状（耗时/失败点） | 自建做法 |
|---|---|
| 容器全量搬运（每份 57–123M，连可重建缓存一起搬） | 排除 `Library/Caches`、`tmp`、图片/CDN 缓存，只留 Documents + Library/偏好/本地库 |
| 容器重建、UUID 每次换新路径并重新登记 | 直接在原容器上覆盖还原，不重建 bundle/容器路径 |
| 钥匙串按 4 个访问组全量清/导（本次删 24 行） | 只导出/导入目标记录对应的钥匙串项，不全量清空 |
| 飞行模式开关 + 前后公网 IP 核对 | 去掉；如风控要求再做成可选步骤 |
| 23 步串行校验 + 注入回读 | 只保留必要校验：进程已退出、文件落地、画像已写入 |
| 进程占用文件导致失败 | 切换前强退目标进程并确认退出，再读写；还原后再拉起 |
| 半写备份损坏 | 快照先写临时目录，校验完成再原子改名 |

## 六、编译 / 签名 / 安装链路（GitHub CI，无 Mac）

### 6.1 工具链
- theos 跨平台，Linux runner 可交叉编译；现成动作 `Randomblock1/theos-action@v1`（仅 macos/linux runner，Windows 不支持）。
- SDK 来自 `theos/sdks`；rootless 构建 `THEOS_PACKAGE_SCHEME=rootless` / `make package ROOTLESS=1`。
- 架构 `ARCHS=arm64 arm64e`；签名 `TARGET_CODESIGN=ldid`，ldid 生成越狱机接受的 fake signature，**不需要开发者证书**。
- 参考：theos 仓库 `github.com/theos/theos`；教程 `nightwinddev.github.io/Tweak-Tutorial`；实例 `dayanch96/YTMusicUltimate`。

### 6.2 产物与安装
- 注入部分：tweak dylib + Filter plist，打成 rootless `.deb`，`dpkg -i` 装到 `/var/jb/Library/MobileSubstrate/DynamicLibraries`。
- 管理部分：独立 `.app`（theos application 模板）ldid 签名，放 `/var/jb/Applications`；或先复用电脑 Web 控制台（SSH 后端）。
- 出包后经 paramiko SFTP 推送，设备侧安装；设备本身不编译。

### 6.3 兼容性
- Dopamine 对 A12/A13 支持到 iOS 18.7.1；本机 A13 / 18.6.2 在兼容范围。
- 待实测：自建 dylib 能否被 ElleKit 在 iOS 18.6.2 A13 真机加载。

## 七、覆盖边界（务必分清两类限制）

1. **设备维度限制**：同设备能登几个号、风控是否按设备指纹绑定。靠注入 dylib 伪装整套指纹 + 容器/钥匙串隔离绕过——这正是 Mask/佐罗/Make 的做法。
2. **实名/账户维度限制**：一证几户、一号多终端、服务端实名策略。任何本地工具（含 Make）都绕不开，由 10086 服务端决定。

纯独立 APP（不注入）只能做第 1 类里的**数据层**；系统级指纹伪装必须靠注入 dylib。

## 八、分阶段工程计划

### 阶段 1：数据层管理端（不依赖注入，先落地）
- 记录：时间戳命名（`YYYY-MM-DD-HH-mm-ss`）、列表、备份、指定还原、指定删除、查看当前账号。
- 容器快照排除缓存；临时目录原子提交；切换前退进程、还原后拉起。
- 已有雏形：`cmcc_switch.py`（CLI）、`console_server.py`（本地 Web 控制台），真机单号闭环已验证。
- 待补：钥匙串按记录导出/导入；多账号来回切换周期实测。

### 阶段 2：最小注入 dylib（指纹层验证）
- theos 工程 + GitHub Actions workflow；ldid 签名；rootless deb 安装。
- 先 Hook 关键字段：IDFV、IDFA、UDID、机型/系统版本；在设备上确认 dylib 被加载、返回值生效。
- 对照 10086 实际上报，决定还需补哪些标识。

### 阶段 3：补齐与加固
- 运营商/SIM、位置/地区、SDK 持久标识、CAID；钥匙串隔离；画像与记录绑定。
- 精简校验流程，目标切换耗时压到秒级；异常回滚。

## 九、待实测 / 待逆向项（开工前需确认）

- 10086 二进制实际采集并上报哪些系统级标识、上报字段名与频率（Hook 后看日志，或逆向主二进制）。
- 服务端风控是否比对系统指纹、比对强度；换指纹后是否仍判同设备。
- 钥匙串哪些项随账号走、哪些随设备走，按记录隔离的边界。
- 自建 dylib 在 18.6.2 A13 ElleKit 下的加载稳定性。
- 现有 4 条 Make 记录（号码/机型/运营商）明细可作为画像模板参考。
