# -*- coding: utf-8 -*-
"""
目标 APP 账号会话备份 / 切换控制器（运行在电脑上，经 SSH 操作越狱 iPhone）
仅作用于目标 APP，不做全局改机，不触碰其它 APP。

用法:
  python session_switch.py current                 # 查看当前登录账号
  python session_switch.py list                    # 列出已存备份
  python session_switch.py backup [名称]           # 备份当前账号；省略名称则用时间戳
  python session_switch.py reset                  # 清空成全新未登录环境
  python session_switch.py restore <名称>          # 还原指定备份
  python session_switch.py delete <名称>          # 删除指定备份
  python session_switch.py kill                    # 结束目标 APP
  python session_switch.py launch                  # 拉起目标 APP
"""
import paramiko, os, sys, json, time, tempfile, plistlib, re, stat

HOST = "192.168.1.207"
PORT = 22
USER = "root"
PWD  = "zxcasd"
BUNDLE_ID = "cn.10086.app"
EXEC_NAME = "ChinaMobile"
SWITCH_ROOT = "/var/mobile/Switcher"
PROFILE_DIR = SWITCH_ROOT + "/profiles"
STAGING_DIR = SWITCH_ROOT + "/.staging"
REGISTRY = SWITCH_ROOT + "/registry.json"
MOBILE_UID = 501
MOBILE_GID = 501

# 快照纳入的容器相对路径（相对 DATA 目录）：只留会话 / 偏好 / 凭证 / 本地库
INCLUDE = [
    "Library/Preferences",
    "Library/Cookies",
    "Library/HTTPStorages",
    "Library/Application Support",
    "Library/Saved Application State",
    "Library/WebKit",
    "Documents",
    "Library/file",
    "Library/DCPermanentCache",
]
# 明确排除、可重建的缓存/下载/启动图/统计目录（不进快照，还原后自然不残留）
EXCLUDE_DIRS = [
    "Library/Caches",
    "Library/DownloadCenter",
    "Library/SplashBoard",
    "Library/webCache",
    "Library/com.growingio.core",
    "Library/atrack",
]
# 清空时一并删掉的可重建缓存
WIPE_EXTRA = ["Library/Caches"]


def connect():
    cli = paramiko.SSHClient()
    cli.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    cli.connect(HOST, port=PORT, username=USER, password=PWD, timeout=10,
                allow_agent=False, look_for_keys=False)
    return cli


def run(cli, cmd, quiet=False):
    _, o, e = cli.exec_command(cmd, timeout=120)
    out = o.read().decode("utf-8", "replace")
    err = e.read().decode("utf-8", "replace")
    code = o.channel.recv_exit_status()
    if not quiet and (out.strip() or err.strip()):
        sys.stdout.write(out)
        if err.strip():
            sys.stderr.write("\n[stderr]\n" + err)
    return code, out, err


def resolve_data_dir(cli):
    """按 bundle id 解析 APP 数据容器路径（设备端 grep，避免逐个 SFTP 打开 plist）。"""
    base = "/var/mobile/Containers/Data/Application"
    code, out, err = run(
        cli,
        f"grep -l '{BUNDLE_ID}' {base}/*/.com.apple.mobile_container_manager.metadata.plist 2>/dev/null",
        quiet=True,
    )
    for line in out.splitlines():
        line = line.strip()
        if line:
            return os.path.dirname(line)
    # 兜底：SFTP 逐个解析
    sf = cli.open_sftp()
    found = None
    for uuid in sf.listdir(base):
        mp = f"{base}/{uuid}/.com.apple.mobile_container_manager.metadata.plist"
        try:
            with sf.open(mp, "rb") as f:
                m = plistlib.load(f)
            if m.get("MCMMetadataIdentifier") == BUNDLE_ID:
                found = f"{base}/{uuid}"
                break
        except Exception:
            pass
    sf.close()
    if not found:
        raise RuntimeError(f"未找到 {BUNDLE_ID} 的数据容器")
    return found


def read_active_account(cli, data_dir):
    """从偏好 plist 读取当前登录手机号；返回 dict(phone, masked, logged_in)。"""
    sf = cli.open_sftp()
    info = {"phone": "", "masked": "", "logged_in": False}
    prefs = f"{data_dir}/Library/Preferences/{BUNDLE_ID}.plist"
    try:
        with sf.open(prefs, "rb") as f:
            raw = f.read()
        pl = plistlib.loads(raw)
        for k in ("UserPhone", "theUserAccountID", "kHNCaiYunUserPhone", "ASSDKUserIdKeyString"):
            v = pl.get(k)
            if v and re.fullmatch(r"1\d{10}", str(v)):
                info["phone"] = str(v)
                break
    except Exception as e:
        sys.stderr.write(f"读取偏好失败: {e}\n")
    # userInfo.a 里的掩码账号与登录态
    ui = f"{data_dir}/Documents/userInfo.a"
    try:
        with sf.open(ui, "rb") as f:
            raw = f.read()
        u = plistlib.loads(raw)
        info["masked"] = str(u.get("username", ""))
        info["logged_in"] = bool(u.get("isLogin", False))
    except Exception:
        pass
    sf.close()
    return info


def read_device_ids(cli, data_dir):
    """抽取容器内持久化设备标识（数据层即可替换），供指纹层对照。"""
    ids = {}
    sf = cli.open_sftp()
    prefs = f"{data_dir}/Library/Preferences/{BUNDLE_ID}.plist"
    id_keys = ("UUID", "kShiXunUdid", "fc_uuidForDevice", "UTDID", "OpenUDID",
               "CMOSServiceSDKDeviceID", "com.cmcc.unique.id", "imei_uuid_sjyyt",
               "TYRZDataAid", "DeviceSerial", "IDFV", "IDFA")
    try:
        with sf.open(prefs, "rb") as f:
            pl = plistlib.loads(f.read())
        for k in id_keys:
            if pl.get(k):
                ids[k] = str(pl[k])
    except Exception:
        pass
    sf.close()
    return ids


def kill_app(cli):
    run(cli, f"killall {EXEC_NAME} 2>/dev/null", quiet=True)
    # 确认进程已退出，最多等 3 秒，避免文件占用导致打包/还原失败
    for _ in range(6):
        time.sleep(0.5)
        code, out, _ = run(cli, f"ps -e -o comm= 2>/dev/null | grep -x '{EXEC_NAME}'", quiet=True)
        if not out.strip():
            return
    sys.stderr.write("警告：目标进程未能完全退出\n")


def launch_app(cli):
    run(cli, f"uiopen --bundleid {BUNDLE_ID}", quiet=True)


def load_registry(cli):
    sf = cli.open_sftp()
    try:
        with sf.open(REGISTRY, "rb") as f:
            return json.load(f)
    except Exception:
        return {"profiles": []}
    finally:
        sf.close()


def save_registry(cli, reg):
    sf = cli.open_sftp()
    run(cli, f"mkdir -p {PROFILE_DIR}", quiet=True)
    with sf.open(REGISTRY, "w") as f:
        f.write(json.dumps(reg, ensure_ascii=False, indent=2))
    sf.close()


def valid_name(name):
    return bool(re.fullmatch(r"[A-Za-z0-9_\-]{1,40}", name))


def cmd_current(cli, _):
    d = resolve_data_dir(cli)
    a = read_active_account(cli, d)
    print(f"容器: {d}")
    print(f"登录态: {'已登录' if a['logged_in'] else '未登录'}")
    print(f"手机号: {a['phone'] or '未知'}  掩码: {a['masked'] or '-'}")


def cmd_list(cli, _):
    reg = load_registry(cli)
    if not reg["profiles"]:
        print("（暂无备份）")
        return
    active = read_active_account(cli, resolve_data_dir(cli))
    active_phone = active["phone"]
    print(f"{'':2}{'名称':<22}{'手机号':<14}{'大小':>10}  备份时间")
    for p in reg["profiles"]:
        mark = "*" if p.get("phone") == active_phone else " "
        print(f"{mark} {p['name']:<22}{p.get('phone',''):<14}{p.get('size',0)/1024:>9.1f}K  {p.get('created','')}")
    print("* = 当前在用账号")


def cmd_delete(cli, args):
    if not args:
        print("用法: delete <名称>"); return
    name = args[0]
    reg = load_registry(cli)
    prof = next((x for x in reg["profiles"] if x["name"] == name), None)
    if not prof:
        print(f"备份不存在: {name}"); return
    run(cli, f"rm -rf '{PROFILE_DIR}/{name}'", quiet=True)
    reg["profiles"] = [x for x in reg["profiles"] if x["name"] != name]
    save_registry(cli, reg)
    print(f"已删除备份: {name}（手机号 {prof.get('phone','')}）")


def cmd_backup(cli, args):
    # 未指定名称时，自动用当前时间戳命名：YYYY-MM-DD-HH-mm-ss
    name = args[0] if args else time.strftime("%Y-%m-%d-%H-%M-%S")
    if not valid_name(name):
        print("名称只能用字母/数字/_/-，长度 1-40"); return
    d = resolve_data_dir(cli)
    acc = read_active_account(cli, d)
    ids = read_device_ids(cli, d)
    kill_app(cli)

    staging = f"{STAGING_DIR}/{name}"
    pdir = f"{PROFILE_DIR}/{name}"
    run(cli, f"rm -rf '{staging}' && mkdir -p '{staging}'", quiet=True)
    tar = f"{staging}/container.tar"

    rel = " ".join(f"'{x}'" for x in INCLUDE)
    code, out, err = run(cli, f"tar -cpf {tar} -C {d} {rel}")
    if code != 0:
        run(cli, f"rm -rf '{staging}'", quiet=True)
        print("打包失败:", err); return

    # 校验归档可读，避免半写备份进入正式目录
    code, _, err = run(cli, f"tar -tf '{tar}' >/dev/null", quiet=True)
    if code != 0:
        run(cli, f"rm -rf '{staging}'", quiet=True)
        print("归档校验失败:", err); return

    # 记录元数据
    meta = {
        "name": name,
        "phone": acc["phone"],
        "masked": acc["masked"],
        "logged_in": acc["logged_in"],
        "data_dir": d,
        "bundle_id": BUNDLE_ID,
        "included": INCLUDE,
        "device_ids": ids,
        "created": time.strftime("%Y-%m-%d %H:%M:%S"),
    }
    sf = cli.open_sftp()
    with sf.open(f"{staging}/meta.json", "w") as f:
        f.write(json.dumps(meta, ensure_ascii=False, indent=2))
    size = sf.stat(tar).st_size
    sf.close()

    # 原子提交：校验通过后再 mv 到正式目录（同名先清旧）
    run(cli, f"mkdir -p '{PROFILE_DIR}'", quiet=True)
    run(cli, f"rm -rf '{pdir}'", quiet=True)
    code, _, err = run(cli, f"mv '{staging}' '{pdir}'", quiet=True)
    if code != 0:
        run(cli, f"rm -rf '{staging}'", quiet=True)
        print("提交失败:", err); return
    run(cli, f"rm -rf '{STAGING_DIR}'", quiet=True)

    reg = load_registry(cli)
    reg["profiles"] = [x for x in reg["profiles"] if x["name"] != name]
    meta["size"] = size
    reg["profiles"].append(meta)
    save_registry(cli, reg)

    print(f"已备份: {name}  手机号={acc['phone'] or '未知'}  大小={size/1024:.1f}K")


def wipe_container(cli, d):
    """清空纳入路径与缓存，保留容器根与 metadata。"""
    for rel in INCLUDE + WIPE_EXTRA:
        run(cli, f"rm -rf '{d}/{rel}'", quiet=True)
    # 重建必要空目录
    for rel in INCLUDE:
        run(cli, f"mkdir -p '{d}/{rel}'", quiet=True)


def cmd_reset(cli, _):
    d = resolve_data_dir(cli)
    kill_app(cli)
    wipe_container(cli, d)
    # 修正属主
    run(cli, f"chown -R {MOBILE_UID}:{MOBILE_GID} '{d}'", quiet=True)
    print("已还原为全新未登录环境（缓存与会话已清空）。")


def cmd_restore(cli, args):
    if not args:
        print("用法: restore <名称>"); return
    name = args[0]
    reg = load_registry(cli)
    prof = next((x for x in reg["profiles"] if x["name"] == name), None)
    if not prof:
        print(f"备份不存在: {name}"); return
    d = resolve_data_dir(cli)
    kill_app(cli)
    wipe_container(cli, d)

    tar = f"{PROFILE_DIR}/{name}/container.tar"
    code, out, err = run(cli, f"tar -xpf {tar} -C {d}")
    if code != 0:
        print("还原失败:", err); return
    run(cli, f"chown -R {MOBILE_UID}:{MOBILE_GID} '{d}'", quiet=True)

    acc = read_active_account(cli, d)
    print(f"已还原备份: {name}")
    print(f"登录态: {'已登录' if acc['logged_in'] else '未登录'}  手机号: {acc['phone'] or '未知'}")
    launch_app(cli)
    print("已拉起 APP，请在手机上确认账号。")


def cmd_kill(cli, _):
    kill_app(cli); print("已结束目标 APP。")


def cmd_launch(cli, _):
    launch_app(cli); print("已拉起目标 APP。")


COMMANDS = {
    "current": cmd_current,
    "list": cmd_list,
    "backup": cmd_backup,
    "reset": cmd_reset,
    "restore": cmd_restore,
    "delete": cmd_delete,
    "kill": cmd_kill,
    "launch": cmd_launch,
}


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS:
        print(__doc__); return
    cli = connect()
    try:
        COMMANDS[sys.argv[1]](cli, sys.argv[2:])
    finally:
        cli.close()


if __name__ == "__main__":
    main()
