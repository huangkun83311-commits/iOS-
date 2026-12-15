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
#import <mach/mach.h>
#import <mach/mach_host.h>

static NSString * const kBundleId   = @"cn.10086.app";
static NSString * const kExecName   = @"ChinaMobile";
static NSDictionary *loadSettings(void);
// 目标应用：设置里选谁就操作谁；没选时保持默认（中国移动）。
static NSString *targetBundle(void) {
    NSDictionary *st = loadSettings();
    NSString *b = [st[@"target"] isKindOfClass:NSDictionary.class] ? st[@"target"][@"bundle"] : nil;
    return b.length ? b : kBundleId;
}
static NSString *targetExec(void) {
    NSDictionary *st = loadSettings();
    NSString *e = [st[@"target"] isKindOfClass:NSDictionary.class] ? st[@"target"][@"exec"] : nil;
    return e.length ? e : kExecName;
}
static void helper_log(NSString *msg);
static BOOL appRunning(void);
static NSDictionary *targetInfo(void);   // 实现放在后面（要读包信息），这里先声明给 cmdBackup 用
static NSString * const kSwitchRoot = @"/var/mobile/Switcher";
static NSString * const kProfileDir = @"/var/mobile/Switcher/profiles";
static NSString * const kStagingDir = @"/var/mobile/Switcher/.staging";
static NSString * const kExportDir  = @"/var/mobile/Media/AKUNBackup";
static NSString * const kActiveDir  = @"/var/mobile/Switcher/active";
static NSString * const kRelProfile = @"Documents/.session/profile.json";

// 分阶段耗时埋点：定位到底是哪一步慢，而不是只看一个总时间。
#define STAGE_TIMER_INIT() NSDate *__stageT = [NSDate date]
#define STAGE(_label) do { \
    NSDate *__now = [NSDate date]; \
    helper_log([NSString stringWithFormat:@"  stage %@ %.2fs", _label, [__now timeIntervalSinceDate:__stageT]]); \
    __stageT = __now; \
} while (0)

// 写操作（备份/还原/清理/删除）串行化；只读查询（list/current）不受影响。
static dispatch_semaphore_t gWriteLock;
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
        targetBundle(), base]);
    for (NSString *line in [out componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length) return [t stringByDeletingLastPathComponent];
    }
    return nil;
}

static BOOL looksLikePhone(NSString *s) {
    if (s.length != 11) return NO;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    if ([s rangeOfCharacterFromSet:digits.invertedSet].location != NSNotFound) return NO;
    // 只认 13x–19x 的号段，避免把 10086xxx 这类服务号/缓存串当成手机号。
    unichar c = [s characterAtIndex:1];
    return [s hasPrefix:@"1"] && c >= '3' && c <= '9';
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
    NSData *d = sh_raw([NSString stringWithFormat:@"cat '%@' 2>/dev/null", path]);
    if (!d) { if (diag) *diag = @"cat_nil"; return nil; }
    if (diag) *diag = [NSString stringWithFormat:@"bytes=%lu", (unsigned long)d.length];
    NSError *err = nil;
    id o = [NSPropertyListSerialization propertyListWithData:d options:NSPropertyListImmutable format:NULL error:&err];
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

// 递归在 plist 结构里找形似手机号的值（兼容 +86 / 86 前缀和带分隔符的写法）。
static NSString *phoneFromObject(id o, int depth) {
    if (!o || depth > 4) return nil;
    if ([o isKindOfClass:NSString.class] || [o isKindOfClass:NSNumber.class]) {
        NSString *t = [o description];
        if ([t hasPrefix:@"+86"]) t = [t substringFromIndex:3];
        else if ([t hasPrefix:@"86"] && t.length >= 13) t = [t substringFromIndex:2];
        NSString *digits = [[t componentsSeparatedByCharactersInSet:
                             [NSCharacterSet decimalDigitCharacterSet].invertedSet]
                            componentsJoinedByString:@""];
        return looksLikePhone(digits) ? digits : nil;
    }
    if ([o isKindOfClass:NSDictionary.class]) {
        for (id k in o) {
            NSString *r = phoneFromObject([o objectForKey:k], depth + 1);
            if (r) return r;
        }
    } else if ([o isKindOfClass:NSArray.class]) {
        for (id v in o) {
            NSString *r = phoneFromObject(v, depth + 1);
            if (r) return r;
        }
    }
    return nil;
}

static NSDictionary *readAccount(NSString *dir) {
    NSMutableDictionary *info = [@{
        @"account": @"", @"masked": @"", @"loggedIn": @NO,
    } mutableCopy];
    if (!dir) return info;

    // 账号不再假定只存在某一个 key 里：Preferences 下所有 plist 全扫一遍，
    // 任何形似手机号的值都认（不同登录方式/版本存放位置不一样，第二个号就是这么丢的）。
    NSString *prefsDir = [dir stringByAppendingPathComponent:@"Library/Preferences"];
    NSString *ls = sh_out([NSString stringWithFormat:@"ls -1 '%@' 2>/dev/null", prefsDir]);
    NSArray *names = [ls componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableArray *scanned = [NSMutableArray array];

    // 已知 key 先看，命中率最高也最快。
    NSDictionary *main = readPlistFile([prefsDir stringByAppendingPathComponent:
                                        [NSString stringWithFormat:@"%@.plist", targetBundle()]], NULL);
    for (NSString *k in @[@"UserPhone", @"kHNCaiYunUserPhone", @"theUserAccountID", @"ASSDKUserIdKeyString"]) {
        NSString *v = [main[k] description];
        if (looksLikePhone(v)) { info[@"account"] = v; break; }
    }

    if (![info[@"account"] length]) {
        int scannedCount = 0;
        for (NSString *n in names) {
            if (!n.length || ![n hasSuffix:@".plist"]) continue;
            NSString *low = n.lowercaseString;
            // 缓存类 plist 里全是推送/短彩信里的服务号，扫它只会扫出假号。
            if ([low containsString:@"cache"] || [low containsString:@"group."]) continue;
            if (!([low containsString:@"10086"] || [low containsString:@"cmcc"] ||
                  [low containsString:@"china"] || [low containsString:@"user"] ||
                  [low containsString:@"account"] || [low containsString:@"login"] ||
                  [low containsString:@"phone"] || [low containsString:@"mobile"] ||
                  [low containsString:@"msisdn"] || [low containsString:@"number"])) continue;
            if (scannedCount >= 20) break;
            scannedCount++;
            NSDictionary *pl = readPlistFile([prefsDir stringByAppendingPathComponent:n], NULL);
            if (!pl) continue;
            [scanned addObject:n];
            NSString *hit = phoneFromObject(pl, 0);
            if (hit) { info[@"account"] = hit; break; }
        }
    }

    NSString *ui = [dir stringByAppendingPathComponent:@"Documents/userInfo.a"];
    NSDictionary *u = readPlistFile(ui, NULL);
    if (u) {
        info[@"masked"] = [u[@"username"] description] ?: @"";
        info[@"loggedIn"] = @([u[@"isLogin"] boolValue]);
    }
    if (![info[@"masked"] length] && [info[@"account"] length]) {
        NSString *p = info[@"account"];
        info[@"masked"] = [NSString stringWithFormat:@"%@****%@",
                           [p substringToIndex:3], [p substringFromIndex:p.length - 4]];
    }
    if ([info[@"account"] length]) info[@"loggedIn"] = @YES;

    helper_log([NSString stringWithFormat:@"readAccount phone=%@ masked=%@ plists=%lu scanned=%@",
                info[@"account"] ?: @"", info[@"masked"] ?: @"",
                (unsigned long)names.count, [scanned componentsJoinedByString:@","]]);
    return info;
}

#pragma mark - 画像（随快照存取，供注入 dylib 读取）

static NSString *profilePath(NSString *dir) {
    return [dir stringByAppendingPathComponent:kRelProfile];
}

static NSDictionary *readProfileJSON(NSString *dir) {
    NSData *d = sh_raw([NSString stringWithFormat:@"cat '%@' 2>/dev/null", profilePath(dir)]);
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
    // 真机 identifierForVendor / advertisingIdentifier 的 UUIDString 是大写，别转小写。
    return [[[NSUUID alloc] initWithUUIDBytes:b] UUIDString];
}
static NSString *p_randHex(int bytes) {
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < bytes; i++) [s appendFormat:@"%02x", prnd() & 0xff];
    return s;
}
// 2021 年（iPhone 13 起）Apple 改为 10 位全随机序列号，不再编码工厂/年份/型号；
// 字符集沿用 0-9A-Z，去掉易混的 I、O。
static NSString *p_randSerial(void) {
    const char *ch = "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ";
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < 10; i++) [s appendFormat:@"%c", ch[prnd_n(34)]];
    return s;
}
// A12 起 UDID 固定为 8 位十六进制（前 4 位为 0000，后 4 位是 SoC 族码）+ '-' + 16 位十六进制。
// 已核实：00008140 对应 A18（iPhone 16 Pro 真机报告）；其余族码待按机型真机核对。
static NSString *p_randUDID(NSString *chipPrefix) {
    NSString *pre = (chipPrefix.length == 4) ? chipPrefix : @"8140";
    return [NSString stringWithFormat:@"0000%@-%@", pre, p_randHex(8)];
}
// WiFi / 蓝牙地址：取真实 Apple OUI 前缀（首字节为单播），不再用 02: 这种本地管理位假地址。
static NSString *p_randMac(void) {
    static NSArray<NSString *> *oui = nil;
    static dispatch_once_t onceOui;
    dispatch_once(&onceOui, ^{
        oui = @[@"3c:2e:f9", @"a4:83:e7", @"f0:18:98", @"8c:85:90",
                @"6c:19:c0", @"04:0c:ce", @"d0:81:7a", @"5c:f9:38",
                @"90:b0:ed", @"7c:d1:c3", @"70:3e:ac", @"34:c0:59"];
    });
    return [NSString stringWithFormat:@"%@:%02x:%02x:%02x",
            oui[prnd_n((uint32_t)oui.count)], prnd() & 0xff, prnd() & 0xff, prnd() & 0xff];
}

// 机型池：ProductType / 名称 / 主板代号全部取自官方机型表，屏幕/内存/容量按真机参数。
static NSArray<NSDictionary *> *DEVICE_POOL(void) {
    return @[
        @{@"productType":@"iPhone11,2", @"model":@"iPhone XS", @"deviceBoard":@"D321AP", @"chip":@"8100",
          @"osMin":@(15.0), @"disks":@[@64, @256, @512],
          @"screen":@"2436x1125", @"screenSize":@"5.8", @"screenPPI":@458, @"memoryGB":@4},
        @{@"productType":@"iPhone11,4", @"model":@"iPhone XS Max", @"deviceBoard":@"D331AP", @"chip":@"8100",
          @"osMin":@(15.0), @"disks":@[@64, @256, @512],
          @"screen":@"2688x1242", @"screenSize":@"6.5", @"screenPPI":@458, @"memoryGB":@4},
        @{@"productType":@"iPhone11,8", @"model":@"iPhone XR", @"deviceBoard":@"N841AP", @"chip":@"8100",
          @"osMin":@(15.0), @"disks":@[@64, @128, @256],
          @"screen":@"1792x828", @"screenSize":@"6.1", @"screenPPI":@326, @"memoryGB":@3},
        @{@"productType":@"iPhone12,1", @"model":@"iPhone 11", @"deviceBoard":@"N104AP", @"chip":@"8110",
          @"osMin":@(15.0), @"disks":@[@64, @128, @256],
          @"screen":@"1792x828", @"screenSize":@"6.1", @"screenPPI":@326, @"memoryGB":@4},
        @{@"productType":@"iPhone12,3", @"model":@"iPhone 11 Pro", @"deviceBoard":@"D421AP", @"chip":@"8110",
          @"osMin":@(15.0), @"disks":@[@64, @256, @512],
          @"screen":@"2436x1125", @"screenSize":@"5.8", @"screenPPI":@458, @"memoryGB":@4},
        @{@"productType":@"iPhone12,5", @"model":@"iPhone 11 Pro Max", @"deviceBoard":@"D431AP", @"chip":@"8110",
          @"osMin":@(15.0), @"disks":@[@64, @256, @512],
          @"screen":@"2688x1242", @"screenSize":@"6.5", @"screenPPI":@458, @"memoryGB":@4},
        @{@"productType":@"iPhone12,8", @"model":@"iPhone SE (第 2 代)", @"deviceBoard":@"D79AP", @"chip":@"8110",
          @"osMin":@(15.0), @"disks":@[@64, @128, @256],
          @"screen":@"1334x750", @"screenSize":@"4.7", @"screenPPI":@326, @"memoryGB":@3},
        @{@"productType":@"iPhone13,1", @"model":@"iPhone 12 mini", @"deviceBoard":@"D52gAP", @"chip":@"8120",
          @"osMin":@(15.0), @"disks":@[@64, @128, @256],
          @"screen":@"2340x1080", @"screenSize":@"5.4", @"screenPPI":@476, @"memoryGB":@4},
        @{@"productType":@"iPhone13,2", @"model":@"iPhone 12", @"deviceBoard":@"D53gAP", @"chip":@"8120",
          @"osMin":@(15.0), @"disks":@[@64, @128, @256],
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@4},
        @{@"productType":@"iPhone13,3", @"model":@"iPhone 12 Pro", @"deviceBoard":@"D53pAP", @"chip":@"8120",
          @"osMin":@(15.0), @"disks":@[@128, @256, @512],
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@6},
        @{@"productType":@"iPhone13,4", @"model":@"iPhone 12 Pro Max", @"deviceBoard":@"D54pAP", @"chip":@"8120",
          @"osMin":@(15.0), @"disks":@[@128, @256, @512],
          @"screen":@"2778x1284", @"screenSize":@"6.7", @"screenPPI":@458, @"memoryGB":@6},
        @{@"productType":@"iPhone14,2", @"model":@"iPhone 13 Pro", @"deviceBoard":@"D63AP", @"chip":@"8130",
          @"osMin":@(15.0), @"disks":@[@128, @256, @512, @1024],
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@6},
        @{@"productType":@"iPhone14,3", @"model":@"iPhone 13 Pro Max", @"deviceBoard":@"D64AP", @"chip":@"8130",
          @"osMin":@(15.0), @"disks":@[@128, @256, @512, @1024],
          @"screen":@"2778x1284", @"screenSize":@"6.7", @"screenPPI":@458, @"memoryGB":@6},
        @{@"productType":@"iPhone14,4", @"model":@"iPhone 13 mini", @"deviceBoard":@"D16AP", @"chip":@"8130",
          @"osMin":@(15.0), @"disks":@[@128, @256, @512],
          @"screen":@"2340x1080", @"screenSize":@"5.4", @"screenPPI":@476, @"memoryGB":@4},
        @{@"productType":@"iPhone14,5", @"model":@"iPhone 13", @"deviceBoard":@"D17AP", @"chip":@"8130",
          @"osMin":@(15.0), @"disks":@[@128, @256, @512],
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@4},
        @{@"productType":@"iPhone14,6", @"model":@"iPhone SE (第 3 代)", @"deviceBoard":@"D49AP", @"chip":@"8130",
          @"osMin":@(15.4), @"disks":@[@64, @128, @256],
          @"screen":@"1334x750", @"screenSize":@"4.7", @"screenPPI":@326, @"memoryGB":@4},
        @{@"productType":@"iPhone14,7", @"model":@"iPhone 14", @"deviceBoard":@"D27AP", @"chip":@"8130",
          @"osMin":@(16.0), @"disks":@[@128, @256, @512],
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@6},
        @{@"productType":@"iPhone14,8", @"model":@"iPhone 14 Plus", @"deviceBoard":@"D28AP", @"chip":@"8130",
          @"osMin":@(16.0), @"disks":@[@128, @256, @512],
          @"screen":@"2778x1284", @"screenSize":@"6.7", @"screenPPI":@458, @"memoryGB":@6},
        @{@"productType":@"iPhone15,2", @"model":@"iPhone 14 Pro", @"deviceBoard":@"D73AP", @"chip":@"8130",
          @"osMin":@(16.0), @"disks":@[@128, @256, @512, @1024],
          @"screen":@"2556x1179", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@6},
        @{@"productType":@"iPhone15,3", @"model":@"iPhone 14 Pro Max", @"deviceBoard":@"D74AP", @"chip":@"8130",
          @"osMin":@(16.0), @"disks":@[@128, @256, @512, @1024],
          @"screen":@"2796x1290", @"screenSize":@"6.7", @"screenPPI":@460, @"memoryGB":@6},
        @{@"productType":@"iPhone15,4", @"model":@"iPhone 15", @"deviceBoard":@"D37AP", @"chip":@"8130",
          @"osMin":@(17.0), @"disks":@[@128, @256, @512],
          @"screen":@"2556x1179", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@6},
        @{@"productType":@"iPhone15,5", @"model":@"iPhone 15 Plus", @"deviceBoard":@"D38AP", @"chip":@"8130",
          @"osMin":@(17.0), @"disks":@[@128, @256, @512],
          @"screen":@"2796x1290", @"screenSize":@"6.7", @"screenPPI":@460, @"memoryGB":@6},
        @{@"productType":@"iPhone16,1", @"model":@"iPhone 15 Pro", @"deviceBoard":@"D83AP", @"chip":@"8130",
          @"osMin":@(17.0), @"disks":@[@128, @256, @512, @1024],
          @"screen":@"2556x1179", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone16,2", @"model":@"iPhone 15 Pro Max", @"deviceBoard":@"D84AP", @"chip":@"8130",
          @"osMin":@(17.0), @"disks":@[@256, @512, @1024],
          @"screen":@"2796x1290", @"screenSize":@"6.7", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone17,3", @"model":@"iPhone 16", @"deviceBoard":@"D47AP", @"chip":@"8140",
          @"osMin":@(18.0), @"disks":@[@128, @256, @512],
          @"screen":@"2556x1179", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone17,4", @"model":@"iPhone 16 Plus", @"deviceBoard":@"D48AP", @"chip":@"8140",
          @"osMin":@(18.0), @"disks":@[@128, @256, @512],
          @"screen":@"2796x1290", @"screenSize":@"6.7", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone17,1", @"model":@"iPhone 16 Pro", @"deviceBoard":@"D93AP", @"chip":@"8140",
          @"osMin":@(18.0), @"disks":@[@128, @256, @512, @1024],
          @"screen":@"2622x1206", @"screenSize":@"6.3", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone17,2", @"model":@"iPhone 16 Pro Max", @"deviceBoard":@"D94AP", @"chip":@"8140",
          @"osMin":@(18.0), @"disks":@[@256, @512, @1024],
          @"screen":@"2868x1320", @"screenSize":@"6.9", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone17,5", @"model":@"iPhone 16e", @"deviceBoard":@"V59AP", @"chip":@"8140",
          @"osMin":@(18.0), @"disks":@[@128, @256, @512],
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone18,3", @"model":@"iPhone 17", @"deviceBoard":@"V57AP", @"chip":@"8150",
          @"osMin":@(26.0), @"disks":@[@256, @512],
          @"screen":@"2622x1206", @"screenSize":@"6.3", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone18,1", @"model":@"iPhone 17 Pro", @"deviceBoard":@"V53AP", @"chip":@"8150",
          @"osMin":@(26.0), @"disks":@[@256, @512, @1024],
          @"screen":@"2622x1206", @"screenSize":@"6.3", @"screenPPI":@460, @"memoryGB":@12},
        @{@"productType":@"iPhone18,2", @"model":@"iPhone 17 Pro Max", @"deviceBoard":@"V54AP", @"chip":@"8150",
          @"osMin":@(26.0), @"disks":@[@256, @512, @1024, @2048],
          @"screen":@"2868x1320", @"screenSize":@"6.9", @"screenPPI":@460, @"memoryGB":@12},
        @{@"productType":@"iPhone18,4", @"model":@"iPhone Air", @"deviceBoard":@"D23AP", @"chip":@"8150",
          @"osMin":@(26.0), @"disks":@[@256, @512, @1024],
          @"screen":@"2736x1260", @"screenSize":@"6.5", @"screenPPI":@460, @"memoryGB":@12},
        @{@"productType":@"iPhone18,5", @"model":@"iPhone 17e", @"deviceBoard":@"V159AP", @"chip":@"8150",
          @"osMin":@(26.0), @"disks":@[@256, @512],
          @"screen":@"2532x1170", @"screenSize":@"6.1", @"screenPPI":@460, @"memoryGB":@8},
        @{@"productType":@"iPhone19,2", @"model":@"iPhone 18 Pro", @"deviceBoard":@"V63AP", @"chip":@"8150",
          @"osMin":@(27.0), @"disks":@[@256, @512, @1024, @2048],
          @"screen":@"2622x1206", @"screenSize":@"6.3", @"screenPPI":@460, @"memoryGB":@12},
        @{@"productType":@"iPhone19,3", @"model":@"iPhone 18 Pro Max", @"deviceBoard":@"V64AP", @"chip":@"8150",
          @"osMin":@(27.0), @"disks":@[@256, @512, @1024, @2048],
          @"screen":@"2868x1320", @"screenSize":@"6.9", @"screenPPI":@460, @"memoryGB":@12},
    ];
}
// 系统版本池：iOS 15.0 - 27.2.1 官方发布过的全部版本，build 号取自固件表；低于机型出厂版本的由 osMin 过滤。
static NSArray<NSDictionary *> *OS_POOL(void) {
    return @[
        @{@"v":@"15.0", @"build":@"19A346", @"num":@(15.00)},
        @{@"v":@"15.0.1", @"build":@"19A348", @"num":@(15.01)},
        @{@"v":@"15.0.2", @"build":@"19A404", @"num":@(15.02)},
        @{@"v":@"15.1", @"build":@"19B74", @"num":@(15.10)},
        @{@"v":@"15.1.1", @"build":@"19B81", @"num":@(15.11)},
        @{@"v":@"15.2", @"build":@"19C57", @"num":@(15.20)},
        @{@"v":@"15.2.1", @"build":@"19C63", @"num":@(15.21)},
        @{@"v":@"15.3", @"build":@"19D50", @"num":@(15.30)},
        @{@"v":@"15.3.1", @"build":@"19D52", @"num":@(15.31)},
        @{@"v":@"15.4", @"build":@"19E241", @"num":@(15.40)},
        @{@"v":@"15.4.1", @"build":@"19E258", @"num":@(15.41)},
        @{@"v":@"15.5", @"build":@"19F77", @"num":@(15.50)},
        @{@"v":@"15.6", @"build":@"19G71", @"num":@(15.60)},
        @{@"v":@"15.6.1", @"build":@"19G82", @"num":@(15.61)},
        @{@"v":@"16.0", @"build":@"20A362", @"num":@(16.00)},
        @{@"v":@"16.0.2", @"build":@"20A380", @"num":@(16.02)},
        @{@"v":@"16.0.3", @"build":@"20A392", @"num":@(16.03)},
        @{@"v":@"16.1", @"build":@"20B82", @"num":@(16.10)},
        @{@"v":@"16.1.1", @"build":@"20B101", @"num":@(16.11)},
        @{@"v":@"16.1.2", @"build":@"20B110", @"num":@(16.12)},
        @{@"v":@"16.2", @"build":@"20C65", @"num":@(16.20)},
        @{@"v":@"16.3", @"build":@"20D47", @"num":@(16.30)},
        @{@"v":@"16.3.1", @"build":@"20D67", @"num":@(16.31)},
        @{@"v":@"16.4", @"build":@"20E247", @"num":@(16.40)},
        @{@"v":@"16.4.1", @"build":@"20E252", @"num":@(16.41)},
        @{@"v":@"16.5", @"build":@"20F66", @"num":@(16.50)},
        @{@"v":@"16.5.1", @"build":@"20F75", @"num":@(16.51)},
        @{@"v":@"16.6", @"build":@"20G75", @"num":@(16.60)},
        @{@"v":@"16.6.1", @"build":@"20G81", @"num":@(16.61)},
        @{@"v":@"17.0", @"build":@"21A329", @"num":@(17.00)},
        @{@"v":@"17.0.1", @"build":@"21A340", @"num":@(17.01)},
        @{@"v":@"17.0.2", @"build":@"21A351", @"num":@(17.02)},
        @{@"v":@"17.0.3", @"build":@"21A360", @"num":@(17.03)},
        @{@"v":@"17.1", @"build":@"21B74", @"num":@(17.10)},
        @{@"v":@"17.1.1", @"build":@"21B91", @"num":@(17.11)},
        @{@"v":@"17.1.2", @"build":@"21B101", @"num":@(17.12)},
        @{@"v":@"17.2", @"build":@"21C62", @"num":@(17.20)},
        @{@"v":@"17.2.1", @"build":@"21C66", @"num":@(17.21)},
        @{@"v":@"17.3", @"build":@"21D50", @"num":@(17.30)},
        @{@"v":@"17.3.1", @"build":@"21D61", @"num":@(17.31)},
        @{@"v":@"17.4", @"build":@"21E219", @"num":@(17.40)},
        @{@"v":@"17.4.1", @"build":@"21E237", @"num":@(17.41)},
        @{@"v":@"17.5", @"build":@"21F79", @"num":@(17.50)},
        @{@"v":@"17.5.1", @"build":@"21F90", @"num":@(17.51)},
        @{@"v":@"17.6", @"build":@"21G80", @"num":@(17.60)},
        @{@"v":@"17.6.1", @"build":@"21G101", @"num":@(17.61)},
        @{@"v":@"17.7", @"build":@"21H16", @"num":@(17.70)},
        @{@"v":@"18.0", @"build":@"22A3354", @"num":@(18.00)},
        @{@"v":@"18.0.1", @"build":@"22A3370", @"num":@(18.01)},
        @{@"v":@"18.1", @"build":@"22B83", @"num":@(18.10)},
        @{@"v":@"18.1.1", @"build":@"22B91", @"num":@(18.11)},
        @{@"v":@"18.2", @"build":@"22C152", @"num":@(18.20)},
        @{@"v":@"18.2.1", @"build":@"22C161", @"num":@(18.21)},
        @{@"v":@"18.3", @"build":@"22D63", @"num":@(18.30)},
        @{@"v":@"18.3.1", @"build":@"22D72", @"num":@(18.31)},
        @{@"v":@"18.3.2", @"build":@"22D82", @"num":@(18.32)},
        @{@"v":@"18.4", @"build":@"22E240", @"num":@(18.40)},
        @{@"v":@"18.4.1", @"build":@"22E252", @"num":@(18.41)},
        @{@"v":@"18.5", @"build":@"22F76", @"num":@(18.50)},
        @{@"v":@"18.6", @"build":@"22G86", @"num":@(18.60)},
        @{@"v":@"18.6.1", @"build":@"22G90", @"num":@(18.61)},
        @{@"v":@"18.6.2", @"build":@"22G100", @"num":@(18.62)},
        @{@"v":@"26.0", @"build":@"23A341", @"num":@(26.00)},
        @{@"v":@"26.0.1", @"build":@"23A355", @"num":@(26.01)},
        @{@"v":@"26.1", @"build":@"23B85", @"num":@(26.10)},
        @{@"v":@"26.2", @"build":@"23C55", @"num":@(26.20)},
        @{@"v":@"26.2.1", @"build":@"23C71", @"num":@(26.21)},
        @{@"v":@"26.3", @"build":@"23D127", @"num":@(26.30)},
        @{@"v":@"26.3.1", @"build":@"23D8133", @"num":@(26.31)},
        @{@"v":@"26.4", @"build":@"23E246", @"num":@(26.40)},
        @{@"v":@"26.4.1", @"build":@"23E254", @"num":@(26.41)},
        @{@"v":@"26.4.2", @"build":@"23E261", @"num":@(26.42)},
        @{@"v":@"26.5", @"build":@"23F77", @"num":@(26.50)},
        @{@"v":@"26.5.2", @"build":@"23F84", @"num":@(26.52)},
        @{@"v":@"26.6", @"build":@"23G71", @"num":@(26.60)},
        @{@"v":@"26.6.1", @"build":@"23G83", @"num":@(26.61)},
        @{@"v":@"26.6.2", @"build":@"23G90", @"num":@(26.62)},
        @{@"v":@"27.0", @"build":@"24A437", @"num":@(27.00)},
        @{@"v":@"27.0.1", @"build":@"24A446", @"num":@(27.01)},
        @{@"v":@"27.2", @"build":@"24B119", @"num":@(27.20)},
        @{@"v":@"27.2.1", @"build":@"24B156", @"num":@(27.21)},
    ];
}

// 定位池：真实城市 + 真实坐标（区级名称）。
static NSArray<NSDictionary *> *CITY_POOL(void) {
    return @[
        @{@"name":@"海门", @"lat":@(31.89), @"lon":@(121.15)},
        @{@"name":@"鄂尔多斯", @"lat":@(39.608266), @"lon":@(109.781327)},
        @{@"name":@"招远", @"lat":@(37.35), @"lon":@(120.38)},
        @{@"name":@"舟山", @"lat":@(29.985295), @"lon":@(122.207216)},
        @{@"name":@"齐齐哈尔", @"lat":@(47.33), @"lon":@(123.97)},
        @{@"name":@"盐城", @"lat":@(33.38), @"lon":@(120.13)},
        @{@"name":@"赤峰", @"lat":@(42.28), @"lon":@(118.87)},
        @{@"name":@"青岛", @"lat":@(36.07), @"lon":@(120.33)},
        @{@"name":@"乳山", @"lat":@(36.89), @"lon":@(121.52)},
        @{@"name":@"金昌", @"lat":@(38.520089), @"lon":@(102.188043)},
        @{@"name":@"泉州", @"lat":@(24.93), @"lon":@(118.58)},
        @{@"name":@"莱西", @"lat":@(36.86), @"lon":@(120.53)},
        @{@"name":@"日照", @"lat":@(35.42), @"lon":@(119.46)},
        @{@"name":@"胶南", @"lat":@(35.88), @"lon":@(119.97)},
        @{@"name":@"南通", @"lat":@(32.08), @"lon":@(121.05)},
        @{@"name":@"拉萨", @"lat":@(29.97), @"lon":@(91.11)},
        @{@"name":@"云浮", @"lat":@(22.93), @"lon":@(112.02)},
        @{@"name":@"梅州", @"lat":@(24.55), @"lon":@(116.1)},
        @{@"name":@"文登", @"lat":@(37.2), @"lon":@(122.05)},
        @{@"name":@"上海", @"lat":@(31.22), @"lon":@(121.48)},
        @{@"name":@"攀枝花", @"lat":@(26.582347), @"lon":@(101.718637)},
        @{@"name":@"威海", @"lat":@(37.5), @"lon":@(122.1)},
        @{@"name":@"承德", @"lat":@(40.97), @"lon":@(117.93)},
        @{@"name":@"厦门", @"lat":@(24.46), @"lon":@(118.1)},
        @{@"name":@"汕尾", @"lat":@(22.786211), @"lon":@(115.375279)},
        @{@"name":@"潮州", @"lat":@(23.68), @"lon":@(116.63)},
        @{@"name":@"丹东", @"lat":@(40.13), @"lon":@(124.37)},
        @{@"name":@"太仓", @"lat":@(31.45), @"lon":@(121.1)},
        @{@"name":@"曲靖", @"lat":@(25.51), @"lon":@(103.79)},
        @{@"name":@"烟台", @"lat":@(37.52), @"lon":@(121.39)},
        @{@"name":@"福州", @"lat":@(26.08), @"lon":@(119.3)},
        @{@"name":@"瓦房店", @"lat":@(39.627114), @"lon":@(121.979603)},
        @{@"name":@"即墨", @"lat":@(36.38), @"lon":@(120.45)},
        @{@"name":@"抚顺", @"lat":@(41.97), @"lon":@(123.97)},
        @{@"name":@"玉溪", @"lat":@(24.35), @"lon":@(102.52)},
        @{@"name":@"张家口", @"lat":@(40.82), @"lon":@(114.87)},
        @{@"name":@"阳泉", @"lat":@(37.85), @"lon":@(113.57)},
        @{@"name":@"莱州", @"lat":@(37.177017), @"lon":@(119.942327)},
        @{@"name":@"湖州", @"lat":@(30.86), @"lon":@(120.1)},
        @{@"name":@"汕头", @"lat":@(23.39), @"lon":@(116.69)},
        @{@"name":@"昆山", @"lat":@(31.39), @"lon":@(120.95)},
        @{@"name":@"宁波", @"lat":@(29.86), @"lon":@(121.56)},
        @{@"name":@"湛江", @"lat":@(21.270708), @"lon":@(110.359377)},
        @{@"name":@"揭阳", @"lat":@(23.55), @"lon":@(116.35)},
        @{@"name":@"荣成", @"lat":@(37.16), @"lon":@(122.41)},
        @{@"name":@"连云港", @"lat":@(34.59), @"lon":@(119.16)},
        @{@"name":@"葫芦岛", @"lat":@(40.711052), @"lon":@(120.836932)},
        @{@"name":@"常熟", @"lat":@(31.64), @"lon":@(120.74)},
        @{@"name":@"东莞", @"lat":@(23.04), @"lon":@(113.75)},
        @{@"name":@"河源", @"lat":@(23.73), @"lon":@(114.68)},
        @{@"name":@"淮安", @"lat":@(33.5), @"lon":@(119.15)},
        @{@"name":@"泰州", @"lat":@(32.49), @"lon":@(119.9)},
        @{@"name":@"南宁", @"lat":@(22.84), @"lon":@(108.33)},
        @{@"name":@"营口", @"lat":@(40.65), @"lon":@(122.18)},
        @{@"name":@"惠州", @"lat":@(23.09), @"lon":@(114.4)},
        @{@"name":@"江阴", @"lat":@(31.91), @"lon":@(120.26)},
        @{@"name":@"蓬莱", @"lat":@(37.8), @"lon":@(120.75)},
        @{@"name":@"韶关", @"lat":@(24.84), @"lon":@(113.62)},
        @{@"name":@"嘉峪关", @"lat":@(39.77313), @"lon":@(98.289152)},
        @{@"name":@"广州", @"lat":@(23.16), @"lon":@(113.23)},
        @{@"name":@"延安", @"lat":@(36.6), @"lon":@(109.47)},
        @{@"name":@"太原", @"lat":@(37.87), @"lon":@(112.53)},
        @{@"name":@"清远", @"lat":@(23.7), @"lon":@(113.01)},
        @{@"name":@"中山", @"lat":@(22.52), @"lon":@(113.38)},
        @{@"name":@"昆明", @"lat":@(25.04), @"lon":@(102.73)},
        @{@"name":@"寿光", @"lat":@(36.86), @"lon":@(118.73)},
        @{@"name":@"盘锦", @"lat":@(41.119997), @"lon":@(122.070714)},
        @{@"name":@"长治", @"lat":@(36.18), @"lon":@(113.08)},
        @{@"name":@"深圳", @"lat":@(22.62), @"lon":@(114.07)},
        @{@"name":@"珠海", @"lat":@(22.3), @"lon":@(113.52)},
        @{@"name":@"宿迁", @"lat":@(33.96), @"lon":@(118.3)},
        @{@"name":@"咸阳", @"lat":@(34.36), @"lon":@(108.72)},
        @{@"name":@"铜川", @"lat":@(35.09), @"lon":@(109.11)},
        @{@"name":@"平度", @"lat":@(36.77), @"lon":@(119.97)},
        @{@"name":@"佛山", @"lat":@(23.05), @"lon":@(113.11)},
        @{@"name":@"海口", @"lat":@(20.02), @"lon":@(110.35)},
        @{@"name":@"江门", @"lat":@(22.61), @"lon":@(113.06)},
        @{@"name":@"章丘", @"lat":@(36.72), @"lon":@(117.53)},
        @{@"name":@"肇庆", @"lat":@(23.05), @"lon":@(112.44)},
        @{@"name":@"大连", @"lat":@(38.92), @"lon":@(121.62)},
        @{@"name":@"临汾", @"lat":@(36.08), @"lon":@(111.5)},
        @{@"name":@"吴江", @"lat":@(31.16), @"lon":@(120.63)},
        @{@"name":@"石嘴山", @"lat":@(39.04), @"lon":@(106.39)},
        @{@"name":@"沈阳", @"lat":@(41.8), @"lon":@(123.38)},
        @{@"name":@"苏州", @"lat":@(31.32), @"lon":@(120.62)},
        @{@"name":@"茂名", @"lat":@(21.68), @"lon":@(110.88)},
        @{@"name":@"嘉兴", @"lat":@(30.77), @"lon":@(120.76)},
        @{@"name":@"长春", @"lat":@(43.88), @"lon":@(125.35)},
        @{@"name":@"胶州", @"lat":@(36.264622), @"lon":@(120.03336)},
        @{@"name":@"银川", @"lat":@(38.47), @"lon":@(106.27)},
        @{@"name":@"张家港", @"lat":@(31.875428), @"lon":@(120.555821)},
        @{@"name":@"三门峡", @"lat":@(34.76), @"lon":@(111.19)},
        @{@"name":@"锦州", @"lat":@(41.13), @"lon":@(121.15)},
        @{@"name":@"南昌", @"lat":@(28.68), @"lon":@(115.89)},
        @{@"name":@"柳州", @"lat":@(24.33), @"lon":@(109.4)},
        @{@"name":@"三亚", @"lat":@(18.252847), @"lon":@(109.511909)},
        @{@"name":@"自贡", @"lat":@(29.33903), @"lon":@(104.778442)},
        @{@"name":@"吉林", @"lat":@(43.87), @"lon":@(126.57)},
        @{@"name":@"阳江", @"lat":@(21.85), @"lon":@(111.95)},
        @{@"name":@"泸州", @"lat":@(28.91), @"lon":@(105.39)},
        @{@"name":@"西宁", @"lat":@(36.56), @"lon":@(101.74)},
        @{@"name":@"宜宾", @"lat":@(29.77), @"lon":@(104.56)},
        @{@"name":@"呼和浩特", @"lat":@(40.82), @"lon":@(111.65)},
        @{@"name":@"成都", @"lat":@(30.67), @"lon":@(104.06)},
        @{@"name":@"大同", @"lat":@(40.12), @"lon":@(113.3)},
        @{@"name":@"镇江", @"lat":@(32.2), @"lon":@(119.44)},
        @{@"name":@"桂林", @"lat":@(25.29), @"lon":@(110.28)},
        @{@"name":@"张家界", @"lat":@(29.117096), @"lon":@(110.479191)},
        @{@"name":@"宜兴", @"lat":@(31.36), @"lon":@(119.82)},
        @{@"name":@"北海", @"lat":@(21.49), @"lon":@(109.12)},
        @{@"name":@"西安", @"lat":@(34.27), @"lon":@(108.95)},
        @{@"name":@"金坛", @"lat":@(31.74), @"lon":@(119.56)},
        @{@"name":@"东营", @"lat":@(37.46), @"lon":@(118.49)},
        @{@"name":@"牡丹江", @"lat":@(44.6), @"lon":@(129.58)},
        @{@"name":@"遵义", @"lat":@(27.7), @"lon":@(106.9)},
        @{@"name":@"绍兴", @"lat":@(30.01), @"lon":@(120.58)},
        @{@"name":@"扬州", @"lat":@(32.39), @"lon":@(119.42)},
        @{@"name":@"常州", @"lat":@(31.79), @"lon":@(119.95)},
        @{@"name":@"潍坊", @"lat":@(36.62), @"lon":@(119.1)},
        @{@"name":@"重庆", @"lat":@(29.59), @"lon":@(106.54)},
        @{@"name":@"台州", @"lat":@(28.656386), @"lon":@(121.420757)},
        @{@"name":@"南京", @"lat":@(32.04), @"lon":@(118.78)},
        @{@"name":@"滨州", @"lat":@(37.36), @"lon":@(118.03)},
        @{@"name":@"贵阳", @"lat":@(26.57), @"lon":@(106.71)},
        @{@"name":@"无锡", @"lat":@(31.59), @"lon":@(120.29)},
        @{@"name":@"本溪", @"lat":@(41.3), @"lon":@(123.73)},
        @{@"name":@"克拉玛依", @"lat":@(45.59), @"lon":@(84.77)},
        @{@"name":@"渭南", @"lat":@(34.52), @"lon":@(109.5)},
        @{@"name":@"马鞍山", @"lat":@(31.56), @"lon":@(118.48)},
        @{@"name":@"宝鸡", @"lat":@(34.38), @"lon":@(107.15)},
        @{@"name":@"焦作", @"lat":@(35.24), @"lon":@(113.21)},
        @{@"name":@"句容", @"lat":@(31.95), @"lon":@(119.16)},
        @{@"name":@"北京", @"lat":@(39.92), @"lon":@(116.46)},
        @{@"name":@"徐州", @"lat":@(34.26), @"lon":@(117.2)},
        @{@"name":@"衡水", @"lat":@(37.72), @"lon":@(115.72)},
        @{@"name":@"包头", @"lat":@(40.58), @"lon":@(110)},
        @{@"name":@"绵阳", @"lat":@(31.48), @"lon":@(104.73)},
        @{@"name":@"乌鲁木齐", @"lat":@(43.77), @"lon":@(87.68)},
        @{@"name":@"枣庄", @"lat":@(34.86), @"lon":@(117.57)},
        @{@"name":@"杭州", @"lat":@(30.26), @"lon":@(120.19)},
        @{@"name":@"淄博", @"lat":@(36.78), @"lon":@(118.05)},
        @{@"name":@"鞍山", @"lat":@(41.12), @"lon":@(122.85)},
        @{@"name":@"溧阳", @"lat":@(31.43), @"lon":@(119.48)},
        @{@"name":@"库尔勒", @"lat":@(41.68), @"lon":@(86.06)},
        @{@"name":@"安阳", @"lat":@(36.1), @"lon":@(114.35)},
        @{@"name":@"开封", @"lat":@(34.79), @"lon":@(114.35)},
        @{@"name":@"济南", @"lat":@(36.65), @"lon":@(117)},
        @{@"name":@"德阳", @"lat":@(31.13), @"lon":@(104.37)},
        @{@"name":@"温州", @"lat":@(28.01), @"lon":@(120.65)},
        @{@"name":@"九江", @"lat":@(29.71), @"lon":@(115.97)},
        @{@"name":@"邯郸", @"lat":@(36.6), @"lon":@(114.47)},
        @{@"name":@"临安", @"lat":@(30.23), @"lon":@(119.72)},
        @{@"name":@"兰州", @"lat":@(36.03), @"lon":@(103.73)},
        @{@"name":@"沧州", @"lat":@(38.33), @"lon":@(116.83)},
        @{@"name":@"临沂", @"lat":@(35.05), @"lon":@(118.35)},
        @{@"name":@"南充", @"lat":@(30.837793), @"lon":@(106.110698)},
        @{@"name":@"天津", @"lat":@(39.13), @"lon":@(117.2)},
        @{@"name":@"富阳", @"lat":@(30.07), @"lon":@(119.95)},
        @{@"name":@"泰安", @"lat":@(36.18), @"lon":@(117.13)},
        @{@"name":@"诸暨", @"lat":@(29.71), @"lon":@(120.23)},
        @{@"name":@"郑州", @"lat":@(34.76), @"lon":@(113.65)},
        @{@"name":@"哈尔滨", @"lat":@(45.75), @"lon":@(126.63)},
        @{@"name":@"聊城", @"lat":@(36.45), @"lon":@(115.97)},
        @{@"name":@"芜湖", @"lat":@(31.33), @"lon":@(118.38)},
        @{@"name":@"唐山", @"lat":@(39.63), @"lon":@(118.02)},
        @{@"name":@"平顶山", @"lat":@(33.75), @"lon":@(113.29)},
        @{@"name":@"邢台", @"lat":@(37.05), @"lon":@(114.48)},
        @{@"name":@"德州", @"lat":@(37.45), @"lon":@(116.29)},
        @{@"name":@"济宁", @"lat":@(35.38), @"lon":@(116.59)},
        @{@"name":@"荆州", @"lat":@(30.335165), @"lon":@(112.239741)},
        @{@"name":@"宜昌", @"lat":@(30.7), @"lon":@(111.3)},
        @{@"name":@"义乌", @"lat":@(29.32), @"lon":@(120.06)},
        @{@"name":@"丽水", @"lat":@(28.45), @"lon":@(119.92)},
        @{@"name":@"洛阳", @"lat":@(34.7), @"lon":@(112.44)},
        @{@"name":@"秦皇岛", @"lat":@(39.95), @"lon":@(119.57)},
        @{@"name":@"株洲", @"lat":@(27.83), @"lon":@(113.16)},
        @{@"name":@"石家庄", @"lat":@(38.03), @"lon":@(114.48)},
        @{@"name":@"莱芜", @"lat":@(36.19), @"lon":@(117.67)},
        @{@"name":@"常德", @"lat":@(29.05), @"lon":@(111.69)},
        @{@"name":@"保定", @"lat":@(38.85), @"lon":@(115.48)},
        @{@"name":@"湘潭", @"lat":@(27.87), @"lon":@(112.91)},
        @{@"name":@"金华", @"lat":@(29.12), @"lon":@(119.64)},
        @{@"name":@"岳阳", @"lat":@(29.37), @"lon":@(113.09)},
        @{@"name":@"长沙", @"lat":@(28.21), @"lon":@(113)},
        @{@"name":@"衢州", @"lat":@(28.97), @"lon":@(118.88)},
        @{@"name":@"廊坊", @"lat":@(39.53), @"lon":@(116.7)},
        @{@"name":@"菏泽", @"lat":@(35.23375), @"lon":@(115.480656)},
        @{@"name":@"合肥", @"lat":@(31.86), @"lon":@(117.27)},
        @{@"name":@"武汉", @"lat":@(30.52), @"lon":@(114.31)},
        @{@"name":@"大庆", @"lat":@(46.58), @"lon":@(125.03)},
    ];
}
// SSID 池：国内真实路由器/光猫默认命名习惯，后缀补十六进制。
static NSArray<NSString *> *SSID_POOL(void) {
    return @[@"TP-LINK_", @"TP-LINK_5G_", @"CMCC-", @"CMCC-5G-", @"ChinaNet-",
             @"ChinaNet-5G-", @"HUAWEI-", @"HONOR-", @"Xiaomi_", @"Redmi_",
             @"MERCURY_", @"FAST_", @"Tenda_", @"H3C_", @"Ruijie_", @"ZTE-",
             @"MEIZU_", @"OPPO_", @"vivo_", @"360WiFi-"];
}
// 运营商池（MCC 460 + 真实 MNC）。
static NSArray<NSDictionary *> *CARRIER_POOL(void) {
    return @[
        @{@"carrier":@"中国移动", @"carrierISO":@"cn", @"carrierMCC":@"460", @"carrierMNC":@"00"},
        @{@"carrier":@"中国联通", @"carrierISO":@"cn", @"carrierMCC":@"460", @"carrierMNC":@"01"},
        @{@"carrier":@"中国电信", @"carrierISO":@"cn", @"carrierMCC":@"460", @"carrierMNC":@"03"},
        @{@"carrier":@"中国广电", @"carrierISO":@"cn", @"carrierMCC":@"460", @"carrierMNC":@"15"},
    ];
}
// 网络制式池：2G/3G/4G/5G 为驻网制式，WiFi 表示仅连 WiFi 无蜂窝。
static NSArray<NSString *> *RADIO_POOL(void) {
    return @[@"5G", @"4G", @"3G", @"2G", @"WiFi"];
}

// 设置文件：壳的设置页勾选结果；某组为空数组表示该组整个池子全随机。
static NSString * const kSettingsFile = @"/var/mobile/Switcher/settings.json";
static NSDictionary *loadSettings(void) {
    NSData *d = [NSData dataWithContentsOfFile:kSettingsFile];
    if (d) {
        id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([o isKindOfClass:NSDictionary.class]) return o;
    }
    return @{};
}
static NSArray *settingsList(NSDictionary *s, NSString *key) {
    id v = s[key];
    return [v isKindOfClass:NSArray.class] ? v : @[];
}
// 勾选非空时只在勾选项里取；勾选项全部失效则回落整池，避免抽空。
static NSArray *filterPool(NSArray *pool, NSArray *allowed, NSString *key) {
    if (!allowed.count) return pool;
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *o in pool) {
        if ([allowed containsObject:o[key]]) [out addObject:o];
    }
    return out.count ? out : pool;
}

// 5G 能力按机型判定：iPhone13,x（iPhone 12 系列）起才有 5G 基带。
static BOOL deviceSupports5G(NSString *pt) {
    if (pt.length < 8) return NO;
    int gen = [[pt substringWithRange:NSMakeRange(6, 2)] intValue];
    return gen >= 13;
}

// 补齐画像缺失字段；已有值保留不覆盖。
#pragma mark - 机型硬规格（CPU / GPU / 电池 / 摄像头 / 认证方式）

// 参数池只有机型名和屏幕信息，CPU/GPU/电池这些按产品类型分段给真实规格，
// 保证“机型 ↔ 参数”自洽（A11 的机器不会报 A15、iPhone 8 不会报 Face ID）。
static NSDictionary *specForDevice(NSDictionary *dev) {
    NSString *pt = dev[@"productType"] ?: @"";
    NSString *model = dev[@"model"] ?: @"";
    NSString *cpu = @"A13 Bionic";
    NSNumber *cores = @6, *freq = @2.66, *gpuCores = @4;
    NSString *gpu = @"A13 GPU";
    NSString *front = @"1200万像素";
    NSString *video = @"4K@60fps";
    BOOL faceID = YES;

    if ([pt hasPrefix:@"iPhone10,"]) {
        cpu = @"A11 Bionic"; freq = @2.39; gpu = @"A11 GPU"; gpuCores = @3; front = @"700万像素";
        if (![pt isEqualToString:@"iPhone10,3"] && ![pt isEqualToString:@"iPhone10,6"]) faceID = NO;
    } else if ([pt hasPrefix:@"iPhone11,"]) {
        cpu = @"A12 Bionic"; freq = @2.49; gpu = @"A12 GPU";
        if ([pt isEqualToString:@"iPhone11,8"]) front = @"700万像素";
    } else if ([pt hasPrefix:@"iPhone12,"]) {
        cpu = @"A13 Bionic"; freq = @2.66; gpu = @"A13 GPU";
        if ([pt isEqualToString:@"iPhone12,8"]) faceID = NO;
    } else if ([pt hasPrefix:@"iPhone13,"]) {
        cpu = @"A14 Bionic"; freq = @3.10; gpu = @"A14 GPU";
    } else if ([pt hasPrefix:@"iPhone14,"]) {
        cpu = @"A15 Bionic"; freq = @3.23; gpu = @"A15 GPU"; gpuCores = @5;
    } else if ([pt hasPrefix:@"iPhone15,"]) {
        cpu = @"A16 Bionic"; freq = @3.46; gpu = @"A16 GPU"; gpuCores = @5;
        // 15,2 = 15 Pro、15,3 = 15 Pro Max 才是 A17 Pro；15,4/15,5 是 15 / 15 Plus（A16）
        if ([pt isEqualToString:@"iPhone15,2"] || [pt isEqualToString:@"iPhone15,3"]) {
            cpu = @"A17 Pro"; gpu = @"A17 Pro GPU"; gpuCores = @6; freq = @3.78;
        }
    } else if ([pt hasPrefix:@"iPhone16,"] || [pt hasPrefix:@"iPhone17,"]) {
        cpu = @"A18"; freq = @4.04; gpu = @"A18 GPU"; gpuCores = @5;
    }

    NSDictionary *mahTable = @{
        @"iPhone 8": @1821, @"iPhone 8 Plus": @2691, @"iPhone X": @2716,
        @"iPhone XS": @2658, @"iPhone XS Max": @3174, @"iPhone XR": @2942,
        @"iPhone 11": @3110, @"iPhone 11 Pro": @3046, @"iPhone 11 Pro Max": @3969,
        @"iPhone SE (2nd generation)": @1821, @"iPhone SE (3rd generation)": @2018,
        @"iPhone 12 mini": @2227, @"iPhone 12": @2815, @"iPhone 12 Pro": @2815, @"iPhone 12 Pro Max": @3687,
        @"iPhone 13 mini": @2406, @"iPhone 13": @3227, @"iPhone 13 Pro": @3095, @"iPhone 13 Pro Max": @4352,
        @"iPhone 14": @3279, @"iPhone 14 Plus": @4325, @"iPhone 14 Pro": @3200, @"iPhone 14 Pro Max": @4323,
        @"iPhone 15": @3349, @"iPhone 15 Plus": @4383, @"iPhone 15 Pro": @3274, @"iPhone 15 Pro Max": @4441,
        @"iPhone 16": @3561, @"iPhone 16 Plus": @4674, @"iPhone 16 Pro": @3582, @"iPhone 16 Pro Max": @4685,
    };
    NSNumber *mah = mahTable[model] ?: @3110;

    return @{@"cpu": cpu, @"cores": cores, @"freq": freq, @"gpu": gpu, @"gpuCores": gpuCores,
             @"mah": mah, @"faceID": @(faceID), @"front": front, @"video": video};
}

static NSDictionary *ensureProfile(NSString *dir, NSString *account) {
    NSMutableDictionary *prof = [readProfileJSON(dir) mutableCopy] ?: [NSMutableDictionary dictionary];
    // 校正旧遗留：数值字段若被存成字符串，清空后由下方 fill 以 NSNumber 重写。
    for (NSString *k in @[@"batteryLevel", @"brightness", @"uptime",
                         @"latitude", @"longitude", @"memoryGB", @"diskGB", @"screenPPI"]) {
        if (prof[k] && [prof[k] isKindOfClass:NSString.class]) prof[k] = nil;
    }
    // 种子用真随机：只有画像不存在（清理后首次派生）时才会落一套新参数；
    // 已有 profile.json 不会被覆写，所以同一环境的指纹依旧稳定。
    pseed_with([NSString stringWithFormat:@"%@-%u", account ?: @"", arc4random()]);

    NSDictionary *st = loadSettings();
    NSArray *devPool = filterPool(DEVICE_POOL(), settingsList(st, @"devices"), @"productType");
    NSArray *carPool = filterPool(CARRIER_POOL(), settingsList(st, @"carriers"), @"carrier");
    NSArray *cityPool = filterPool(CITY_POOL(), settingsList(st, @"cities"), @"name");

    // 已有画像就按它对齐：机型 / 运营商 / 城市锁死，只补缺字段。
    // 否则老备份补字段时会拿到“另一台随机机型”的 CPU / 电池，出现 15 Plus 配 A17 Pro 这种自相矛盾。
    NSDictionary *dev = nil;
    NSString *havePT = prof[@"productType"];
    if (havePT.length) {
        for (NSDictionary *d in devPool) if ([d[@"productType"] isEqualToString:havePT]) { dev = d; break; }
    }
    if (!dev) dev = devPool[prnd_n((uint32_t)devPool.count)];

    NSDictionary *car = nil;
    NSString *haveCar = prof[@"carrier"];
    if (haveCar.length) {
        for (NSDictionary *c in carPool) if ([c[@"carrier"] isEqualToString:haveCar]) { car = c; break; }
    }
    if (!car) car = carPool[prnd_n((uint32_t)carPool.count)];

    NSDictionary *city = nil;
    NSString *haveCity = prof[@"locationName"];
    if (haveCity.length) {
        for (NSDictionary *c in cityPool) if ([c[@"name"] isEqualToString:haveCity]) { city = c; break; }
    }
    if (!city) city = cityPool[prnd_n((uint32_t)cityPool.count)];
    NSArray *ssidPre = SSID_POOL();

    // 容量：先按机型真实容量档，再按设置页勾选过滤。
    NSArray *diskAll = dev[@"disks"] ?: @[@128, @256, @512];
    NSArray *diskSel = settingsList(st, @"disks");
    NSMutableArray *disk = [NSMutableArray array];
    for (NSNumber *n in diskAll) {
        if (!diskSel.count || [diskSel containsObject:n] || [diskSel containsObject:[n stringValue]]) [disk addObject:n];
    }
    if (!disk.count) disk = [diskAll mutableCopy];

    // 网络制式：5G 需机型支持；广电只有 4G/5G，不出 2G/3G。
    NSArray *radioSel = settingsList(st, @"radios");
    BOOL fiveG = deviceSupports5G(dev[@"productType"]);
    BOOL isCbn = [car[@"carrier"] isEqualToString:@"中国广电"];
    NSMutableArray<NSString *> *radioOk = [NSMutableArray array];
    for (NSString *r in RADIO_POOL()) {
        if (radioSel.count && ![radioSel containsObject:r]) continue;
        if ([r isEqualToString:@"5G"] && !fiveG) continue;
        if (isCbn && ([r isEqualToString:@"3G"] || [r isEqualToString:@"2G"])) continue;
        [radioOk addObject:r];
    }
    if (!radioOk.count) [radioOk addObject:fiveG ? @"5G" : @"4G"];

    // 系统版本：设备出厂版本之后 + 设置页勾选 + 真实 build。
    NSArray *verSel = settingsList(st, @"versions");
    NSMutableArray<NSDictionary *> *osOk = [NSMutableArray array];
    double minNum = [dev[@"osMin"] doubleValue];
    for (NSDictionary *o in OS_POOL()) {
        if ([o[@"num"] doubleValue] < minNum) continue;
        if (verSel.count && ![verSel containsObject:o[@"v"]]) continue;
        [osOk addObject:o];
    }
    if (!osOk.count) {
        for (NSDictionary *o in OS_POOL()) {
            if ([o[@"num"] doubleValue] >= minNum) [osOk addObject:o];
        }
    }
    NSDictionary *osPick = osOk.count ? osOk[prnd_n((uint32_t)osOk.count)] : OS_POOL().lastObject;

    void (^fill)(NSString *, id) = ^(NSString *k, id v) {
        if (!prof[k] || [prof[k] description].length == 0) prof[k] = v;
    };

    fill(@"idfv", p_randUUID());
    fill(@"idfa", p_randUUID());
    fill(@"udid", p_randUDID(dev[@"chip"]));
    fill(@"deviceSerial", p_randSerial());
    fill(@"deviceBoard", dev[@"deviceBoard"]);
    fill(@"productType", dev[@"productType"]);
    fill(@"model", dev[@"model"]);
    fill(@"screen", dev[@"screen"]);
    fill(@"screenSize", dev[@"screenSize"]);
    fill(@"screenPPI", dev[@"screenPPI"]);
    fill(@"memoryGB", dev[@"memoryGB"]);
    fill(@"radio", radioOk[prnd_n((uint32_t)radioOk.count)]);
    fill(@"productVersion", osPick[@"v"]);
    fill(@"buildNumber", osPick[@"build"]);
    // 真机 iPhone 的默认设备名就是 “iPhone”，不造 iPhone-a1b2c3 这种不存在的名字。
    fill(@"deviceName", @"iPhone");
    fill(@"wifiAddress", p_randMac());
    fill(@"blueAddress", p_randMac());
    fill(@"bluetoothName", prof[@"deviceName"]);
    fill(@"regionCode", @"CN");
    fill(@"language", @"zh-Hans");
    fill(@"localeIdentifier", @"zh_CN");
    fill(@"timezone", @"Asia/Shanghai");
    fill(@"carrier", car[@"carrier"]);
    fill(@"carrierISO", car[@"carrierISO"]);
    fill(@"carrierMCC", car[@"carrierMCC"]);
    fill(@"carrierMNC", car[@"carrierMNC"]);
    fill(@"bssid", p_randMac());
    fill(@"ssid", [ssidPre[prnd_n((uint32_t)ssidPre.count)] stringByAppendingString:p_randHex(2)]);
    fill(@"diskGB", disk[prnd_n((uint32_t)disk.count)]);
    fill(@"batteryLevel", [NSNumber numberWithDouble:0.25 + (prnd() % 700) / 1000.0]);
    fill(@"brightness", [NSNumber numberWithDouble:0.20 + (prnd() % 700) / 1000.0]);
    unsigned int up = 86400 + prnd_n(7776000 - 86400);
    unsigned long long nowTs = (unsigned long long)[[NSDate date] timeIntervalSince1970];
    NSDictionary *spec = specForDevice(dev);
    NSArray *colors = @[@"黑色", @"白色", @"金色", @"银色", @"深空灰色", @"午夜色", @"星光色", @"蓝色", @"紫色", @"红色", @"钛金属色"];

    fill(@"uptime", @(up));
    fill(@"bootTime", @(nowTs - up));
    fill(@"cpuModel", spec[@"cpu"]);
    fill(@"cpuCores", spec[@"cores"]);
    fill(@"cpuFreq", spec[@"freq"]);
    fill(@"gpuModel", spec[@"gpu"]);
    fill(@"gpuCores", spec[@"gpuCores"]);
    fill(@"batteryCapacity", spec[@"mah"]);
    fill(@"batteryState", @"unplugged");
    fill(@"charging", @NO);
    fill(@"certMethod", [spec[@"faceID"] boolValue] ? @"Face ID" : @"Touch ID");
    fill(@"cameraRear", @"1200万像素");
    fill(@"cameraFront", spec[@"front"]);
    fill(@"videoRecording", spec[@"video"]);
    fill(@"deviceColor", colors[prnd_n((uint32_t)colors.count)]);
    fill(@"volume", [NSNumber numberWithDouble:0.20 + (prnd() % 600) / 1000.0]);
    fill(@"deviceToken", [[p_randHex(32) uppercaseString] copy]);
    fill(@"keychainId", p_randUUID());
    fill(@"sandboxId", p_randUUID());
    fill(@"wyCaid", p_randHex(16));
    fill(@"caidDisk", @(prnd_n(999999)));
    fill(@"caidMem", @(prnd_n(999999)));
    fill(@"caidBoot", @(nowTs - prnd_n(86400)));
    fill(@"caidInit", @(nowTs - up - prnd_n(2592000)));
    fill(@"caidSysFile", @(nowTs - prnd_n(604800)));
    fill(@"wifiRSSI", @(-(35 + prnd_n(40))));
    fill(@"cellRSSI", @(-(60 + prnd_n(45))));
    fill(@"wifiBars", @(2 + prnd_n(3)));
    fill(@"wifiPercent", @(30 + prnd_n(60)));
    fill(@"cellBars", @(2 + prnd_n(3)));
    fill(@"cellPercent", @(35 + prnd_n(60)));
    fill(@"simCount", @1);
    fill(@"simMode", @"single");
    fill(@"simDisplay", @"单卡");
    fill(@"simSlot", @(1 + prnd_n(2)));
    fill(@"networkType", radioOk[prnd_n((uint32_t)radioOk.count)]);
    fill(@"routerAddress", prof[@"bssid"] ?: p_randMac());
    NSString *ver = prof[@"productVersion"] ?: @"";
    NSString *verU = [ver stringByReplacingOccurrencesOfString:@"." withString:@"_"];
    fill(@"browserUA", [NSString stringWithFormat:
        @"Mozilla/5.0 (iPhone; CPU iPhone OS %@ like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
        verU]);
    fill(@"carrierDisplayName", car[@"carrier"]);
    fill(@"latitude", city[@"lat"]);
    fill(@"longitude", city[@"lon"]);
    fill(@"locationName", city[@"name"]);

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
    NSData *d = sh_raw([NSString stringWithFormat:@"cat '%@' 2>/dev/null", [dir stringByAppendingPathComponent:kRelCmdResult]]);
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
    for (int i = 0; i < 8; i++) {  // 最多约 4 秒，超时不阻塞主流程
        usleep(500 * 1000);
        NSDictionary *r = readCmdResult(dir);
        if (r && [r[@"token"] isEqualToString:token]) { result = r; break; }
    }
    sh([NSString stringWithFormat:@"rm -f '%@' '%@'", cmdPath, resPath]);
    return result;
}

static void killApp(void) {
    // 先礼后兵：SIGTERM 给它自己退出的机会（能正常把缓存刷盘），
    // 1.5 秒还不走就 SIGKILL，否则后面打 tar 会抓到写了一半的容器。
    sh([NSString stringWithFormat:@"killall %@ 2>/dev/null", targetExec()]);
    for (int i = 0; i < 3; i++) {
        usleep(500 * 1000);
        NSString *ps = sh_out([NSString stringWithFormat:@"ps -e -o comm= 2>/dev/null | grep -x '%@'", targetExec()]);
        if (ps.length == 0) return;
    }
    sh([NSString stringWithFormat:@"killall -9 %@ 2>/dev/null", targetExec()]);
    for (int i = 0; i < 6; i++) {
        usleep(500 * 1000);
        NSString *ps = sh_out([NSString stringWithFormat:@"ps -e -o comm= 2>/dev/null | grep -x '%@'", targetExec()]);
        if (ps.length == 0) return;
    }
    helper_log(@"killApp 超时：进程仍在运行");
}

// 只读探测：目标 App 此刻是否在运行。助手绝不主动拉起它，只在自己的容器/文件上作业。
static BOOL appRunning(void) {
    NSString *ps = sh_out([NSString stringWithFormat:@"ps -e -o comm= 2>/dev/null | grep -x '%@'", targetExec()]);
    return ps.length > 0;
}

#pragma mark - 快照操作

// 清空目标容器里会被快照接管的内容（一次 fork 干完，避免十几次进程创建）。
static void wipeContainer(NSString *dir) {
    NSMutableArray *rm = [NSMutableArray array];
    for (NSString *rel in [INCLUDE() arrayByAddingObjectsFromArray:WIPE_EXTRA()]) {
        [rm addObject:[NSString stringWithFormat:@" rm -rf '%@/%@';", dir, rel]];
    }
    NSMutableArray *mk = [NSMutableArray array];
    for (NSString *rel in INCLUDE()) {
        [mk addObject:[NSString stringWithFormat:@" mkdir -p '%@/%@';", dir, rel]];
    }
    sh([NSString stringWithFormat:@"%@%@", [rm componentsJoinedByString:@""], [mk componentsJoinedByString:@""]]);
    sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid, dir]);
}

// 偏好文件被换掉后必须让 cfprefsd 丢掉内存缓存，否则它会用旧值回写、App 也读到旧账号。
static void flushPrefs(void) {
    sh(@"killall -9 cfprefsd 2>/dev/null");
}

static NSString *timestampNameFor(NSDate *date) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyy-MM-dd-HH-mm-ss";
    return [f stringFromDate:date ?: [NSDate date]];
}

static NSString *timestampName(void) {
    return timestampNameFor([NSDate date]);
}

// 凭证条目数直接从"已经打好的 tar"里数，保证与包里实际内容一致
// （早先在容器目录里读，读到的和实际打进去的不是同一份，meta 里一直是 0）。
static NSInteger keychainCountInTar(NSString *tar) {
    NSString *out = sh_out([NSString stringWithFormat:
        @"tar -xOf '%@' Documents/.session/keychain.json 2>/dev/null | grep -c '\"class\"' 2>/dev/null", tar]);
    NSInteger n = out.integerValue;
    return n > 0 ? n : 0;
}

static NSDictionary *cmdBackup(NSString *name) {
    NSDate *t0 = [NSDate date];
    STAGE_TIMER_INIT();
    NSString *dir = resolveDataDir();
    STAGE(@"resolve container");
    if (!dir) return @{@"ok": @NO, @"msg": @"未找到目标容器"};
    NSDictionary *acc = readAccount(dir);
    STAGE(@"read account");
    if (!name.length) name = timestampName();
    if (name.length > 40) return @{@"ok": @NO, @"msg": @"备份名过长"};
    // 名字只挡路径分隔符，允许中文，方便按号/按环境命名。
    if ([name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/:\\"]].location != NSNotFound) {
        return @{@"ok": @NO, @"msg": @"备份名不能包含 / \\ :"};
    }

    // 先补齐/固定画像（已有值保留），随容器一起打包；钥匙串由注入层在进程内导出。
    NSDictionary *profile = ensureProfile(dir, acc[@"account"] ?: @"");
    STAGE(@"ensure profile");

    // 助手只搬自己的东西：不拉起目标 App。若它恰好正在运行，顺手让它把 group 凭证导出到
    // .session/keychain.json；没在运行就跳过，不干扰用户。
    if (appRunning() && helper_dispatch(dir, @"export-keychain") == nil) {
        helper_log(@"backup keychain export timeout (app running)");
    } else if (!appRunning()) {
        helper_log(@"backup keychain export skipped (app not running)");
    }
    STAGE(@"keychain export");

    // 打包前先让目标进程停下并刷掉偏好缓存，避免抓到写一半的 plist（不拉起、不跳转）。
    if (appRunning()) { killApp(); flushPrefs(); }
    // 进程退出后 cfprefsd / 缓存守护可能还有一次异步落盘，留一点静默再打包。
    usleep(400 * 1000);
    STAGE(@"pre-flush");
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
    STAGE(@"tar container");
    if (sh([NSString stringWithFormat:@"tar -tf '%@' >/dev/null", tar]) != 0) {
        sh([NSString stringWithFormat:@"rm -rf '%@'", staging]);
        return @{@"ok": @NO, @"msg": @"归档校验失败"};
    }
    STAGE(@"verify archive");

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
    STAGE(@"tar app groups");

    NSInteger kcCount = keychainCountInTar(tar);
    if (kcCount <= 0) {
        helper_log([NSString stringWithFormat:@"backup %@ 无钥匙串凭证（App 登录后没抄过分，切回去要重新登录）", name]);
    } else {
        helper_log([NSString stringWithFormat:@"backup %@ 带凭证 %ld 条", name, (long)kcCount]);
    }
    NSMutableDictionary *meta = [@{
        @"name": name,
        @"phone": acc[@"account"] ?: @"",
        @"masked": acc[@"masked"] ?: @"",
        @"loggedIn": acc[@"loggedIn"] ?: @NO,
        @"created": timestampName(),
        @"groups": groupDirs,
        // 这条备份带了几条钥匙串凭证：0 说明切回去还得重新登录
        @"keychain": @(kcCount),
        // 这条备份是给哪个 App 备的：列表副标题就用它（换目标应用后备份能分得清）
        @"app": targetInfo()[@"name"] ?: @"中国移动",
        @"bundle": targetBundle() ?: @"",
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
    STAGE(@"commit staging");
    NSMutableArray *profs = [NSMutableArray array];
    for (NSDictionary *p in reg[@"profiles"]) {
        if (![p[@"name"] isEqualToString:name]) [profs addObject:p];
    }
    [profs addObject:meta];
    reg[@"profiles"] = profs;
    reg[@"active"] = name;
    saveRegistry(reg);

    helper_log([NSString stringWithFormat:@"backup done total=%.2fs", [[NSDate date] timeIntervalSinceDate:t0]]);
    return @{@"ok": @YES, @"msg": [NSString stringWithFormat:@"已备份 %@", name], @"profile": meta};
}

static NSDictionary *cmdRestore(NSString *name) {
    NSDate *t0 = [NSDate date];
    NSMutableDictionary *reg = loadRegistry();
    NSDictionary *prof = nil;
    for (NSDictionary *p in reg[@"profiles"]) {
        if ([p[@"name"] isEqualToString:name]) { prof = p; break; }
    }
    if (!prof) return @{@"ok": @NO, @"msg": @"备份不存在"};
    STAGE_TIMER_INIT();
    NSString *dir = resolveDataDir();
    STAGE(@"resolve container");
    if (!dir) return @{@"ok": @NO, @"msg": @"未找到目标容器"};

    // 只是让目标进程停下，避免它把内存数据回写覆盖刚解开的容器；全程不拉起、不跳转。
    killApp();
    STAGE(@"kill app");
    flushPrefs();
    STAGE(@"flush prefs");
    wipeContainer(dir);
    STAGE(@"wipe container");

    NSString *tar = [kProfileDir stringByAppendingPathComponent:
                    [name stringByAppendingPathComponent:@"container.tar"]];
    if (sh([NSString stringWithFormat:@"tar -xpf '%@' -C '%@'", tar, dir]) != 0) {
        return @{@"ok": @NO, @"msg": @"还原失败"};
    }
    STAGE(@"untar container");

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
    STAGE(@"app groups");

    sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid, dir]);
    STAGE(@"chown");
    // 解包后的偏好必须覆盖 cfprefsd 里的旧缓存，否则可能被旧值回写。
    flushPrefs();
    STAGE(@"flush prefs");
    // 画像（机型/序列号/IDFA/CAID…）跟着备份走：先看登记表，再看包里自带的 profile.json。
    NSDictionary *profile = prof[@"profile"];
    if (![profile isKindOfClass:[NSDictionary class]] || !profile.count) {
        profile = readProfileJSON(dir);
    }
    BOOL profileMissing = !profile.count;
    if (!profileMissing) {
        writeProfileJSON(dir, profile);
        // 老备份字段少（早期版本做的）：按已有型号/运营商/城市补齐缺的项，已有值一律不动。
        NSDictionary *filled = ensureProfile(dir, readAccount(dir)[@"account"] ?: @"");
        if (filled.count) profile = filled;
    } else {
        // 早些版本的备份没存画像：这里补一套并落盘，至少保证环境内稳定，不能再每次还原都换设备。
        helper_log([NSString stringWithFormat:@"restore %@ 无画像，派生新参数", name]);
        profile = ensureProfile(dir, readAccount(dir)[@"account"] ?: @"");
    }

    // 钥匙串只被动处理：进程在跑就当场导回；没跑就留 pending 标记，
    // 等用户自己下次打开 App 时由注入层补导入。助手不拉起、不弹窗、不结束应用。
    NSString *flag = [dir stringByAppendingPathComponent:@"Documents/.session/keychain_pending"];
    if (appRunning()) {
        NSDictionary *kc = helper_dispatch(dir, @"import-keychain");
        if (kc && ![kc[@"ok"] boolValue]) {
            helper_log([NSString stringWithFormat:@"restore keychain import: %@", kc[@"msg"] ?: @""]);
        }
        sh([NSString stringWithFormat:@"rm -f '%@'", flag]);
    } else {
        sh([NSString stringWithFormat:@"mkdir -p '%@'", [flag stringByDeletingLastPathComponent]]);
        sh([NSString stringWithFormat:@"echo '%@' > '%@'", name, flag]);
        sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid,
            [flag stringByDeletingLastPathComponent]]);
        helper_log(@"restore keychain import deferred to next app launch");
    }

    NSDictionary *acc = readAccount(dir);
    reg[@"active"] = name;
    saveRegistry(reg);
    NSMutableDictionary *resp = [@{@"ok": @YES,
        @"msg": [NSString stringWithFormat:@"已还原 %@%@", name,
                 profileMissing ? @"（这条备份没存参数，已重新随机一套，建议再备份一次）" : @""],
        @"account": acc} mutableCopy];
    if (profile) resp[@"profile"] = profile;
    helper_log([NSString stringWithFormat:@"restore done total=%.2fs", [[NSDate date] timeIntervalSinceDate:t0]]);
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

// 新建环境包也按时间戳命名，跟普通备份同一套规则（列表里按名字排就等于按时间排）。
// 同秒撞名就往后顺延一秒，绝不覆盖已经存在的包。
static NSString *nextEnvName(NSDictionary *reg) {
    NSDate *now = [NSDate date];
    for (int i = 0; i < 300; i++) {
        NSString *cand = timestampNameFor([now dateByAddingTimeInterval:i]);
        BOOL exists = NO;
        for (NSDictionary *p in reg[@"profiles"]) {
            if ([p[@"name"] isEqualToString:cand]) { exists = YES; break; }
        }
        if (!exists && ![[NSFileManager defaultManager]
                fileExistsAtPath:[kProfileDir stringByAppendingPathComponent:cand]]) {
            return cand;
        }
    }
    return timestampName();
}

static NSDictionary *cmdReset(void) {
    NSString *dir = resolveDataDir();
    if (!dir) return @{@"ok": @NO, @"msg": @"未找到目标容器"};

    // 1) 先把「现在这个环境」写回它自己的包：这一步会把最新登录信息一起存进去，
    //    所以登录之后再清理，旧包就是更新过的，而不是重新生成一个。
    NSDictionary *reg = loadRegistry();
    NSString *cur = reg[@"active"] ?: @"";
    NSString *savedName = @"";
    NSDictionary *b = cmdBackup(cur);
    if ([b[@"ok"] boolValue]) {
        savedName = b[@"profile"][@"name"] ?: @"";
    } else {
        // 备份没成功就绝不能往下清：清了等于把当前环境抹掉、又没包可还原。
        helper_log([NSString stringWithFormat:@"reset 中止：当前环境备份失败 %@", b[@"msg"] ?: @""]);
        return @{@"ok": @NO, @"msg": [NSString stringWithFormat:@"当前环境备份失败（%@），已中止清理，你的环境没动",
                                      b[@"msg"] ?: @"未知原因"]};
    }

    // 2) 清空当前环境（只停不拉）。
    killApp();
    flushPrefs();
    wipeContainer(dir);
    flushPrefs();

    // 3) 立刻生成一个"新环境"包：全新随机画像 + 空容器，列表里马上就能切回来。
    sh([NSString stringWithFormat:@"rm -f '%@'", profilePath(dir)]);
    NSString *newName = nextEnvName(loadRegistry());
    NSDictionary *nb = cmdBackup(newName);
    NSString *envName = [nb[@"ok"] boolValue] ? (nb[@"profile"][@"name"] ?: @"") : @"";
    if (envName.length) {
        NSMutableDictionary *r2 = loadRegistry();
        r2[@"active"] = envName;
        saveRegistry(r2);
    }

    NSString *msg = [NSString stringWithFormat:@"已更新 %@，当前切到 %@（空环境，可直接登录）",
                     savedName.length ? savedName : @"当前环境", envName.length ? envName : @"新环境"];
    // 4) 新环境必须从"零凭证"开始。此刻 App 没在跑，清不了它的钥匙串，
    //    于是留一个标记：下次 App 自己启动时，注入层先清空钥匙串，再让它登录新号。
    NSString *sess = [dir stringByAppendingPathComponent:@"Documents/.session"];
    sh([NSString stringWithFormat:@"mkdir -p '%@'", sess]);
    sh([NSString stringWithFormat:@"touch '%@'", [sess stringByAppendingPathComponent:@"keychain_wipe"]]);
    sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid, sess]);
    helper_log([NSString stringWithFormat:@"reset 留钥匙串清理标记（新环境 %@）", envName]);
    return @{@"ok": @YES, @"msg": msg, @"saved": savedName, @"env": envName};
}

#pragma mark - 系统状态（存储 / 内存 / 外网 IP / 归属地）

static NSString * const kNetCache = @"/var/mobile/Switcher/netinfo.json";

static NSDictionary *httpJSON(NSString *url, NSTimeInterval timeout) {
    NSURL *u = [NSURL URLWithString:url];
    if (!u) return nil;
    NSMutableURLRequest *rq = [NSMutableURLRequest requestWithURL:u];
    rq.timeoutInterval = timeout;
    __block NSDictionary *out = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *t = [[NSURLSession sharedSession] dataTaskWithRequest:rq
        completionHandler:^(NSData *d, NSURLResponse *rp, NSError *e) {
            if (d.length) {
                id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                if ([o isKindOfClass:NSDictionary.class]) out = o;
            }
            dispatch_semaphore_signal(sem);
        }];
    [t resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    return out;
}

// 外网 IP + 归属地：缓存 15 分钟；联网失败就沿用旧值，绝不阻塞界面其它信息。
static NSDictionary *netInfo(void) {
    NSDictionary *cache = nil;
    NSData *cd = [NSData dataWithContentsOfFile:kNetCache];
    if (cd) {
        id o = [NSJSONSerialization JSONObjectWithData:cd options:0 error:nil];
        if ([o isKindOfClass:NSDictionary.class]) cache = o;
    }
    NSTimeInterval ts = [cache[@"ts"] doubleValue];
    if (cache[@"ip"] && [[NSDate date] timeIntervalSince1970] - ts < 900) return cache;

    NSDictionary *j = httpJSON(@"http://ip-api.com/json/?lang=zh-CN&fields=status,country,countryCode,regionName,city,isp,query", 4.0);
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    if ([j[@"status"] isEqualToString:@"success"] && j[@"query"]) {
        m[@"ip"] = j[@"query"];
        m[@"country"] = j[@"countryCode"] ?: @"";
        m[@"region"] = j[@"regionName"] ?: @"";
        m[@"city"] = j[@"city"] ?: @"";
        m[@"isp"] = j[@"isp"] ?: @"";
        j = m;
    } else {
        j = httpJSON(@"https://ipapi.co/json/", 4.0);
        m = [NSMutableDictionary dictionary];
        if (j[@"ip"]) {
            m[@"country"] = j[@"country_code"] ?: @"";
            m[@"region"] = j[@"region"] ?: @"";
            m[@"city"] = j[@"city"] ?: @"";
            m[@"isp"] = j[@"org"] ?: @"";
        } else {
            j = httpJSON(@"https://ipinfo.io/json", 4.0);
            m = [NSMutableDictionary dictionary];
            if (j[@"ip"]) {
                m[@"country"] = j[@"country"] ?: @"";
                m[@"region"] = j[@"region"] ?: @"";
                m[@"city"] = j[@"city"] ?: @"";
                m[@"isp"] = j[@"org"] ?: @"";
            }
        }
    }
    if (j[@"ip"]) {
        m[@"ip"] = j[@"ip"];
        m[@"ts"] = @([[NSDate date] timeIntervalSince1970]);
        NSData *d = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
        [d writeToFile:kNetCache atomically:YES];
        return [m copy];
    }
    return cache ?: @{};
}

static NSDictionary *sysSnapshot(NSDictionary *profile) {
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@"/var/mobile" error:nil];
    unsigned long long diskTotal = [attr[NSFileSystemSize] unsignedLongLongValue];
    unsigned long long diskFree  = [attr[NSFileSystemFreeSize] unsignedLongLongValue];
    if (!diskTotal) {
        attr = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@"/" error:nil];
        diskTotal = [attr[NSFileSystemSize] unsignedLongLongValue];
        diskFree  = [attr[NSFileSystemFreeSize] unsignedLongLongValue];
    }

    unsigned long long memTotal = [[NSProcessInfo processInfo] physicalMemory];
    unsigned long long memFree = 0;
    mach_port_t host = mach_host_self();
    vm_size_t pageSize = 0;
    host_page_size(host, &pageSize);
    vm_statistics64_data_t vmstat;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vmstat, &cnt) == KERN_SUCCESS) {
        memFree = ((unsigned long long)vmstat.free_count
                   + (unsigned long long)vmstat.inactive_count
                   + (unsigned long long)vmstat.speculative_count) * (unsigned long long)pageSize;
    }

    NSDictionary *net = netInfo();
    return @{@"diskTotal": @(diskTotal), @"diskFree": @(diskFree),
             @"memTotal": @(memTotal), @"memFree": @(memFree),
             @"ip": net[@"ip"] ?: @"", @"ipCountry": net[@"country"] ?: @"",
             @"ipRegion": net[@"region"] ?: @"", @"ipCity": net[@"city"] ?: @"",
             @"isp": net[@"isp"] ?: @"",
             @"lat": profile[@"latitude"] ?: @0, @"lon": profile[@"longitude"] ?: @0,
             @"location": profile[@"locationName"] ?: @""};
}

#pragma mark - 已安装应用（目标应用选择）

// 只读用户 App；图标原样 base64 传一次，壳里直接显示。
static NSDictionary *readAppAt(NSString *appPath) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [appPath stringByAppendingPathComponent:@"Info.plist"]];
    if (!info) return nil;
    NSString *bid = info[@"CFBundleIdentifier"];
    if (!bid.length) return nil;
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: bid;
    id icons = info[@"CFBundleIcons"][@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"];
    if (![icons isKindOfClass:NSArray.class] || ![icons count]) icons = info[@"CFBundleIconFiles"];
    NSString *iconB64 = @"";
    NSString *baseName = [icons isKindOfClass:NSArray.class] ? [icons lastObject] : nil;
    if (baseName.length) {
        for (NSString *suffix in @[@"@3x.png", @"@2x.png", @".png"]) {
            NSData *d = [NSData dataWithContentsOfFile:
                         [appPath stringByAppendingPathComponent:[baseName stringByAppendingString:suffix]]];
            if (d.length) { iconB64 = [d base64EncodedStringWithOptions:0]; break; }
        }
    }
    return @{@"bundle": bid, @"name": name,
             @"version": info[@"CFBundleShortVersionString"] ?: @"",
             @"exec": info[@"CFBundleExecutable"] ?: @"",
             @"path": appPath, @"icon": iconB64};
}

static NSArray *userApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSString *root = @"/var/containers/Bundle/Application";
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *uuid in [fm contentsOfDirectoryAtPath:root error:nil]) {
        NSString *dir = [root stringByAppendingPathComponent:uuid];
        for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![item hasSuffix:@".app"]) continue;
            NSDictionary *app = readAppAt([dir stringByAppendingPathComponent:item]);
            if (!app) continue;
            if ([app[@"bundle"] isEqualToString:@"com.kun.switchpad"]) continue;
            [out addObject:app];
        }
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCompare:b[@"name"]];
    }];
    return out;
}

#pragma mark - 目标应用（图标 / 名称，给首页和备份列表用）

// 按 bundle id 找真实 App 包，读名字和图标；同一个目标只扫一次。
static NSDictionary *gTargetAppCache = nil;

static NSDictionary *appByBundle(NSString *bundle) {
    if (!bundle.length) return nil;
    if (gTargetAppCache && [gTargetAppCache[@"bundle"] isEqualToString:bundle]) return gTargetAppCache;
    NSString *root = @"/var/containers/Bundle/Application";
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *uuid in [fm contentsOfDirectoryAtPath:root error:nil]) {
        NSString *dir = [root stringByAppendingPathComponent:uuid];
        for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![item hasSuffix:@".app"]) continue;
            NSString *p = [dir stringByAppendingPathComponent:item];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                                  [p stringByAppendingPathComponent:@"Info.plist"]];
            if (![info[@"CFBundleIdentifier"] isEqualToString:bundle]) continue;
            NSDictionary *app = readAppAt(p);
            if (app) { gTargetAppCache = app; return app; }
        }
    }
    return nil;
}

// 目标应用信息：settings 里存的 + 包里真实读到的（图标 base64）
static NSDictionary *targetInfo(void) {
    NSDictionary *st = loadSettings();
    NSMutableDictionary *t = [st[@"target"] isKindOfClass:NSDictionary.class]
        ? [st[@"target"] mutableCopy] : [NSMutableDictionary dictionary];
    NSString *b = t[@"bundle"] ?: targetBundle();
    if (!t[@"bundle"]) t[@"bundle"] = b;
    if (!t[@"name"]) t[@"name"] = @"中国移动";
    NSDictionary *app = appByBundle(b);
    if (app) {
        t[@"name"] = app[@"name"] ?: t[@"name"];
        t[@"exec"] = app[@"exec"] ?: t[@"exec"] ?: @"";
        t[@"version"] = app[@"version"] ?: t[@"version"] ?: @"";
        t[@"icon"] = app[@"icon"] ?: @"";
        t[@"path"] = app[@"path"] ?: @"";
    }
    return [t copy];
}

#pragma mark - 自带 zip 读写（设备上既没有 zip 也没有 gzip，只能自己来）

// 只做 store（不压缩）模式：换机迁移看重的是"一个文件能拉走"，不是压得多小。
static uint32_t ss_crc32(const uint8_t *p, size_t n) {
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < n; i++) {
        c ^= p[i];
        for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320u & (uint32_t)(-(int32_t)(c & 1)));
    }
    return c ^ 0xFFFFFFFFu;
}
static void ss_put16(NSMutableData *d, uint16_t v) {
    uint8_t b[2] = {(uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF)};
    [d appendBytes:b length:2];
}
static void ss_put32(NSMutableData *d, uint32_t v) {
    uint8_t b[4] = {(uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF),
                    (uint8_t)((v >> 16) & 0xFF), (uint8_t)((v >> 24) & 0xFF)};
    [d appendBytes:b length:4];
}
static uint32_t ss_get16(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8); }
static uint32_t ss_get32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// 把 names（每个是 profiles 下的一个环境目录）打成一个 zip，名字里保留 环境名/相对路径。
static BOOL ss_zipWrite(NSString *zipPath, NSArray<NSString *> *names, NSUInteger *countOut) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *tmp = [zipPath stringByAppendingString:@".part"];
    [fm removeItemAtPath:tmp error:nil];
    FILE *f = fopen(tmp.UTF8String, "wb");
    if (!f) return NO;

    NSMutableData *central = [NSMutableData data];
    unsigned long long off = 0;
    NSUInteger count = 0;
    NSDate *now = [NSDate date];
    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDateComponents *dc = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
                                          NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond)
                                    fromDate:now];
    uint16_t dosTime = (uint16_t)((dc.hour << 11) | (dc.minute << 5) | (dc.second / 2));
    uint16_t dosDate = (uint16_t)(((dc.year - 1980) << 9) | (dc.month << 5) | dc.day);

    for (NSString *name in names) {
        NSString *root = [kProfileDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:root isDirectory:&isDir] || !isDir) continue;
        NSDirectoryEnumerator *e = [fm enumeratorAtPath:root];
        for (NSString *rel in e) {
            NSString *full = [root stringByAppendingPathComponent:rel];
            BOOL d = NO;
            if (![fm fileExistsAtPath:full isDirectory:&d] || d) continue;
            NSData *data = [NSData dataWithContentsOfFile:full];
            if (!data) continue;
            NSData *nameData = [[name stringByAppendingPathComponent:rel] dataUsingEncoding:NSUTF8StringEncoding];
            if (!nameData || nameData.length > 60000) continue;
            uint32_t crc = ss_crc32(data.bytes, data.length);

            NSMutableData *lh = [NSMutableData data];
            ss_put32(lh, 0x04034b50);
            ss_put16(lh, 20);            // version needed
            ss_put16(lh, 0x0800);        // UTF-8 文件名
            ss_put16(lh, 0);             // store
            ss_put16(lh, dosTime);
            ss_put16(lh, dosDate);
            ss_put32(lh, crc);
            ss_put32(lh, (uint32_t)data.length);
            ss_put32(lh, (uint32_t)data.length);
            ss_put16(lh, (uint16_t)nameData.length);
            ss_put16(lh, 0);
            [lh appendData:nameData];
            fwrite(lh.bytes, 1, lh.length, f);
            fwrite(data.bytes, 1, data.length, f);

            ss_put32(central, 0x02014b50);
            ss_put16(central, 20);
            ss_put16(central, 20);
            ss_put16(central, 0x0800);
            ss_put16(central, 0);
            ss_put16(central, dosTime);
            ss_put16(central, dosDate);
            ss_put32(central, crc);
            ss_put32(central, (uint32_t)data.length);
            ss_put32(central, (uint32_t)data.length);
            ss_put16(central, (uint16_t)nameData.length);
            ss_put16(central, 0);
            ss_put16(central, 0);
            ss_put16(central, 0);
            ss_put16(central, 0);
            ss_put32(central, 0);
            ss_put32(central, (uint32_t)off);
            [central appendData:nameData];

            off += lh.length + data.length;
            count++;
        }
    }
    if (!count) { fclose(f); [fm removeItemAtPath:tmp error:nil]; return NO; }

    unsigned long long cdOff = off;
    fwrite(central.bytes, 1, central.length, f);
    NSMutableData *eocd = [NSMutableData data];
    ss_put32(eocd, 0x06054b50);
    ss_put16(eocd, 0);
    ss_put16(eocd, 0);
    ss_put16(eocd, (uint16_t)count);
    ss_put16(eocd, (uint16_t)count);
    ss_put32(eocd, (uint32_t)central.length);
    ss_put32(eocd, (uint32_t)cdOff);
    ss_put16(eocd, 0);
    fwrite(eocd.bytes, 1, eocd.length, f);
    fclose(f);
    [fm removeItemAtPath:zipPath error:nil];
    if (![fm moveItemAtPath:tmp toPath:zipPath error:nil]) return NO;
    if (countOut) *countOut = count;
    return YES;
}

// 解开 store 模式的 zip（本工具导出的包）；遇到 deflate 直接给明确提示，不静默失败。
static BOOL ss_zipExtract(NSString *zipPath, NSString *destDir, NSString **errMsg) {
    NSData *d = [NSData dataWithContentsOfFile:zipPath];
    if (!d.length) { if (errMsg) *errMsg = @"包读不出来"; return NO; }
    const uint8_t *p = d.bytes;
    size_t n = d.length;
    if (n < 22) { if (errMsg) *errMsg = @"不是 zip"; return NO; }

    // 从尾部找 EOCD
    NSInteger eocd = -1;
    size_t minPos = n > 66000 ? n - 66000 : 0;
    for (NSInteger i = (NSInteger)n - 22; i >= (NSInteger)minPos; i--) {
        if (ss_get32(p + i) == 0x06054b50) { eocd = i; break; }
    }
    if (eocd < 0) { if (errMsg) *errMsg = @"不是 zip"; return NO; }
    uint32_t cdCount = ss_get16(p + eocd + 10);
    uint32_t cdSize = ss_get32(p + eocd + 12);
    uint32_t cdOff = ss_get32(p + eocd + 16);
    if (cdOff + cdSize > n) { if (errMsg) *errMsg = @"zip 结构损坏"; return NO; }

    NSFileManager *fm = [NSFileManager defaultManager];
    size_t pos = cdOff;
    for (uint32_t k = 0; k < cdCount; k++) {
        if (pos + 46 > n || ss_get32(p + pos) != 0x02014b50) { if (errMsg) *errMsg = @"zip 目录损坏"; return NO; }
        uint32_t method = ss_get16(p + pos + 10);
        uint32_t csize = ss_get32(p + pos + 20);
        uint32_t nameLen = ss_get16(p + pos + 28);
        uint32_t extraLen = ss_get16(p + pos + 30);
        uint32_t commentLen = ss_get16(p + pos + 32);
        uint32_t lho = ss_get32(p + pos + 42);
        if (pos + 46 + nameLen > n) break;
        NSString *name = [[NSString alloc] initWithBytes:p + pos + 46 length:nameLen encoding:NSUTF8StringEncoding];
        pos += 46 + nameLen + extraLen + commentLen;
        if (!name.length) continue;
        if ([name hasPrefix:@"/"] || [name containsString:@".."]) continue;
        if (method != 0) { if (errMsg) *errMsg = @"包是压缩过的，请用本工具导出的包"; return NO; }
        if (lho + 30 > n || ss_get32(p + lho) != 0x04034b50) { if (errMsg) *errMsg = @"zip 数据损坏"; return NO; }
        uint32_t lNameLen = ss_get16(p + lho + 26);
        uint32_t lExtraLen = ss_get16(p + lho + 28);
        size_t dataOff = (size_t)lho + 30 + lNameLen + lExtraLen;
        if (dataOff + csize > n) { if (errMsg) *errMsg = @"zip 数据越界"; return NO; }
        NSString *out = [destDir stringByAppendingPathComponent:name];
        [fm createDirectoryAtPath:out.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES attributes:nil error:nil];
        if ([name hasSuffix:@"/"]) {          // 别的工具打的包会带目录项，建目录就行
            [fm createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
            continue;
        }
        NSData *chunk = [NSData dataWithBytes:p + dataOff length:csize];
        [chunk writeToFile:out atomically:YES];
    }
    return YES;
}

#pragma mark - 备份包导出 / 导入（换手机迁移）

// names 支持一条或多条；多条打成一个 zip，包里就是各个环境目录，另一台手机导入即全部进列表。
// 固定放在 /var/mobile/Media/AKUNBackup —— 爱思/文件 App 直接能看到、能拖进拖出。
static NSDictionary *cmdExport(NSArray *names, NSString *destDir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *ok = [NSMutableArray array];
    for (id n in names) {
        if (![n isKindOfClass:NSString.class] || ![n length]) continue;
        if ([fm fileExistsAtPath:[kProfileDir stringByAppendingPathComponent:n]]) {
            if (![ok containsObject:n]) [ok addObject:n];
        }
    }
    if (!ok.count) return @{@"ok": @NO, @"msg": @"没有可导出的备份"};

    NSString *outDir = destDir.length ? destDir : kExportDir;
    sh([NSString stringWithFormat:@"mkdir -p '%@'", outDir]);
    NSString *base = ok.count == 1 ? ok.firstObject
                                  : [NSString stringWithFormat:@"AKUN-%@", timestampName()];
    NSString *out = [outDir stringByAppendingPathComponent:[base stringByAppendingString:@".zip"]];
    NSDate *t0 = [NSDate date];
    NSUInteger entries = 0;
    BOOL done = ss_zipWrite(out, ok, &entries);
    unsigned long long size = [[[NSFileManager defaultManager] attributesOfItemAtPath:out error:nil] fileSize];
    helper_log([NSString stringWithFormat:@"export %lu 条 -> %@ ok=%d files=%lu size=%llu %.2fs",
                (unsigned long)ok.count, out, done, (unsigned long)entries, size,
                -[t0 timeIntervalSinceNow]]);
    if (!done || !size) return @{@"ok": @NO, @"msg": @"打包失败（空间不够？）"};
    NSString *sz = [NSByteCountFormatter stringFromByteCount:(long long)size
                                                  countStyle:NSByteCountFormatterCountStyleFile];
    return @{@"ok": @YES, @"path": out, @"size": @(size), @"count": @(ok.count),
             @"msg": [NSString stringWithFormat:@"已导出 %lu 条（%@）\n%@",
                      (unsigned long)ok.count, sz, out]};
}

// 导出目录里的包清单，给壳的「导入」二级页用。
static NSDictionary *cmdPackages(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    sh([NSString stringWithFormat:@"mkdir -p '%@'; chown %d:%d '%@'", kExportDir, kMobileUid, kMobileGid, kExportDir]);
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:kExportDir error:nil]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *p = [kExportDir stringByAppendingPathComponent:name];
        NSDictionary *a = [fm attributesOfItemAtPath:p error:nil];
        if (!a) continue;
        [out addObject:@{@"name": name, @"path": p,
                         @"size": a[NSFileSize] ?: @0,
                         @"mtime": @([[a[NSFileModificationDate] description] length] ? [a[NSFileModificationDate] timeIntervalSince1970] : 0)}];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [y[@"mtime"] compare:x[@"mtime"]];
    }];
    return @{@"ok": @YES, @"dir": kExportDir, @"files": out};
}

// 一个包里可以有多个环境目录（也认“整个文件夹打进来”的包），逐个搬进 profiles 并登记。
static NSDictionary *cmdImport(NSString *name, NSString *file) {
    if (!file.length) return @{@"ok": @NO, @"msg": @"缺少文件路径"};
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:file]) return @{@"ok": @NO, @"msg": @"文件不存在"};
    NSString *tmp = [kStagingDir stringByAppendingPathComponent:@"import"];
    sh([NSString stringWithFormat:@"rm -rf '%@'; mkdir -p '%@'", tmp, tmp]);
    // 支持 .zip（本工具导出的 store 包）和 .tar / .tar.gz（老包），都能解。
    NSString *lower = file.lowercaseString;
    BOOL unpacked = NO;
    if ([lower hasSuffix:@".zip"]) {
        NSString *em = nil;
        unpacked = ss_zipExtract(file, tmp, &em);
        if (!unpacked) helper_log([NSString stringWithFormat:@"import zip: %@", em ?: @""]);
    }
    if (!unpacked) {
        sh_out([NSString stringWithFormat:
            @"tar -xzf '%@' -C '%@' >/dev/null 2>&1 || tar -xf '%@' -C '%@' >/dev/null 2>&1; echo rc=$?",
            file, tmp, file, tmp]);
    }
    NSArray *top = [fm contentsOfDirectoryAtPath:tmp error:nil];
    if (!top.count) {
        sh([NSString stringWithFormat:@"rm -rf '%@'", tmp]);
        helper_log([NSString stringWithFormat:@"import unpack failed %@", file]);
        return @{@"ok": @NO, @"msg": @"压缩包解不开（不是本工具导出的包？）"};
    }

    // 候选环境目录：顶层目录本身，或顶层目录下的一层子目录（整个文件夹打的包）
    NSMutableArray *cands = [NSMutableArray array];
    for (NSString *item in top) {
        NSString *p = [tmp stringByAppendingPathComponent:item];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:p isDirectory:&isDir] || !isDir) continue;
        if ([fm fileExistsAtPath:[p stringByAppendingPathComponent:@"meta.json"]]) {
            [cands addObject:p];
            continue;
        }
        for (NSString *sub in [fm contentsOfDirectoryAtPath:p error:nil]) {
            NSString *sp = [p stringByAppendingPathComponent:sub];
            BOOL sd = NO;
            if ([fm fileExistsAtPath:sp isDirectory:&sd] && sd &&
                [fm fileExistsAtPath:[sp stringByAppendingPathComponent:@"meta.json"]]) {
                [cands addObject:sp];
            }
        }
    }
    if (!cands.count) {
        sh([NSString stringWithFormat:@"rm -rf '%@'", tmp]);
        return @{@"ok": @NO, @"msg": @"包里没有环境数据"};
    }

    NSMutableDictionary *reg = loadRegistry();
    NSMutableArray *profs = [reg[@"profiles"] mutableCopy] ?: [NSMutableArray array];
    NSMutableArray *imported = [NSMutableArray array];
    for (NSString *src in cands) {
        NSString *srcName = src.lastPathComponent;
        NSString *dstName = (cands.count == 1 && name.length) ? name : srcName;
        NSString *dst = [kProfileDir stringByAppendingPathComponent:dstName];
        NSInteger dup = 2;
        while ([fm fileExistsAtPath:dst]) {   // 重名不覆盖，加后缀
            dstName = [NSString stringWithFormat:@"%@-%ld", srcName, (long)dup++];
            dst = [kProfileDir stringByAppendingPathComponent:dstName];
        }
        sh([NSString stringWithFormat:@"mv '%@' '%@'; chown -R mobile:mobile '%@'", src, dst, dst]);
        NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:
                              [dst stringByAppendingPathComponent:@"meta.json"]] ?: @{};
        BOOL exists = NO;
        for (NSDictionary *p in profs) if ([p[@"name"] isEqualToString:dstName]) { exists = YES; break; }
        if (!exists) {
            // 关键：meta 里的画像（机型/序列号/IDFA/CAID…）要整块留住，
            // 否则还原这条备份时会重新随机，等于换了台“新设备”，账号必被顶。
            NSMutableDictionary *entry = [meta mutableCopy] ?: [NSMutableDictionary dictionary];
            [entry removeObjectForKey:@"groups"];   // 旧手机的分组 UUID 在别的机器上没意义
            entry[@"name"] = dstName;
            if (![entry[@"created"] length]) entry[@"created"] = timestampName();
            if (!entry[@"phone"]) entry[@"phone"] = @"";
            if (!entry[@"masked"]) entry[@"masked"] = @"";
            [profs addObject:entry];
        }
        [imported addObject:dstName];
    }
    reg[@"profiles"] = profs;
    saveRegistry(reg);
    sh([NSString stringWithFormat:@"rm -rf '%@'", tmp]);
    helper_log([NSString stringWithFormat:@"import %@ -> %lu 条 %@", file,
                (unsigned long)imported.count, imported]);
    return @{@"ok": @YES, @"names": imported, @"name": imported.firstObject ?: @"",
             @"msg": [NSString stringWithFormat:@"已导入 %lu 条备份：%@",
                      (unsigned long)imported.count,
                      [imported componentsJoinedByString:@"、"]]};
}

#pragma mark - 命令分发

static NSDictionary *handleCommand(NSDictionary *req) {
    NSString *cmd = req[@"cmd"] ?: @"";
    NSString *name = req[@"name"] ?: @"";
    helper_log([NSString stringWithFormat:@"recv cmd=%@ name=%@", cmd, name]);
    if ([cmd isEqualToString:@"current"]) {
        NSString *dir = resolveDataDir();
        NSMutableDictionary *acc = [readAccount(dir) mutableCopy];
        NSMutableDictionary *regc = loadRegistry();
        NSString *act = regc[@"active"] ?: @"";
        // 第二个号的号码有时不落在 Preferences 里（只在服务端/钥匙串），
        // 这时候回落到这个环境包备份时记下的号码，界面才不会显示“取不到账号”。
        if (![acc[@"account"] length] && act.length) {
            for (NSDictionary *p in regc[@"profiles"]) {
                if ([p[@"name"] isEqualToString:act]) {
                    acc[@"account"] = p[@"phone"] ?: @"";
                    acc[@"masked"] = p[@"masked"] ?: @"";
                    acc[@"loggedIn"] = p[@"loggedIn"] ?: @([p[@"phone"] length] > 0);
                    acc[@"fromProfile"] = @YES;
                    break;
                }
            }
        }
        // 画像缺失时兜底派生一份（已有值保留）；dylib 下次拉起即可读取。
        NSDictionary *profile = ensureProfile(dir, acc[@"account"] ?: @"");
        NSMutableDictionary *resp = [@{@"ok": @YES, @"account": acc} mutableCopy];
        if (profile.count) resp[@"profile"] = profile;
        resp[@"sys"] = sysSnapshot(profile ?: @{});
        resp[@"target"] = targetInfo();
        resp[@"active"] = act;
        return [resp copy];
    } else if ([cmd isEqualToString:@"list"]) {
        NSMutableDictionary *reg = loadRegistry();
        // 老备份的 meta 里没有 app 字段，用当前目标应用名补上，列表副标题才统一
        NSString *curApp = targetInfo()[@"name"] ?: @"中国移动";
        NSString *curBundle = targetBundle() ?: @"";
        NSMutableArray *profs = [NSMutableArray array];
        for (NSDictionary *p in reg[@"profiles"]) {
            NSMutableDictionary *e = [p mutableCopy] ?: [NSMutableDictionary dictionary];
            if (![e[@"app"] length]) e[@"app"] = curApp;
            if (![e[@"bundle"] length]) e[@"bundle"] = curBundle;
            [profs addObject:e];
        }
        helper_log([NSString stringWithFormat:@"list profiles=%lu active=%@",
                    (unsigned long)profs.count, reg[@"active"] ?: @""]);
        return @{@"ok": @YES, @"profiles": profs, @"active": reg[@"active"] ?: @""};
    } else if ([cmd isEqualToString:@"get-settings"]) {
        NSMutableArray *devs = [NSMutableArray array];
        for (NSDictionary *d in DEVICE_POOL()) {
            [devs addObject:@{@"pt": d[@"productType"], @"name": d[@"model"]}];
        }
        NSMutableArray *vers = [NSMutableArray array];
        for (NSDictionary *o in OS_POOL()) [vers addObject:o[@"v"]];
        NSMutableArray *cars = [NSMutableArray array];
        for (NSDictionary *c in CARRIER_POOL()) [cars addObject:c[@"carrier"]];
        NSMutableArray *cities = [NSMutableArray array];
        for (NSDictionary *c in CITY_POOL()) [cities addObject:c[@"name"]];
        NSArray *disks = @[@64, @128, @256, @512, @1024, @2048];
        return @{@"ok": @YES, @"settings": loadSettings(),
                 @"pool": @{@"devices": devs, @"versions": vers, @"carriers": cars,
                            @"radios": RADIO_POOL(), @"cities": cities, @"disks": disks}};
    } else if ([cmd isEqualToString:@"save-settings"]) {
        id s = req[@"settings"];
        if (![s isKindOfClass:NSDictionary.class]) return @{@"ok": @NO, @"msg": @"settings 不是字典"};
        // 合并而不是覆盖：目标应用等壳没参与编辑的键要保住。
        NSMutableDictionary *merged = [loadSettings() mutableCopy] ?: [NSMutableDictionary dictionary];
        [merged addEntriesFromDictionary:(NSDictionary *)s];
        NSData *sd = [NSJSONSerialization dataWithJSONObject:merged options:0 error:nil];
        BOOL ok = sd && [sd writeToFile:kSettingsFile atomically:YES];
        helper_log([NSString stringWithFormat:@"save-settings ok=%d", ok]);
        return @{@"ok": @(ok), @"msg": ok ? @"设置已保存" : @"写入失败"};
    } else if ([cmd isEqualToString:@"apps"]) {
        NSDictionary *st = loadSettings();
        return @{@"ok": @YES, @"apps": userApps(), @"target": st[@"target"] ?: @{}};
    } else if ([cmd isEqualToString:@"set-target"]) {
        NSString *b = req[@"bundle"] ?: @"";
        if (!b.length) return @{@"ok": @NO, @"msg": @"缺少 bundle"};
        NSMutableDictionary *st = [loadSettings() mutableCopy] ?: [NSMutableDictionary dictionary];
        st[@"target"] = @{@"bundle": b, @"exec": req[@"exec"] ?: @"",
                          @"name": req[@"name"] ?: b, @"version": req[@"version"] ?: @""};
        NSData *sd = [NSJSONSerialization dataWithJSONObject:st options:0 error:nil];
        BOOL ok = sd && [sd writeToFile:kSettingsFile atomically:YES];
        helper_log([NSString stringWithFormat:@"set-target %@ ok=%d", b, ok]);
        return @{@"ok": @(ok), @"msg": ok ? [NSString stringWithFormat:@"目标应用：%@", req[@"name"] ?: b]
                                          : @"写入失败", @"target": st[@"target"]};
    } else if ([cmd isEqualToString:@"packages"]) {
        return cmdPackages();
    } else if ([cmd isEqualToString:@"export"]) {
        NSArray *names = [req[@"names"] isKindOfClass:NSArray.class] ? req[@"names"]
                        : (name.length ? @[name] : @[]);
        NSString *dest = [req[@"dest"] isKindOfClass:NSString.class] ? req[@"dest"] : @"";
        dispatch_semaphore_wait(gWriteLock, DISPATCH_TIME_FOREVER);
        NSDictionary *r = cmdExport(names, dest);
        dispatch_semaphore_signal(gWriteLock);
        return r;
    } else if ([cmd isEqualToString:@"import"]) {
        dispatch_semaphore_wait(gWriteLock, DISPATCH_TIME_FOREVER);
        NSDictionary *r = cmdImport(name, req[@"file"] ?: @"");
        dispatch_semaphore_signal(gWriteLock);
        return r;
    } else if ([cmd isEqualToString:@"backup"]) {
        dispatch_semaphore_wait(gWriteLock, DISPATCH_TIME_FOREVER);
        NSDictionary *r = cmdBackup(name);
        dispatch_semaphore_signal(gWriteLock);
        return r;
    } else if ([cmd isEqualToString:@"restore"]) {
        dispatch_semaphore_wait(gWriteLock, DISPATCH_TIME_FOREVER);
        NSDictionary *r = cmdRestore(name);
        dispatch_semaphore_signal(gWriteLock);
        return r;
    } else if ([cmd isEqualToString:@"delete"]) {
        dispatch_semaphore_wait(gWriteLock, DISPATCH_TIME_FOREVER);
        // 支持一次删多条（编辑态批量删除），也兼容老的单条 name
        NSArray *batch = [req[@"names"] isKindOfClass:NSArray.class] ? req[@"names"] : nil;
        NSDictionary *r = nil;
        if (batch.count) {
            NSUInteger ok = 0;
            NSMutableArray *missed = [NSMutableArray array];
            for (NSString *n in batch) {
                NSDictionary *one = cmdDelete(n);
                if ([one[@"ok"] boolValue]) ok++;
                else [missed addObject:n];
            }
            r = @{@"ok": @(ok > 0), @"count": @(ok),
                  @"msg": [NSString stringWithFormat:@"已删除 %lu 条%@", (unsigned long)ok,
                           missed.count ? [NSString stringWithFormat:@"，%lu 条不存在",
                                           (unsigned long)missed.count] : @""]};
        } else {
            r = cmdDelete(name);
        }
        dispatch_semaphore_signal(gWriteLock);
        return r;
    } else if ([cmd isEqualToString:@"reset"]) {
        dispatch_semaphore_wait(gWriteLock, DISPATCH_TIME_FOREVER);
        NSDictionary *r = cmdReset();
        dispatch_semaphore_signal(gWriteLock);
        return r;
    } else if ([cmd isEqualToString:@"kill"]) {
        killApp(); return @{@"ok": @YES, @"msg": @"已结束目标应用"};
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
    if (!data) {
        const char *fb = "{\"ok\":false,\"msg\":\"resp encode nil\"}";
        send(c, fb, strlen(fb), 0);
        return;
    }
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
    dispatch_queue_t q = dispatch_queue_create("switcher.conn", DISPATCH_QUEUE_CONCURRENT);
    for (;;) {
        int c = accept(fd, NULL, NULL);
        if (c < 0) continue;
        // 每个连接独立跑：备份/还原再慢，列表和状态查询也能立刻回来，不会排队卡住界面。
        dispatch_async(q, ^{
            handleConn(c);
            close(c);
        });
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

// 文件触发通道：SSH 往 /var/mobile/Switcher/run_cmd.json 写一条请求就能跑命令，
// 结果落到 run_cmd.result。省得为了压测/排障去点界面，也不必拉起任何 App。
static void startFileTrigger(void) {
    dispatch_queue_t q = dispatch_queue_create("switcher.file", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), 1 * NSEC_PER_SEC, 0);
    dispatch_source_set_event_handler(t, ^{
        NSString *p = [kSwitchRoot stringByAppendingPathComponent:@"run_cmd.json"];
        NSData *d = [NSData dataWithContentsOfFile:p];
        if (!d) return;
        [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
        id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![o isKindOfClass:NSDictionary.class]) return;
        NSDate *t0 = [NSDate date];
        NSDictionary *resp = handleCommand(o);
        helper_log([NSString stringWithFormat:@"filecmd %@ cost=%.2fs resp=%@",
                    o[@"cmd"] ?: @"?", [[NSDate date] timeIntervalSinceDate:t0], resp]);
        NSData *out = [NSJSONSerialization dataWithJSONObject:(resp ?: @{}) options:0 error:nil];
        if (out) [out writeToFile:[kSwitchRoot stringByAppendingPathComponent:@"run_cmd.result"] atomically:YES];
    });
    dispatch_resume(t);
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        setenv("PATH", "/var/jb/usr/bin:/usr/bin:/bin:/usr/sbin:/sbin", 1);
        gWriteLock = dispatch_semaphore_create(1);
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
        // 单条命令模式：SSH 直接跑 `SwitchHelper --cmd '{"cmd":"apps"}'`，省得去点界面。
        if (argc > 2 && strcmp(argv[1], "--cmd") == 0) {
            NSString *js = [NSString stringWithUTF8String:argv[2]];
            id o = [NSJSONSerialization JSONObjectWithData:[js dataUsingEncoding:NSUTF8StringEncoding]
                                                  options:0 error:nil];
            NSDictionary *resp = [o isKindOfClass:NSDictionary.class]
                ? handleCommand((NSDictionary *)o) : @{@"ok": @NO, @"msg": @"参数不是合法 JSON"};
            NSData *jd = [NSJSONSerialization dataWithJSONObject:resp
                                                         options:NSJSONWritingPrettyPrinted error:nil];
            printf("%s\n", jd.length ? [[[NSString alloc] initWithData:jd
                                                              encoding:NSUTF8StringEncoding] UTF8String] : "{}");
            return 0;
        }
        NSString *dir = resolveDataDir();
        NSDictionary *acc = readAccount(dir);
        ensureProfile(dir, acc[@"account"] ?: @"");
        helper_log([NSString stringWithFormat:@"started dir=%@ account=%@ masked=%@",
                    dir ?: @"(nil)", acc[@"account"] ?: @"", acc[@"masked"] ?: @""]);
        startFileTrigger();
        startServer();
    }
    return 0;
}
