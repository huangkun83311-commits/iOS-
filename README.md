# iOS- · 中国移动 APP 多账号会话 / 画像切换工具

只为 `cn.10086.app`（ChinaMobile）服务：备份会话、指定还原、来回切换，并配合注入 dylib 隔离设备画像，
目标是在一台越狱机上挂多个号、不被设备维度限制卡住。不做全局改机，不触碰其它 APP。

## 目录结构

```
manager/                      # 管理端（跑在电脑上，经 SSH 操作越狱 iPhone，数据层）
  cmcc_switch.py              #   CLI：current/list/backup/restore/delete/reset/kill/launch
  console_server.py           #   本地 Web 控制台：127.0.0.1:8765
tweak/                        # 注入 dylib（theos 工程，GitHub Actions 交叉编译，指纹层）
  CMCCSwitchTweak.xm          #   Hook UIDevice / ASIdentifierManager 等，读本机画像返回
  CMCCSwitchTweak.plist       #   Filter，仅绑定 cn.10086.app
  Makefile                    #   rootless 打包
  control                     #   包元信息
.github/workflows/build.yml   # 编译流水线：theos + ldid 签名，产出 rootless .deb 并上传
docs/                         # 拆解蓝本与使用说明
```

## 两层分工

| 层 | 作用 | 实现位置 |
|---|---|---|
| 数据层 | 容器快照（偏好/Cookies/HTTPStorages/本地库/Documents）、进程启停、记录管理 | `manager/`，纯文件操作，不注入 |
| 指纹层 | 进 10086 进程，返回伪装的 IDFV/IDFA/机型/系统版本等设备值 | `tweak/`，ElleKit 运行时加载 |

> 纯独立 APP 改不了目标进程看到的系统指纹；绕设备限制必须配这个注入 dylib（与 Mask/佐罗/Make 同思路）。

## 构建与安装

1. 推送代码到 `main` 分支，GitHub Actions 自动用 theos 交叉编译，ldid 生成越狱机接受的签名，
   无需开发者证书。
2. 在 Actions 产物 `cmccswitch-deb` 下载 `.deb`。
3. 经 SSH 推到设备安装：

```sh
dpkg -i /var/mobile/CMCC_Switch/debs/CMCCSwitchTweak.deb
killall ChinaMobile
```

设备为 Dopamine rootless（A13 / iOS 18.6.2），ElleKit 已就位。

## 管理端用法

```sh
python manager/cmcc_switch.py current            # 查看当前登录账号
python manager/cmcc_switch.py list                # 备份列表
python manager/cmcc_switch.py backup [名称]       # 备份；省略名称用时间戳 YYYY-MM-DD-HH-mm-ss
python manager/cmcc_switch.py restore <名称>      # 还原指定备份
python manager/cmcc_switch.py delete <名称>       # 删除指定备份
python manager/cmcc_switch.py reset               # 清空成未登录环境

python manager/console_server.py                  # 浏览器打开 http://127.0.0.1:8765
```

## 边界说明

- **设备维度限制**（同设备可登几个号、设备指纹绑定）：靠注入 dylib 伪装指纹 + 容器/钥匙串隔离绕过。
- **实名/账户维度限制**（一证几户、一号多终端）：由 10086 服务端决定，任何本地工具都绕不开。

## 当前进度

- [x] 阶段 1：数据层 CLI / Web 控制台，单号备份-清空-还原闭环已真机验证（快照已排除 55M 可重建缓存）。
- [ ] 阶段 2：最小注入 dylib 真机加载验证，按 10086 实际上报补齐 Hook 字段。
- [ ] 阶段 3：运营商/SIM、位置/地区、SDK 持久标识、钥匙串按记录隔离。
