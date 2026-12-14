// SwitchHelper.m
// root 特权快照助手：监听本地 Unix socket，接收壳 APP 的 JSON 命令，
// 完成容器快照的备份 / 还原 / 删除 / 列出 / 当前账号 / 杀进程 / 拉起。
// 规则与管理端 CLI 对齐：INCLUDE/EXCLUDE 打包、staging 原子提交、tar 校验、chown 属主。

#import <Foundation/Foundation.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/wait.h>
#import <sys/stat.h>
#import <unistd.h>
#import <stdlib.h>
#import <stdio.h>
#import <string.h>
#import <fcntl.h>
#import <errno.h>

static NSString * const kBundleId   = @"cn.10086.app";
static NSString * const kExecName   = @"ChinaMobile";
static void helper_log(NSString *msg);
static NSString * const kSwitchRoot = @"/var/mobile/Switcher";
static NSString * const kProfileDir = @"/var/mobile/Switcher/profiles";
static NSString * const kStagingDir = @"/var/mobile/Switcher/.staging";
static NSString * const kActiveDir  = @"/var/mobile/Switcher/active";
static NSString * const kRelProfile = @"Documents/.session/profile.json";
static NSString * const kRelKeychain = @"Documents/.session/keychain.json";
static NSString * const kRelCmd     = @"Documents/.session/cmd.json";
static NSString * const kRelCmdResult = @"Documents/.session/cmd.result.json";
static NSString * const kRegistry   = @"/var/mobile/Switcher/registry.json";
static NSString * const kSockPath   = @"/var/mobile/Switcher/helper.sock";
static const int kMobileUid = 501;
static const int kMobileGid = 501;
// 注入 dylib 路径（与 TweakInject 目录一致）；拉起目标进程时经 DYLD_INSERT_LIBRARIES 加载。
static NSString * const kDylibPath  = @"/var/jb/Library/MobileSubstrate/DynamicLibraries/SessionSwitchTweak.dylib";

// 目标 APP 关联的 App Group 共享容器标识（metadata MCMMetadataIdentifier）。
static NSArray<NSString *> *GROUP_IDS(void) {
    return @[
        @"group.cmgreenpoint.sharedDefaultsNew",
        @"group.cn.10086.app.Clip",
        @"group.cn.10086.app.ScreenShareExtension",
    ];
}

// 纳入快照的容器相对路径（会话 / 偏好 / 凭证 / 本地库）
static NSArray<NSString *> *INCLUDE(void) {
    return @[
        @"Library/Preferences",
        @"Library/Cookies",
        @"Library/HTTPStorages",
        @"Library/Application Support",
        @"Library/Saved Application State",
        @"Library/WebKit",
        @"Documents",
        @"Library/file",
        @"Library/DCPermanentCache",
    ];
}
// 清空时一并删掉、可重建的缓存目录
static NSArray<NSString *> *WIPE_EXTRA(void) {
    return @[@"Library/Caches"];
}

#pragma mark - shell

static int sh(NSString *cmd) {
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        execl("/var/jb/usr/bin/sh", "sh", "-c", [cmd UTF8String], (char *)NULL);
        _exit(127);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static NSString *sh_out(NSString *cmd) {
    int pipefd[2];
    if (pipe(pipefd) != 0) return @"";
    pid_t pid = fork();
    if (pid < 0) { close(pipefd[0]); close(pipefd[1]); return @""; }
    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        close(pipefd[1]);
        execl("/var/jb/usr/bin/sh", "sh", "-c", [cmd UTF8String], (char *)NULL);
        _exit(127);
    }
    close(pipefd[1]);
    NSMutableData *d = [NSMutableData data];
    char buf[1024];
    ssize_t n;
    while ((n = read(pipefd[0], buf, sizeof(buf))) > 0) [d appendBytes:buf length:n];
    close(pipefd[0]);
    waitpid(pid, NULL, 0);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

#pragma mark - 容器 / 账号

static NSString *resolveDataDir(void) {
    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSString *out = sh_out([NSString stringWithFormat:
        @"/var/jb/usr/bin/grep -l '%@' %@/*/.com.apple.mobile_container_manager.metadata.plist 2>/dev/null",
        kBundleId, base]);
    for (NSString *line in [out componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length) return [t stringByDeletingLastPathComponent];
    }
    return nil;
}

static BOOL looksLikePhone(NSString *s) {
    if (s.length != 11) return NO;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    return [s rangeOfCharacterFromSet:digits.invertedSet].location == NSNotFound && [s hasPrefix:@"1"];
}

// 按 metadata 标识解析目标 APP 的 App Group 共享容器目录（UUID 随重装可能变化，故动态匹配）。
static NSArray<NSString *> *resolveGroupDirs(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSString *base = @"/var/mobile/Containers/Shared/AppGroup";
    for (NSString *g in GROUP_IDS()) {
        NSString *m = sh_out([NSString stringWithFormat:
            @"grep -l '%@' %@/*/.com.apple.mobile_container_manager.metadata.plist 2>/dev/null", g, base]);
        for (NSString *line in [m componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length) {
                NSString *dir = [t stringByDeletingLastPathComponent];
                if (![out containsObject:dir]) [out addObject:dir];
            }
        }
    }
    return out;
}

// 清空共享容器内的会话/缓存内容，但保留目录与 metadata.plist 本身。
static void wipeGroupContents(NSString *dir) {
    if (!dir.length) return;
    NSArray *keep = @[@".com.apple.mobile_container_manager.metadata.plist"];
    NSString *list = sh_out([NSString stringWithFormat:@"ls -1A '%@'", dir]);
    for (NSString *name in [list componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!t.length || [keep containsObject:t]) continue;
        sh([NSString stringWithFormat:@"rm -rf '%@/%@'", dir, t]);
    }
}

static NSData *sh_raw(NSString *cmd) {
    int pipefd[2];
    if (pipe(pipefd) != 0) return nil;
    pid_t pid = fork();
    if (pid < 0) { close(pipefd[0]); close(pipefd[1]); return nil; }
    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        close(pipefd[1]);
        execl("/var/jb/usr/bin/sh", "sh", "-c", [cmd UTF8String], (char *)NULL);
        _exit(127);
    }
    close(pipefd[1]);
    NSMutableData *d = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = read(pipefd[0], buf, sizeof(buf))) > 0) [d appendBytes:buf length:n];
    close(pipefd[0]);
    waitpid(pid, NULL, 0);
    return d.length ? d : nil;
}

static NSDictionary *readPlistFile(NSString *path, NSString **diag) {
    // 文件访问由 shell 子进程完成：主进程受 EPERM 限制打不开其它容器，
    // 子进程可正常读取，主进程只在内存里解析 plist。
    NSData *d = sh_raw([NSString stringWithFormat:@"cat '%@'", path]);
    if (!d) { if (diag) *diag = @"cat_nil"; return nil; }
    if (diag) *diag = [NSString stringWithFormat:@"bytes=%lu", (unsigned long)d.length];
    NSError *err = nil;
    id o = [NSPropertyListSerialization propertyListWithData:d options:NSPropertyListImmutable format:NULL error:&err];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

static NSDictionary *readAccount(NSString *dir) {
    NSMutableDictionary *info = [@{
        @"account": @"", @"masked": @"", @"loggedIn": @NO,
    } mutableCopy];
    if (!dir) return info;
    NSString *prefs = [dir stringByAppendingPathComponent:
                       [NSString stringWithFormat:@"Library/Preferences/%@.plist", kBundleId]];
    NSString *prefsDiag = @"";
    NSDictionary *pl = readPlistFile(prefs, &prefsDiag);
    for (NSString *k in @[@"UserPhone", @"kHNCaiYunUserPhone", @"theUserAccountID", @"ASSDKUserIdKeyString"]) {
        NSString *v = [pl[k] description];
        if (looksLikePhone(v)) { info[@"account"] = v; break; }
    }
    NSString *ui = [dir stringByAppendingPathComponent:@"Documents/userInfo.a"];
    NSString *uiDiag = @"";
    NSDictionary *u = readPlistFile(ui, &uiDiag);
    if (u) {
        info[@"masked"] = [u[@"username"] description] ?: @"";
        info[@"loggedIn"] = @([u[@"isLogin"] boolValue]);
    }
    helper_log([NSString stringWithFormat:@"readAccount prefs=%@[%@] ui=%@[%@] acct=%@ masked=%@",
                pl ? @"ok" : @"nil", prefsDiag, u ? @"ok" : @"nil", uiDiag,
                info[@"account"] ?: @"", info[@"masked"] ?: @""]);
    return info;
}

#pragma mark - 画像（随快照存取，供注入 dylib 读取）

static NSString *profilePath(NSString *dir) {
    return [dir stringByAppendingPathComponent:kRelProfile];
}

static NSDictionary *readProfileJSON(NSString *dir) {
    NSData *d = sh_raw([NSString stringWithFormat:@"cat '%@'", profilePath(dir)]);
    if (!d) return nil;
    NSError *err = nil;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:&err];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

static void writeProfileJSON(NSString *dir, NSDictionary *profile) {
    if (!profile.count) return;
    NSData *d = [NSJSONSerialization dataWithJSONObject:profile options:0 error:nil];
    NSString *b64 = [d base64EncodedStringWithOptions:0];
    NSString *path = profilePath(dir);
    sh([NSString stringWithFormat:@"mkdir -p '%@/Documents/.session'", dir]);
    sh([NSString stringWithFormat:@"echo '%@' | base64 -d > '%@'", b64, path]);
    sh([NSString stringWithFormat:@"chown -R %d:%d '%@/Documents/.session'", kMobileUid, kMobileGid, dir]);
}

#pragma mark - 画像确定性派生

static uint32_t g_pseed = 0;
static void pseed_with(NSString *s) {
    uint32_t h = 5381;
    const char *c = s.UTF8String;
    if (c) while (*c) { h = ((h << 5) + h) ^ (uint8_t)*c++; }
    g_pseed = h ?: 1;
}
static uint32_t prnd(void) { g_pseed = g_pseed * 1103515245u + 12345u; return g_pseed & 0x7fffffff; }
static uint32_t prnd_n(uint32_t n) { return n ? prnd() % n : 0; }

static NSString *p_randUUID(void) {
    u_int8_t b[16];
    for (int i = 0; i < 16; i++) b[i] = (u_int8_t)(prnd() & 0xff);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    return [[[NSUUID alloc] initWithUUIDBytes:b] UUIDString].lowercaseString;
}
static NSString *p_randHex(int bytes) {
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < bytes; i++) [s appendFormat:@"%02x", prnd() & 0xff];
    return s;
}
static NSString *p_randSerial(void) {
    const char *ch = "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ";
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < 12; i++) [s appendFormat:@"%c", ch[prnd_n(34)]];
    return s;
}
static NSString *p_randMac(void) {
    return [NSString stringWithFormat:@"02:%02x:%02x:%02x:%02x:%02x",
            prnd()&0xff, prnd()&0xff, prnd()&0xff, prnd()&0xff, prnd()&0xff];
}

// 机型池：productType / model / board / 屏幕 / 内存 / 前后摄（画像自洽即可）。
static NSArray<NSDictionary *> *DEVICE_POOL(void) {
    return @[
        @{@"productType":@"iPhone15,2", @"model":@"iPhone 15", @"deviceBoard":@"D37AP",
          @"screen":@"2556x1179", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@6,
          @"backCamera":@"4800万主摄+超广角", @"frontCamera":@"1200万前置"},
        @{@"productType":@"iPhone15,3", @"model":@"iPhone 15 Pro", @"deviceBoard":@"D83AP",
          @"screen":@"2556x1179", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@8,
          @"backCamera":@"4800万三摄", @"frontCamera":@"1200万前置"},
        @{@"productType":@"iPhone16,1", @"model":@"iPhone 16", @"deviceBoard":@"D53AP",
          @"screen":@"2622x1206", @"screenSize":@"6.3", @"screenPPI":@460, @"memoryGB":@8,
          @"backCamera":@"4800万双摄", @"frontCamera":@"1200万前置"},
        @{@"productType":@"iPhone16,2", @"model":@"iPhone 16 Pro", @"deviceBoard":@"D93AP",
          @"screen":@"2622x1206", @"screenSize":@"6.3", @"screenPPI":@460, @"memoryGB":@8,
          @"backCamera":@"4800万三摄", @"frontCamera":@"1200万前置"},
        @{@"productType":@"iPhone14,2", @"model":@"iPhone 14", @"deviceBoard":@"D22AP",
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@6,
          @"backCamera":@"4800万双摄", @"frontCamera":@"1200万前置"},
    ];
}
static NSArray<NSString *> *OS_POOL(void) { return @[@"17.4", @"17.5.1", @"18.0", @"18.1", @"18.2", @"18.3", @"18.4"]; }
static NSArray<NSDictionary *> *CARRIER_POOL(void) {
    return @[
        @{@"carrier":@"中国移动", @"carrierISO":@"cn", @"carrierMCC":@"460", @"carrierMNC":@"00"},
        @{@"carrier":@"中国联通", @"carrierISO":@"cn", @"carrierMCC":@"460", @"carrierMNC":@"01"},
        @{@"carrier":@"中国电信", @"carrierISO":@"cn", @"carrierMCC":@"460", @"carrierMNC":@"03"},
    ];
}

// 补齐画像缺失字段；已有值保留不覆盖。种子取账号（缺失用固定值），保证同号派生一致。
static NSDictionary *ensureProfile(NSString *dir, NSString *account) {
    NSMutableDictionary *prof = [readProfileJSON(dir) mutableCopy] ?: [NSMutableDictionary dictionary];
    // 校正旧遗留：数值字段若被存成字符串，清空后由下方 fill 以 NSNumber 重写。
    for (NSString *k in @[@"batteryLevel", @"brightness", @"uptime",
                         @"latitude", @"longitude", @"memoryGB", @"diskGB", @"screenPPI"]) {
        if (prof[k] && [prof[k] isKindOfClass:NSString.class]) prof[k] = nil;
    }
    pseed_with(account.length ? account : @"switcher-default");

    NSDictionary *dev = DEVICE_POOL()[prnd_n((uint32_t)DEVICE_POOL().count)];
    NSDictionary *car = CARRIER_POOL()[prnd_n((uint32_t)CARRIER_POOL().count)];
    NSArray *osv = OS_POOL();
    NSArray *disk = @[@128, @256, @512, @1024];
    NSArray *ssidPre = @[@"TP-LINK_", @"ChinaNet-", @"CMCC-", @"CU_", @"HUAWEI-", @"HONOR-"];

    void (^fill)(NSString *, id) = ^(NSString *k, id v) {
        if (!prof[k] || [prof[k] description].length == 0) prof[k] = v;
    };

    fill(@"idfv", p_randUUID());
    fill(@"idfa", p_randUUID());
    fill(@"udid", p_randHex(20));
    fill(@"deviceSerial", p_randSerial());
    fill(@"deviceBoard", dev[@"deviceBoard"]);
    fill(@"productType", dev[@"productType"]);
    fill(@"model", dev[@"model"]);
    fill(@"screen", dev[@"screen"]);
    fill(@"screenSize", dev[@"screenSize"]);
    fill(@"screenPPI", dev[@"screenPPI"]);
    fill(@"memoryGB", dev[@"memoryGB"]);
    fill(@"backCamera", dev[@"backCamera"]);
    fill(@"frontCamera", dev[@"frontCamera"]);
    fill(@"productVersion", osv[prnd_n((uint32_t)osv.count)]);
    fill(@"deviceName", [@"iPhone-" stringByAppendingString:p_randHex(3)]);
    fill(@"wifiAddress", p_randMac());
    fill(@"blueAddress", p_randMac());
    fill(@"bluetoothName", [@"tX" stringByAppendingString:p_randHex(3)]);
    fill(@"regionCode", @"CN");
    fill(@"language", @"zh-Hans");
    fill(@"localeIdentifier", @"zh_CN");
    fill(@"timezone", @"Asia/Shanghai");
    fill(@"carrier", car[@"carrier"]);
    fill(@"carrierISO", car[@"carrierISO"]);
    fill(@"carrierMCC", car[@"carrierMCC"]);
    fill(@"carrierMNC", car[@"carrierMNC"]);
    fill(@"bssid", p_randMac());
    fill(@"ssid", [ssidPre[prnd_n((uint32_t)ssidPre.count)] stringByAppendingString:p_randHex(3)]);
    fill(@"diskGB", disk[prnd_n((uint32_t)disk.count)]);
    fill(@"batteryLevel", [NSNumber numberWithDouble:0.25 + (prnd() % 700) / 1000.0]);
    fill(@"brightness", [NSNumber numberWithDouble:0.20 + (prnd() % 700) / 1000.0]);
    fill(@"uptime", [NSNumber numberWithUnsignedInteger:86400 + prnd_n(7776000 - 86400)]);
    fill(@"latitude", @31.230416);
    fill(@"longitude", @121.473701);
    fill(@"locationName", @"上海·人民广场");

    writeProfileJSON(dir, prof);
    return prof;
}

#pragma mark - 注册表

static NSMutableDictionary *loadRegistry(void) {
    NSData *d = [NSData dataWithContentsOfFile:kRegistry];
    if (d) {
        id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([o isKindOfClass:[NSDictionary class]]) return [o mutableCopy];
    }
    return [@{@"profiles": [NSMutableArray array], @"active": @""} mutableCopy];
}

static void saveRegistry(NSDictionary *reg) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:reg options:0 error:nil];
    [d writeToFile:kRegistry atomically:YES];
}

#pragma mark - 进程控制

// 与目标进程内注入层的命令文件握手：写 cmd.json，轮询匹配 token 的 result.json。
static NSDictionary *readCmdResult(NSString *dir) {
    NSData *d = sh_raw([NSString stringWithFormat:@"cat '%@'", [dir stringByAppendingPathComponent:kRelCmdResult]]);
    if (!d) return nil;
    NSError *err = nil;
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:&err];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

static NSDictionary *helper_dispatch(NSString *dir, NSString *action) {
    NSString *sessionDir = [dir stringByAppendingPathComponent:@"Documents/.session"];
    sh([NSString stringWithFormat:@"mkdir -p '%@'", sessionDir]);
    NSString *token = [[NSUUID UUID] UUIDString];
    NSDictionary *cmd = @{@"action": action, @"token": token};
    NSData *cmdData = [NSJSONSerialization dataWithJSONObject:cmd options:0 error:nil];
    NSString *b64 = [cmdData base64EncodedStringWithOptions:0];
    NSString *cmdPath = [dir stringByAppendingPathComponent:kRelCmd];
    NSString *resPath = [dir stringByAppendingPathComponent:kRelCmdResult];
    sh([NSString stringWithFormat:@"echo '%@' | base64 -d > '%@'", b64, cmdPath]);
    sh([NSString stringWithFormat:@"rm -f '%@'", resPath]);

    NSDictionary *result = nil;
    for (int i = 0; i < 24; i++) {  // 最多约 12 秒
        usleep(500 * 1000);
        NSDictionary *r = readCmdResult(dir);
        if (r && [r[@"token"] isEqualToString:token]) { result = r; break; }
    }
    sh([NSString stringWithFormat:@"rm -f '%@' '%@'", cmdPath, resPath]);
    return result;
}

static void killApp(void) {
    sh([NSString stringWithFormat:@"killall %@ 2>/dev/null", kExecName]);
    for (int i = 0; i < 6; i++) {
        usleep(500 * 1000);
        NSString *ps = sh_out([NSString stringWithFormat:@"ps -e -o comm= 2>/dev/null | grep -x '%@'", kExecName]);
        if (ps.length == 0) return;
    }
}

// 动态解析目标 APP 的可执行路径（Bundle UUID 随重装可能变化，glob 匹配可执行名）。
static NSString *resolveBundleExec(void) {
    NSString *out = sh_out([NSString stringWithFormat:
        @"ls -1 /var/containers/Bundle/Application/*/%@.app/%@ 2>/dev/null | head -1",
        kExecName, kExecName]);
    NSString *t = [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return t.length ? t : nil;
}

static void launchApp(void) {
    NSString *exec = resolveBundleExec();
    helper_log([NSString stringWithFormat:@"launchApp resolveExec=%@", exec ?: @"(nil)"]);
    if (exec.length == 0) {
        // 兜底：解析不到可执行时退回 SpringBoard 启动通道。
        sh([NSString stringWithFormat:@"uiopen --bundleid %@", kBundleId]);
        return;
    }
    pid_t pid = fork();
    if (pid < 0) {
        helper_log(@"launchApp fork failed");
        sh([NSString stringWithFormat:@"uiopen --bundleid %@", kBundleId]);
        return;
    }
    if (pid == 0) {
        // 子进程保持 root 身份拉起（与实测可常驻的手动 fork 环境一致），注入 dylib 后常驻；
        // 父进程不 wait，交由 init 收养。容器文件属主 mobile，root 可正常读写。
        setenv("DYLD_INSERT_LIBRARIES", [kDylibPath UTF8String], 1);
        execl([exec UTF8String], [[exec lastPathComponent] UTF8String], (char *)NULL);
        _exit(127);
    }
    int status = 0;
    waitpid(pid, &status, WNOHANG);
    helper_log([NSString stringWithFormat:@"launchApp child pid=%d exit=%d", pid,
                WIFEXITED(status) ? WEXITSTATUS(status) : -1]);
}

static BOOL appRunning(void) {
    NSString *ps = sh_out([NSString stringWithFormat:@"ps -e -o comm= 2>/dev/null | grep -x '%@'", kExecName]);
    return ps.length > 0;
}

// 拉起目标进程并等待注入层命令监听就绪（constructor 注入即起监听）。
static void ensureAppReady(void) {
    BOOL wasRunning = appRunning();
    if (!wasRunning) launchApp();
    for (int i = 0; i < 10; i++) {
        usleep(500 * 1000);
        if (appRunning()) {
            helper_log([NSString stringWithFormat:@"ensureAppReady running=%d (was=%d)", 1, wasRunning]);
            return;
        }
    }
    helper_log([NSString stringWithFormat:@"ensureAppReady running=0 (was=%d)", wasRunning]);
}

#pragma mark - 快照操作

static void wipeContainer(NSString *dir) {
    NSArray *paths = [INCLUDE() arrayByAddingObjectsFromArray:WIPE_EXTRA()];
    for (NSString *rel in paths) {
        sh([NSString stringWithFormat:@"rm -rf '%@/%@'", dir, rel]);
    }
    for (NSString *rel in INCLUDE()) {
        sh([NSString stringWithFormat:@"mkdir -p '%@/%@'", dir, rel]);
    }
    sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid, dir]);
}

static NSString *timestampName(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyy-MM-dd-HH-mm-ss";
    return [f stringFromDate:[NSDate date]];
}

static NSDictionary *cmdBackup(NSString *name) {
    NSString *dir = resolveDataDir();
    if (!dir) return @{@"ok": @NO, @"msg": @"未找到目标容器"};
    NSDictionary *acc = readAccount(dir);
    if (!name.length) name = timestampName();
    if (name.length > 40) return @{@"ok": @NO, @"msg": @"备份名过长"};
    NSCharacterSet *okSet = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"];
    if ([name rangeOfCharacterFromSet:okSet.invertedSet].location != NSNotFound) {
        return @{@"ok": @NO, @"msg": @"备份名只能用字母/数字/_/-"};
    }

    // 先补齐/固定画像（已有值保留），随容器一起打包；钥匙串由注入层在进程内导出。
    NSDictionary *profile = ensureProfile(dir, acc[@"account"] ?: @"");

    // 进程仍在运行时，通知注入层把本 group 凭证导出到 .session/keychain.json。
    ensureAppReady();
    NSDictionary *kcExp = helper_dispatch(dir, @"export-keychain");
    if (kcExp) helper_log([NSString stringWithFormat:@"backup keychain export ok=%@ count=%@",
                           kcExp[@"ok"] ?: @"?", kcExp[@"count"] ?: @"?"]);

    killApp();
    NSString *staging = [kStagingDir stringByAppendingPathComponent:name];
    NSString *pdir = [kProfileDir stringByAppendingPathComponent:name];
    sh([NSString stringWithFormat:@"rm -rf '%@' && mkdir -p '%@'", staging, staging]);
    NSString *tar = [staging stringByAppendingPathComponent:@"container.tar"];

    NSMutableArray *quoted = [NSMutableArray array];
    for (NSString *x in INCLUDE()) [quoted addObject:[NSString stringWithFormat:@"'%@'", x]];
    NSString *rel = [quoted componentsJoinedByString:@" "];

    if (sh([NSString stringWithFormat:@"tar -cpf '%@' -C '%@' %@", tar, dir, rel]) != 0) {
        sh([NSString stringWithFormat:@"rm -rf '%@'", staging]);
        return @{@"ok": @NO, @"msg": @"打包失败"};
    }
    if (sh([NSString stringWithFormat:@"tar -tf '%@' >/dev/null", tar]) != 0) {
        sh([NSString stringWithFormat:@"rm -rf '%@'", staging]);
        return @{@"ok": @NO, @"msg": @"归档校验失败"};
    }

    // App Group 共享容器整目录打包（若存在）。
    NSArray *groupDirs = resolveGroupDirs();
    if (groupDirs.count) {
        NSMutableArray *uuids = [NSMutableArray array];
        for (NSString *d in groupDirs) [uuids addObject:d.lastPathComponent];
        NSString *gTar = [staging stringByAppendingPathComponent:@"groups.tar"];
        NSString *parent = [groupDirs.firstObject stringByDeletingLastPathComponent];
        NSString *grel = [uuids componentsJoinedByString:@" "];
        if (sh([NSString stringWithFormat:@"tar -cpf '%@' -C '%@' %@", gTar, parent, grel]) != 0) {
            sh([NSString stringWithFormat:@"rm -rf '%@'", staging]);
            return @{@"ok": @NO, @"msg": @"共享容器打包失败"};
        }
    }

    NSMutableDictionary *meta = [@{
        @"name": name,
        @"phone": acc[@"account"] ?: @"",
        @"masked": acc[@"masked"] ?: @"",
        @"loggedIn": acc[@"loggedIn"] ?: @NO,
        @"created": timestampName(),
        @"groups": groupDirs,
    } mutableCopy];
    if (profile.count) meta[@"profile"] = profile;
    NSData *metaData = [NSJSONSerialization dataWithJSONObject:meta options:0 error:nil];
    [metaData writeToFile:[staging stringByAppendingPathComponent:@"meta.json"] atomically:YES];

    sh([NSString stringWithFormat:@"mkdir -p '%@'", kProfileDir]);
    sh([NSString stringWithFormat:@"rm -rf '%@'", pdir]);
    if (sh([NSString stringWithFormat:@"mv '%@' '%@'", staging, pdir]) != 0) {
        sh([NSString stringWithFormat:@"rm -rf '%@'", staging]);
        return @{@"ok": @NO, @"msg": @"提交失败"};
    }
    sh([NSString stringWithFormat:@"rm -rf '%@'", kStagingDir]);

    NSMutableDictionary *reg = loadRegistry();
    NSMutableArray *profs = [NSMutableArray array];
    for (NSDictionary *p in reg[@"profiles"]) {
        if (![p[@"name"] isEqualToString:name]) [profs addObject:p];
    }
    [profs addObject:meta];
    reg[@"profiles"] = profs;
    reg[@"active"] = name;
    saveRegistry(reg);

    return @{@"ok": @YES, @"msg": [NSString stringWithFormat:@"已备份 %@", name], @"profile": meta};
}

static NSDictionary *cmdRestore(NSString *name) {
    NSMutableDictionary *reg = loadRegistry();
    NSDictionary *prof = nil;
    for (NSDictionary *p in reg[@"profiles"]) {
        if ([p[@"name"] isEqualToString:name]) { prof = p; break; }
    }
    if (!prof) return @{@"ok": @NO, @"msg": @"备份不存在"};
    NSString *dir = resolveDataDir();
    if (!dir) return @{@"ok": @NO, @"msg": @"未找到目标容器"};

    killApp();
    wipeContainer(dir);

    NSString *tar = [kProfileDir stringByAppendingPathComponent:
                    [name stringByAppendingPathComponent:@"container.tar"]];
    if (sh([NSString stringWithFormat:@"tar -xpf '%@' -C '%@'", tar, dir]) != 0) {
        return @{@"ok": @NO, @"msg": @"还原失败"};
    }

    // 还原 App Group 共享容器：清掉现存内容后解 groups.tar。
    NSString *gTar = [kProfileDir stringByAppendingPathComponent:
                     [name stringByAppendingPathComponent:@"groups.tar"]];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:gTar]) {
        for (NSString *gd in resolveGroupDirs()) wipeGroupContents(gd);
        if (sh([NSString stringWithFormat:@"tar -xpf '%@' -C /var/mobile/Containers/Shared/AppGroup", gTar]) != 0) {
            return @{@"ok": @NO, @"msg": @"共享容器还原失败"};
        }
    }

    sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid, dir]);
    NSDictionary *profile = prof[@"profile"];
    if ([profile isKindOfClass:[NSDictionary class]]) writeProfileJSON(dir, profile);
    ensureAppReady();

    // 通知注入层在目标进程内导入钥匙串（SecItem 导回本 group 凭证）。
    NSDictionary *kc = helper_dispatch(dir, @"import-keychain");
    if (kc && ![kc[@"ok"] boolValue]) {
        helper_log([NSString stringWithFormat:@"restore keychain import: %@", kc[@"msg"] ?: @""]);
    }

    NSDictionary *acc = readAccount(dir);
    reg[@"active"] = name;
    saveRegistry(reg);
    NSMutableDictionary *resp = [@{@"ok": @YES,
        @"msg": [NSString stringWithFormat:@"已还原 %@", name],
        @"account": acc} mutableCopy];
    if (profile) resp[@"profile"] = profile;
    return [resp copy];
}

static NSDictionary *cmdDelete(NSString *name) {
    NSMutableDictionary *reg = loadRegistry();
    NSMutableArray *keep = [NSMutableArray array];
    BOOL found = NO;
    for (NSDictionary *p in reg[@"profiles"]) {
        if ([p[@"name"] isEqualToString:name]) { found = YES; }
        else [keep addObject:p];
    }
    if (!found) return @{@"ok": @NO, @"msg": @"备份不存在"};
    sh([NSString stringWithFormat:@"rm -rf '%@/%@'", kProfileDir, name]);
    reg[@"profiles"] = keep;
    if ([reg[@"active"] isEqualToString:name]) reg[@"active"] = @"";
    saveRegistry(reg);
    return @{@"ok": @YES, @"msg": @"已删除备份"};
}

static NSDictionary *cmdReset(void) {
    NSString *dir = resolveDataDir();
    if (!dir) return @{@"ok": @NO, @"msg": @"未找到目标容器"};
    NSDictionary *acc = readAccount(dir);
    BOOL hadSession = [(acc[@"loggedIn"] ?: @NO) boolValue]
        || [acc[@"account"] length] || [acc[@"masked"] length];
    NSString *backedUp = @"";
    // 隐私清理：先把当前会话留底成一条环境包（进备份记录，可随时切回），再清空当前环境。
    if (hadSession) {
        NSDictionary *b = cmdBackup(@"");
        if ([b[@"ok"] boolValue]) {
            backedUp = b[@"profile"][@"name"] ?: @"";
        } else {
            helper_log([NSString stringWithFormat:@"reset 留底备份失败: %@", b[@"msg"] ?: @""]);
        }
    }
    killApp();
    wipeContainer(dir);
    NSMutableDictionary *reg = loadRegistry();
    reg[@"active"] = @"";
    saveRegistry(reg);
    NSString *msg = backedUp.length
        ? [NSString stringWithFormat:@"已留存备份 %@，当前还原为全新未登录环境", backedUp]
        : @"已还原为全新未登录环境";
    return @{@"ok": @YES, @"msg": msg};
}

#pragma mark - 命令分发

static NSDictionary *handleCommand(NSDictionary *req) {
    NSString *cmd = req[@"cmd"] ?: @"";
    NSString *name = req[@"name"] ?: @"";
    if ([cmd isEqualToString:@"current"]) {
        NSString *dir = resolveDataDir();
        NSDictionary *acc = readAccount(dir);
        // 画像缺失时兜底派生一份（已有值保留）；dylib 下次拉起即可读取。
        NSDictionary *profile = ensureProfile(dir, acc[@"account"] ?: @"");
        NSMutableDictionary *resp = [@{@"ok": @YES, @"account": acc} mutableCopy];
        if (profile.count) resp[@"profile"] = profile;
        resp[@"active"] = loadRegistry()[@"active"] ?: @"";
        return [resp copy];
    } else if ([cmd isEqualToString:@"list"]) {
        NSMutableDictionary *reg = loadRegistry();
        return @{@"ok": @YES, @"profiles": reg[@"profiles"], @"active": reg[@"active"] ?: @""};
    } else if ([cmd isEqualToString:@"backup"]) {
        return cmdBackup(name);
    } else if ([cmd isEqualToString:@"restore"]) {
        return cmdRestore(name);
    } else if ([cmd isEqualToString:@"delete"]) {
        return cmdDelete(name);
    } else if ([cmd isEqualToString:@"reset"]) {
        return cmdReset();
    } else if ([cmd isEqualToString:@"kill"]) {
        killApp(); return @{@"ok": @YES, @"msg": @"已结束目标应用"};
    } else if ([cmd isEqualToString:@"launch"]) {
        launchApp(); return @{@"ok": @YES, @"msg": @"已拉起目标应用"};
    }
    return @{@"ok": @NO, @"msg": [NSString stringWithFormat:@"未知命令 %@", cmd]};
}

#pragma mark - socket 服务

static NSString *readLine(int c) {
    NSMutableData *d = [NSMutableData data];
    char ch;
    while (recv(c, &ch, 1, 0) == 1) {
        if (ch == '\n') break;
        [d appendBytes:&ch length:1];
    }
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

static void writeResp(int c, NSDictionary *resp) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
    NSMutableData *out = [NSMutableData dataWithData:data];
    char nl = '\n';
    [out appendBytes:&nl length:1];
    send(c, out.bytes, out.length, 0);
}

static void handleConn(int c) {
    @autoreleasepool {
        NSString *line = readLine(c);
        NSDictionary *req = nil;
        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
        id o = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if ([o isKindOfClass:[NSDictionary class]]) req = o;
        NSDictionary *resp = req ? handleCommand(req)
                                 : @{@"ok": @NO, @"msg": @"请求不是合法 JSON"};
        writeResp(c, resp);
    }
}

static int listenUnix(void) {
    unlink([kSockPath UTF8String]);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, [kSockPath UTF8String], sizeof(addr.sun_path) - 1);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) { close(fd); return -1; }
    chmod([kSockPath UTF8String], 0777);
    listen(fd, 5);
    return fd;
}

static void startServer(void) {
    int fd = listenUnix();
    if (fd < 0) return;
    for (;;) {
        int c = accept(fd, NULL, NULL);
        if (c < 0) continue;
        handleConn(c);
        close(c);
    }
}

static void helper_log(NSString *msg) {
    NSString *p = [kSwitchRoot stringByAppendingPathComponent:@"helper.log"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:p]) [fm createFileAtPath:p contents:nil attributes:nil];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:p];
    if (!h) return;
    [h seekToEndOfFile];
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date].description, msg];
    [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

static void runSelfTest(void) {
    NSString *name = [NSString stringWithFormat:@"selftest-%@", timestampName()];
    NSDictionary *b = cmdBackup(name);
    NSUInteger n1 = [loadRegistry()[@"profiles"] count];
    helper_log([NSString stringWithFormat:@"selftest backup=%@ profiles_after=%lu", b, (unsigned long)n1]);
    NSDictionary *r = cmdRestore(name);
    helper_log([NSString stringWithFormat:@"selftest restore=%@", r]);
    NSDictionary *d = cmdDelete(name);
    NSUInteger n2 = [loadRegistry()[@"profiles"] count];
    helper_log([NSString stringWithFormat:@"selftest delete=%@ profiles_after=%lu", d, (unsigned long)n2]);
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        setenv("PATH", "/var/jb/usr/bin:/usr/bin:/bin:/usr/sbin:/sbin", 1);
        sh([NSString stringWithFormat:@"mkdir -p '%@' '%@' '%@'", kSwitchRoot, kProfileDir, kStagingDir]);
        sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid, kSwitchRoot]);
        if (argc > 1 && strcmp(argv[1], "--selftest") == 0) {
            runSelfTest();
            return 0;
        }
        if (argc > 1 && strcmp(argv[1], "--dump-current") == 0) {
            NSString *dir = resolveDataDir();
            NSDictionary *acc = readAccount(dir);
            NSDictionary *profile = ensureProfile(dir, acc[@"account"] ?: @"");
            NSDictionary *resp = @{@"ok": @YES, @"account": acc ?: @{}, @"profile": profile ?: @{}};
            NSData *jd = [NSJSONSerialization dataWithJSONObject:resp options:NSJSONWritingPrettyPrinted error:nil];
            NSString *js = jd ? [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding] : @"{\"err\":\"json nil\"}";
            printf("%s\n", js.UTF8String);
            return 0;
        }
        if (argc > 2 && strcmp(argv[1], "--cmd") == 0) {
            NSData *reqData = [NSString stringWithUTF8String:argv[2]].dataUsingEncoding(NSUTF8StringEncoding);
            id req = reqData ? [NSJSONSerialization JSONObjectWithData:reqData options:0 error:nil] : nil;
            NSDictionary *resp = [req isKindOfClass:[NSDictionary class]]
                ? handleCommand((NSDictionary *)req) : @{@"ok": @NO, @"msg": @"请求不是合法 JSON"};
            NSData *out = [NSJSONSerialization dataWithJSONObject:resp options:NSJSONWritingPrettyPrinted error:nil];
            if (out) fwrite(out.bytes, 1, out.length, stdout);
            printf("\n");
            return 0;
        }
        NSString *dir = resolveDataDir();
        NSDictionary *acc = readAccount(dir);
        ensureProfile(dir, acc[@"account"] ?: @"");
        helper_log([NSString stringWithFormat:@"started dir=%@ account=%@ masked=%@",
                    dir ?: @"(nil)", acc[@"account"] ?: @"", acc[@"masked"] ?: @""]);
        startServer();
    }
    return 0;
}
