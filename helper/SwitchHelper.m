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
static NSString * const kRegistry   = @"/var/mobile/Switcher/registry.json";
static NSString * const kSockPath   = @"/var/mobile/Switcher/helper.sock";
static const int kMobileUid = 501;
static const int kMobileGid = 501;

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

#pragma mark - 注册表

static NSMutableDictionary *loadRegistry(void) {
    NSData *d = [NSData dataWithContentsOfFile:kRegistry];
    if (d) {
        id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([o isKindOfClass:[NSDictionary class]]) return [o mutableCopy];
    }
    return [@{@"profiles": [NSMutableArray array]} mutableCopy];
}

static void saveRegistry(NSDictionary *reg) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:reg options:0 error:nil];
    [d writeToFile:kRegistry atomically:YES];
}

#pragma mark - 进程控制

static void killApp(void) {
    sh([NSString stringWithFormat:@"killall %@ 2>/dev/null", kExecName]);
    for (int i = 0; i < 6; i++) {
        usleep(500 * 1000);
        NSString *ps = sh_out([NSString stringWithFormat:@"ps -e -o comm= 2>/dev/null | grep -x '%@'", kExecName]);
        if (ps.length == 0) return;
    }
}

static void launchApp(void) {
    sh([NSString stringWithFormat:@"uiopen --bundleid %@", kBundleId]);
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

    NSDictionary *profile = readProfileJSON(dir);
    NSMutableDictionary *meta = [@{
        @"name": name,
        @"phone": acc[@"account"] ?: @"",
        @"masked": acc[@"masked"] ?: @"",
        @"loggedIn": acc[@"loggedIn"] ?: @NO,
        @"created": timestampName(),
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
    sh([NSString stringWithFormat:@"chown -R %d:%d '%@'", kMobileUid, kMobileGid, dir]);
    NSDictionary *profile = prof[@"profile"];
    if ([profile isKindOfClass:[NSDictionary class]]) writeProfileJSON(dir, profile);
    launchApp();

    NSDictionary *acc = readAccount(dir);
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
    saveRegistry(reg);
    return @{@"ok": @YES, @"msg": @"已删除备份"};
}

static NSDictionary *cmdReset(void) {
    NSString *dir = resolveDataDir();
    if (!dir) return @{@"ok": @NO, @"msg": @"未找到目标容器"};
    killApp();
    wipeContainer(dir);
    return @{@"ok": @YES, @"msg": @"已还原为全新未登录环境"};
}

#pragma mark - 命令分发

static NSDictionary *handleCommand(NSDictionary *req) {
    NSString *cmd = req[@"cmd"] ?: @"";
    NSString *name = req[@"name"] ?: @"";
    if ([cmd isEqualToString:@"current"]) {
        NSString *dir = resolveDataDir();
        NSMutableDictionary *resp = [@{@"ok": @YES, @"account": readAccount(dir)} mutableCopy];
        NSDictionary *profile = readProfileJSON(dir);
        if (profile.count) resp[@"profile"] = profile;
        return [resp copy];
    } else if ([cmd isEqualToString:@"list"]) {
        return @{@"ok": @YES, @"profiles": loadRegistry()[@"profiles"]};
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
        NSString *dir = resolveDataDir();
        NSDictionary *acc = readAccount(dir);
        helper_log([NSString stringWithFormat:@"started dir=%@ account=%@ masked=%@",
                    dir ?: @"(nil)", acc[@"account"] ?: @"", acc[@"masked"] ?: @""]);
        startServer();
    }
    return 0;
}
