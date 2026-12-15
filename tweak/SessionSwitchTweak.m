// SessionSwitchTweak.m
// 纯 Objective-C runtime swizzle，不依赖 CydiaSubstrate / ElleKit Hook 符号。
// 画像与探针均落在本进程容器内（Documents/.session/）；读不到画像一律回落原实现。
// hook_probe.log 为真机探针，记录加载事件与各标识返回值，验证 Hook 是否生效。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AdSupport/AdSupport.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>
#import <sys/utsname.h>
#import <dlfcn.h>
#import <IOKit/IOKitLib.h>
#import <stdio.h>

// 容器外探针：目标 App 启动早期会清容器 Documents/.session，早期探针会丢；
// Gestalt 各阶段与被调键同时写到 /var/mobile/Switcher（App 沙盒够不到），便于真机核验。
static void ss_gprobe(const char *tag) {
    FILE *f = fopen("/var/mobile/Switcher/gestalt_probe.log", "a");
    if (!f) return;
    time_t t = time(NULL);
    char ts[32];
    strftime(ts, sizeof(ts), "%H:%M:%S", localtime(&t));
    fprintf(f, "[%s] %s\n", ts, tag);
    fclose(f);
}

static NSString * const kRelKeychain  = @"keychain.json";
static NSString * const kRelKeychainPending = @"keychain_pending";
static NSString * const kRelCmd      = @"cmd.json";
static NSString * const kRelCmdResult = @"cmd.result.json";

static NSString *ss_dir(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/.session"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return dir;
}

static NSDictionary *ss_profile(void) {
    static NSDictionary *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = [ss_dir() stringByAppendingPathComponent:@"profile.json"];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:NSDictionary.class]) cached = obj;
        }
    });
    return cached;
}

static NSString *ss_field(NSString *key, NSString *fallback) {
    NSDictionary *p = ss_profile();
    id v = p[key];
    if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) return v;
    return fallback;
}

static NSUUID *ss_uuid(NSString *key) {
    NSDictionary *p = ss_profile();
    id v = p[key];
    if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) {
        return [[NSUUID alloc] initWithUUIDString:v];
    }
    return nil;
}

static void ss_probe(const char *tag, NSString *val) {
    NSString *path = [ss_dir() stringByAppendingPathComponent:@"hook_probe.log"];
    FILE *f = fopen(path.UTF8String, "a");
    if (!f) return;
    time_t t = time(NULL);
    char ts[32];
    strftime(ts, sizeof(ts), "%H:%M:%S", localtime(&t));
    const char *s = val ? val.UTF8String : "(null)";
    fprintf(f, "[%s] %s = %s\n", ts, tag, s);
    fclose(f);
}

static BOOL ss_swizzle(Class cls, SEL origSel, SEL newSel) {
    Method orig = class_getInstanceMethod(cls, origSel);
    if (!orig) { ss_probe("swizzle-miss", [NSString stringWithUTF8String:sel_getName(origSel)]); return NO; }
    Method newM = class_getInstanceMethod(cls, newSel);
    if (!newM) { ss_probe("swizzle-miss", [NSString stringWithUTF8String:sel_getName(newSel)]); return NO; }
    method_exchangeImplementations(orig, newM);
    return YES;
}

static BOOL ss_swizzle_class(Class cls, SEL origSel, SEL newSel) {
    Method orig = class_getClassMethod(cls, origSel);
    if (!orig) { ss_probe("swizzle-miss", [NSString stringWithUTF8String:sel_getName(origSel)]); return NO; }
    Method newM = class_getClassMethod(cls, newSel);
    if (!newM) { ss_probe("swizzle-miss", [NSString stringWithUTF8String:sel_getName(newSel)]); return NO; }
    method_exchangeImplementations(orig, newM);
    return YES;
}

// C 层基线采集：记录底层 sysctl / uname / IORegistry 当前真实返回值，
// 作为后续 C 层 hook 是否命中的对照基线（此处只读取，不替换）。
static NSString *ss_sysctl_str(const char *name) {
    size_t sz = 0;
    if (sysctlbyname(name, NULL, &sz, NULL, 0) != 0 || sz == 0 || sz > 256) return @"(n/a)";
    char buf[256];
    if (sysctlbyname(name, buf, &sz, NULL, 0) != 0) return @"(err)";
    buf[sz] = '\0';
    return [NSString stringWithUTF8String:buf];
}

static void ss_probe_c_layer(void) {
    ss_probe("sysctl.hw.machine", ss_sysctl_str("hw.machine"));
    ss_probe("sysctl.hw.model", ss_sysctl_str("hw.model"));
    struct utsname u;
    if (uname(&u) == 0) {
        ss_probe("uname.machine", [NSString stringWithUTF8String:u.machine]);
        ss_probe("uname.release", [NSString stringWithUTF8String:u.release]);
    }
    io_service_t serv = IOServiceGetMatchingService(kIOMasterPortDefault,
        IOServiceMatching("ARM64-Platform-Device"));
    if (serv) {
        CFTypeRef model = IORegistryEntryCreateCFProperty(serv, CFSTR("model"), kCFAllocatorDefault, 0);
        if (model) {
            ss_probe("IORegistry.model", [(__bridge id)model description]);
            CFRelease(model);
        }
        IOObjectRelease(serv);
    }
}

#pragma mark - 钥匙串（进程内 Security 框架导出/导入本 group 凭证）

static NSArray<NSString *> *kc_attr_keys(void) {
    return @[(__bridge id)kSecAttrAccount, (__bridge id)kSecAttrService,
             (__bridge id)kSecAttrLabel, (__bridge id)kSecAttrDescription,
             (__bridge id)kSecAttrComment, (__bridge id)kSecAttrAccessGroup,
             (__bridge id)kSecAttrType, (__bridge id)kSecAttrCreator,
             (__bridge id)kSecAttrIsInvisible, (__bridge id)kSecAttrIsNegative,
             (__bridge id)kSecAttrAccessible, (__bridge id)kSecAttrSynchronizable,
             (__bridge id)kSecAttrGeneric,
             // keys 类（对称密钥）必须补齐这些，否则导回去 App 用自己的条件查不到它。
             (__bridge id)kSecAttrApplicationLabel, (__bridge id)kSecAttrApplicationTag,
             (__bridge id)kSecAttrKeyClass, (__bridge id)kSecAttrKeyType,
             (__bridge id)kSecAttrKeySizeInBits, (__bridge id)kSecAttrEffectiveKeySize,
             (__bridge id)kSecAttrIsPermanent, (__bridge id)kSecAttrIsSensitive,
             (__bridge id)kSecAttrIsExtractable];
}

// 这些属性的值是数字 / 布尔，JSON 里必须保持数字类型，写成字符串回填时会被钥匙串拒掉。
static BOOL kc_is_number_attr(NSString *k) {
    return [k isEqualToString:(__bridge id)kSecAttrType]
        || [k isEqualToString:(__bridge id)kSecAttrCreator]
        || [k isEqualToString:(__bridge id)kSecAttrIsInvisible]
        || [k isEqualToString:(__bridge id)kSecAttrIsNegative]
        || [k isEqualToString:(__bridge id)kSecAttrSynchronizable]
        || [k isEqualToString:(__bridge id)kSecAttrKeySizeInBits]
        || [k isEqualToString:(__bridge id)kSecAttrEffectiveKeySize]
        || [k isEqualToString:(__bridge id)kSecAttrIsPermanent]
        || [k isEqualToString:(__bridge id)kSecAttrIsSensitive]
        || [k isEqualToString:(__bridge id)kSecAttrIsExtractable];
}

static NSDictionary *kc_serialize_item(NSDictionary *attrs, NSString *cls) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *k in kc_attr_keys()) {
        id v = attrs[k];
        if (!v) continue;
        if ([v isKindOfClass:[NSData class]]) {
            // Data 型属性统一加前缀，导入时据此还原成 NSData（老格式没有前缀，仍在导入侧兜底）。
            d[k] = [@"b64:" stringByAppendingString:[v base64EncodedStringWithOptions:0]];
        } else if ([v isKindOfClass:[NSNumber class]]) {
            d[k] = v;
        } else {
            d[k] = [v description];
        }
    }
    NSData *data = attrs[(__bridge id)kSecValueData];
    if (data) d[@"data"] = [data base64EncodedStringWithOptions:0];
    d[@"class"] = cls;
    return d;
}

static NSArray *kc_export_class(NSString *secClass, NSString *clsTag, BOOL *okOut) {
    NSDictionary *q = @{
        (__bridge id)kSecClass: secClass,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
        (__bridge id)kSecReturnAttributes: @YES,
        (__bridge id)kSecReturnData: @YES,
    };
    CFArrayRef out = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, (CFTypeRef *)&out);
    NSMutableArray *arr = [NSMutableArray array];
    if (st == errSecSuccess && out) {
        for (NSDictionary *item in (__bridge NSArray *)out) {
            [arr addObject:kc_serialize_item(item, clsTag)];
        }
        CFRelease(out);
    }
    if (okOut) *okOut = (st == errSecSuccess || st == errSecItemNotFound);
    ss_probe("keychain-export", [NSString stringWithFormat:@"%@ count=%lu status=%d", clsTag, (unsigned long)arr.count, st]);
    return arr;
}

// 汇总三类条目；任一查询硬失败返回 nil，避免把"查询异常"当成"钥匙串是空的"写进包。
static NSArray *kc_collect(void) {
    NSMutableArray *items = [NSMutableArray array];
    BOOL allOK = YES;
    BOOL ok = NO;
    [items addObjectsFromArray:kc_export_class((__bridge id)kSecClassGenericPassword, @"genp", &ok)];
    allOK = allOK && ok;
    ok = NO;
    [items addObjectsFromArray:kc_export_class((__bridge id)kSecClassInternetPassword, @"inet", &ok)];
    allOK = allOK && ok;
    ok = NO;
    [items addObjectsFromArray:kc_export_class((__bridge id)kSecClassKey, @"keys", &ok)];
    allOK = allOK && ok;
    return allOK ? items : nil;
}

static NSData *kc_serialize(NSArray *items) {
    NSDictionary *out = @{@"v": @2, @"items": items ?: @[]};
    return [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
}

static NSUInteger kc_export(NSString *dir) {
    NSArray *items = kc_collect();
    if (!items) return 0;
    NSData *d = kc_serialize(items);
    [d writeToFile:[dir stringByAppendingPathComponent:kRelKeychain] atomically:YES];
    return items.count;
}

// 内容有变化才落盘：登录成功、切后台、前台轮询都会调，备份时 App 已经退出也不丢凭证。
static void kc_autodump(void) {
    NSArray *items = kc_collect();
    if (!items) {
        ss_probe("keychain-autodump", @"query failed, skip");
        return;
    }
    NSData *d = kc_serialize(items);
    NSString *path = [ss_dir() stringByAppendingPathComponent:kRelKeychain];
    NSData *old = [NSData dataWithContentsOfFile:path];
    if (old && [old isEqualToData:d]) return;
    [d writeToFile:path atomically:YES];
    ss_probe("keychain-autodump", [NSString stringWithFormat:@"items=%lu bytes=%lu",
                                   (unsigned long)items.count, (unsigned long)d.length]);
}

// 清空本 App 可访问的全部钥匙串条目（按 class 删，受 access group 限制，碰不到别的 App）。
static void kc_wipe(void) {
    NSArray *classes = @[(__bridge id)kSecClassGenericPassword,
                         (__bridge id)kSecClassInternetPassword,
                         (__bridge id)kSecClassKey];
    NSArray *tags = @[@"genp", @"inet", @"keys"];
    for (NSUInteger i = 0; i < classes.count && i < tags.count; i++) {
        NSDictionary *q = @{(__bridge id)kSecClass: classes[i]};
        OSStatus st = SecItemDelete((__bridge CFDictionaryRef)q);
        ss_probe("keychain-wipe", [NSString stringWithFormat:@"%@ status=%d", tags[i], st]);
    }
}

// JSON 里的值 → 钥匙串要的类型（Number 原样、b64: 前缀还原成 Data、老格式兜底）。
static id kc_value_for_attr(NSString *k, id v) {
    if (![v isKindOfClass:[NSString class]]) return v;
    NSString *s = (NSString *)v;
    if ([s hasPrefix:@"b64:"]) {
        return [[NSData alloc] initWithBase64EncodedString:[s substringFromIndex:4] options:0] ?: s;
    }
    if (kc_is_number_attr(k)) return @([s longLongValue]);
    if ([k isEqualToString:(__bridge id)kSecAttrGeneric]) {
        // 老格式：generic 是裸 base64
        NSData *raw = [[NSData alloc] initWithBase64EncodedString:s options:0];
        return raw ?: s;
    }
    return s;
}

static void kc_import(NSString *dir) {
    NSData *d = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:kRelKeychain]];
    if (!d) { ss_probe("keychain-import", @"no keychain.json"); return; }
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    NSArray *items = obj[@"items"];
    NSUInteger ok = 0, dup = 0, bad = 0;
    for (NSDictionary *row in items) {
        NSString *cls = row[@"class"] ?: @"genp";
        NSString *secClass = [cls isEqualToString:@"keys"] ? (__bridge id)kSecClassKey
                            : [cls isEqualToString:@"inet"] ? (__bridge id)kSecClassInternetPassword
                            : (__bridge id)kSecClassGenericPassword;
        // 只有带"身份"（account / service / accessGroup）的条目才做"同标识先删"。
        // keys 类没有这些字段，按 class 删会把本次刚导进去的其他密钥一起抹掉——上一版只剩 1 条就是这么来的。
        BOOL hasIdentity = (row[(__bridge id)kSecAttrAccount] != nil
                            || row[(__bridge id)kSecAttrService] != nil
                            || row[(__bridge id)kSecAttrAccessGroup] != nil
                            || row[(__bridge id)kSecAttrApplicationLabel] != nil);
        if (hasIdentity) {
            NSMutableDictionary *del = [NSMutableDictionary dictionary];
            del[(__bridge id)kSecClass] = secClass;
            for (NSString *k in @[(__bridge id)kSecAttrAccount, (__bridge id)kSecAttrService,
                                  (__bridge id)kSecAttrAccessGroup, (__bridge id)kSecAttrApplicationLabel]) {
                if (row[k]) del[k] = kc_value_for_attr(k, row[k]);
            }
            SecItemDelete((__bridge CFDictionaryRef)del);
        }

        NSMutableDictionary *add = [NSMutableDictionary dictionary];
        add[(__bridge id)kSecClass] = secClass;
        for (NSString *k in kc_attr_keys()) {
            if (!row[k]) continue;
            id v = kc_value_for_attr(k, row[k]);
            if (v) add[k] = v;
        }
        if (row[@"data"]) {
            NSData *vd = [[NSData alloc] initWithBase64EncodedString:row[@"data"] options:0];
            if (vd) add[(__bridge id)kSecValueData] = vd;
        }
        OSStatus st = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
        if (st == errSecSuccess) ok++;
        else if (st == errSecDuplicateItem) dup++;
        else bad++;
    }
    ss_probe("keychain-import", [NSString stringWithFormat:@"imported=%lu/%lu dup=%lu bad=%lu",
                                 (unsigned long)ok, (unsigned long)items.count,
                                 (unsigned long)dup, (unsigned long)bad]);
    // 立刻回读一次，条数对不上就说明有条目没落地，日志里一眼可见。
    NSArray *back = kc_collect();
    ss_probe("keychain-import", [NSString stringWithFormat:@"verify=%lu/%lu",
                                 (unsigned long)(back ? back.count : 0), (unsigned long)items.count]);
}

#pragma mark - 命令文件监听（与 root 助手握手）

static void ss_cmd_poll(void) {
    NSString *dir = ss_dir();
    NSString *cmdPath = [dir stringByAppendingPathComponent:kRelCmd];
    NSData *d = [NSData dataWithContentsOfFile:cmdPath];
    if (!d) return;
    NSDictionary *cmd = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (!cmd) { ss_probe("cmd", @"json-nil"); return; }
    NSString *action = cmd[@"action"] ?: @"";
    NSString *token = cmd[@"token"] ?: @"";
    NSMutableDictionary *result = [@{@"action": action, @"token": token} mutableCopy];
    @try {
        if ([action isEqualToString:@"export-keychain"]) {
            NSUInteger n = kc_export(dir);
            result[@"ok"] = @YES;
            result[@"count"] = @(n);
        } else if ([action isEqualToString:@"import-keychain"]) {
            // 先清后导：换环境时不能把上一套凭证留着，否则两套凭证混在一起会被服务器判成异常登录。
            kc_wipe();
            kc_import(dir);
            result[@"ok"] = @YES;
        } else if ([action isEqualToString:@"wipe-keychain"]) {
            kc_wipe();
            result[@"ok"] = @YES;
        } else {
            result[@"ok"] = @NO;
            result[@"msg"] = @"unknown action";
        }
    } @catch (NSException *e) {
        result[@"ok"] = @NO;
        result[@"msg"] = e.reason ?: @"exception";
    }
    NSData *rd = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
    [rd writeToFile:[dir stringByAppendingPathComponent:kRelCmdResult] atomically:YES];
    [[NSFileManager defaultManager] removeItemAtPath:cmdPath error:nil];
}

static dispatch_source_t ss_cmd_timer = NULL;
static void ss_cmd_listen(void) {
    dispatch_queue_t q = dispatch_queue_create("switcher.cmd", DISPATCH_QUEUE_SERIAL);
    ss_cmd_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(ss_cmd_timer, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), 1 * NSEC_PER_SEC, 0);
    dispatch_source_set_event_handler(ss_cmd_timer, ^{ ss_cmd_poll(); });
    dispatch_resume(ss_cmd_timer);
}

// 助手在 App 未运行时只留标记，等用户自己打开 App、注入层随进程加载时补做：
//   keychain_wipe    → 只清空（新建环境：从"零凭证"开始登新号）
//   keychain_pending → 先清空再导入（切换备份：整套环境包还原，凭证也跟着走）
static void ss_pending_keychain_sync(void) {
    NSString *dir = ss_dir();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *wipeFlag = [dir stringByAppendingPathComponent:@"keychain_wipe"];
    NSString *impFlag = [dir stringByAppendingPathComponent:kRelKeychainPending];
    BOOL wipe = [fm fileExistsAtPath:wipeFlag];
    BOOL imp = [fm fileExistsAtPath:impFlag];
    if (!wipe && !imp) return;
    @try {
        if (wipe) {
            kc_wipe();
            ss_probe("keychain-wipe", @"pending applied");
            [fm removeItemAtPath:wipeFlag error:nil];
        }
        if (imp) {
            if (!wipe) kc_wipe();
            kc_import(dir);
            ss_probe("keychain-import", @"pending applied");
            [fm removeItemAtPath:impFlag error:nil];
        }
    } @catch (NSException *e) {
        ss_probe("keychain-import", e.reason ?: @"exception");
    }
}

// 登录成功后凭证就落进钥匙串；这里在切后台/退到多任务/前台轮询时把它抄一份进容器，
// 于是"登录 → 退出 App → 去 AKUN 隐私清理"这条流程里，备份时 App 已经关了也不会丢凭证。
static void ss_watch_keychain(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        NSArray *names = @[UIApplicationDidEnterBackgroundNotification,
                           UIApplicationWillResignActiveNotification,
                           UIApplicationDidBecomeActiveNotification,
                           UIApplicationWillTerminateNotification];
        for (NSString *name in names) {
            [nc addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
                kc_autodump();
            }];
        }
        dispatch_queue_t q = dispatch_queue_create("switcher.kc", DISPATCH_QUEUE_SERIAL);
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 15ull * NSEC_PER_SEC),
                                  15ull * NSEC_PER_SEC, 2ull * NSEC_PER_SEC);
        dispatch_source_set_event_handler(t, ^{
            if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
            kc_autodump();
        });
        dispatch_resume(t);
    });
}

#pragma mark - C 层 hook（sysctlbyname / uname）

static int (*orig_sysctlbyname)(const char *name, void *oldp, size_t *oldlenp,
                                 void *newp, size_t newlen);
static int (*orig_uname)(struct utsname *buf);

static NSString *ss_spoof_machine(void) {
    return ss_field(@"productType", nil);
}

static int ss_hook_sysctlbyname(const char *name, void *oldp, size_t *oldlenp,
                                 void *newp, size_t newlen) {
    int rc = orig_sysctlbyname(name, oldp, oldlenp, newp, newlen);
    if (!oldp || !oldlenp || !name) return rc;
    NSString *m = ss_spoof_machine();
    if (!m.length) return rc;
    // hw.machine 是对外机型型号；hw.model 为内部代号，画像未配套，保持原值不覆写。
    if (strcmp(name, "hw.machine") == 0) {
        const char *mv = m.UTF8String;
        size_t ml = strlen(mv);
        size_t n = ml < *oldlenp ? ml : *oldlenp;
        memcpy(oldp, mv, n);
        ((char *)oldp)[n] = '\0';
        *oldlenp = n;
    }
    return rc;
}

static int ss_hook_uname(struct utsname *buf) {
    int rc = orig_uname(buf);
    NSString *m = ss_spoof_machine();
    if (m.length && buf) {
        strncpy(buf->machine, m.UTF8String, sizeof(buf->machine) - 1);
        buf->machine[sizeof(buf->machine) - 1] = '\0';
    }
    return rc;
}

#pragma mark - MobileGestalt（hook internal，非外层 MGCopyAnswer）

// Gestalt 键 → 画像字段（仅覆盖字符串型标识；Data/Number 回落原值，避免类型不符崩溃）。
static NSString *ss_mg_value(NSString *k) {
    NSDictionary *map = @{
        @"SerialNumber": @"deviceSerial", @"IOPlatformSerialNumber": @"deviceSerial",
        @"UniqueDeviceID": @"udid", @"DeviceID": @"udid",
        @"WifiAddress": @"wifiAddress", @"WiFiAddress": @"wifiAddress",
        @"BluetoothAddress": @"blueAddress", @"BlueAddress": @"blueAddress",
        @"HWModelStr": @"deviceBoard", @"DeviceBoard": @"deviceBoard", @"BoardId": @"deviceBoard",
        @"ProductType": @"productType", @"MachineIdentifier": @"productType",
        @"ProductVersion": @"productVersion", @"SystemVer": @"productVersion",
        @"SystemVersion": @"productVersion",
        @"DeviceName": @"deviceName",
        @"RegionCode": @"regionCode", @"RegionInfo": @"regionCode",
        @"Model": @"model", @"DeviceVariant": @"model",
    };
    NSString *f = map[k];
    return f ? ss_field(f, nil) : nil;
}

static CFPropertyListRef (*orig_mg_internal)(CFStringRef property, uint32_t *outTypeCode);

// MGCopyAnswer 是薄壳，前 8 字节为一条 AArch64 B 指令，跳转到 MGCopyAnswer_internal。
static uint64_t ss_find_branch(const uint8_t *buf, size_t length) {
    for (size_t i = 0; i + 4 <= length; i++) {
        uint32_t x = *(uint32_t *)(buf + i);
        if ((x & 0xFC000000u) == 0x14000000u) return i;
    }
    return 0;
}

static uint64_t ss_follow_branch(const uint8_t *buf, uint64_t branch) {
    int64_t imm26 = (int32_t)(*(uint32_t *)(buf + branch) & 0x3FFFFFFu);
    return branch + (imm26 << 2);
}

static CFPropertyListRef ss_mg_internal(CFStringRef property, uint32_t *outTypeCode) {
    NSString *val = ss_mg_value((__bridge NSString *)property);
    static int gcall = 0;
    if (gcall < 20) {
        ss_probe("mg-hit", [(__bridge NSString *)property description]);
        gcall++;
    }
    if (val.length) return (__bridge CFStringRef)val;
    return orig_mg_internal(property, outTypeCode);
}

#pragma mark - 回退段（sysctl 索引式 / IORegistry / pvs IMP 补丁，待单独二分后恢复）

#if 0
static int (*orig_sysctl)(int *name, u_int namelen, void *oldp, size_t *oldlenp,
                          void *newp, size_t newlen);
static CFTypeRef (*orig_ioreg_prop)(io_service_t entry, CFStringRef key,
                                    CFAllocatorRef allocator, UInt32 options);

static int ss_hook_sysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp,
                          void *newp, size_t newlen) {
    int rc = orig_sysctl(name, namelen, oldp, oldlenp, newp, newlen);
    if (!oldp || !oldlenp || !name) return rc;
    // CTL_HW=6, HW_MACHINE=2
    if (namelen >= 2 && name[0] == 6 && name[1] == 2) {
        NSString *m = ss_spoof_machine();
        if (m.length) {
            const char *mv = m.UTF8String;
            size_t ml = strlen(mv);
            size_t n = ml < *oldlenp ? ml : *oldlenp;
            memcpy(oldp, mv, n);
            ((char *)oldp)[n] = '\0';
            *oldlenp = n;
        }
    }
    return rc;
}

static CFTypeRef ss_hook_ioreg_prop(io_service_t entry, CFStringRef key,
                                    CFAllocatorRef allocator, UInt32 options) {
    NSString *k = (__bridge NSString *)key;
    NSString *val = nil;
    if ([k isEqualToString:@"model"] || [k isEqualToString:@"machine"] || [k isEqualToString:@"compatible"]) {
        val = ss_field(@"productType", nil);
    } else if ([k isEqualToString:@"serial-number"]) {
        val = ss_field(@"deviceSerial", nil);
    } else if ([k isEqualToString:@"IOPlatformUUID"]) {
        val = ss_field(@"udid", nil);
    } else if ([k isEqualToString:@"board-id"] || [k isEqualToString:@"device-board"]) {
        val = ss_field(@"deviceBoard", nil);
    }
    if (val.length) return (__bridge CFTypeRef)val;
    return orig_ioreg_prop(entry, key, allocator, options);
}
#endif

static void ss_install_c_hooks(void) {
    ss_gprobe("c-hook enter");
    ss_probe("c-hook", @"enter");
    // 运行时加载 ElleKit 提供的 substrate 兼容层，编译期不链接，避免 @rpath 解析拒载。
    const char *paths[] = {
        "/var/jb/usr/lib/libsubstrate.dylib",
        "/var/jb/usr/lib/libellekit.dylib",
        NULL
    };
    void *h = NULL;
    for (int i = 0; paths[i]; i++) {
        h = dlopen(paths[i], RTLD_NOW);
        if (h) break;
    }
    if (!h) { ss_gprobe("substrate dlopen FAIL"); ss_probe("C-hook", @"dlopen failed"); return; }
    ss_gprobe("substrate dlopen ok");
    ss_probe("c-hook", @"substrate ok");

    typedef void (*MSHookFunction_t)(void *sym, void *rep, void **orig);
    // dlsym 标准名不带前导下划线；同时兼容带下划线与 ElleKit 原生 EK 前缀。
    const char *hookNames[] = {
        "MSHookFunction", "_MSHookFunction",
        "EKHookFunction", "_EKHookFunction", NULL
    };
    MSHookFunction_t MSHookFunction = NULL;
    const char *resolved = NULL;
    for (int i = 0; hookNames[i]; i++) {
        MSHookFunction = (MSHookFunction_t)dlsym(h, hookNames[i]);
        if (MSHookFunction) { resolved = hookNames[i]; break; }
    }
    if (!MSHookFunction) { ss_gprobe("MSHookFunction missing"); ss_probe("C-hook", @"MSHookFunction missing"); return; }
    ss_gprobe([@"MSHookFunction resolved=" stringByAppendingString:[NSString stringWithUTF8String:resolved]].UTF8String);
    ss_probe("c-hook", [@"resolved=" stringByAppendingString:[NSString stringWithUTF8String:resolved]]);

    MSHookFunction((void *)&sysctlbyname, (void *)ss_hook_sysctlbyname,
                   (void **)&orig_sysctlbyname);
    MSHookFunction((void *)&uname, (void *)ss_hook_uname, (void **)&orig_uname);
    ss_gprobe("sysctl+uname hooked");
    ss_probe("c-hook", @"sysctl+uname hooked");

    // MobileGestalt：解析 _MGCopyAnswer，前 8 字节 branch 跳转到 internal，hook internal。
    void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_NOW);
    if (mg) {
        void *mgSym = dlsym(mg, "_MGCopyAnswer");
        if (!mgSym) mgSym = dlsym(mg, "MGCopyAnswer");
        if (mgSym) {
            const uint8_t *p = (const uint8_t *)mgSym;
            uint64_t br = ss_find_branch(p, 8);
            if (br) {
                void *internal = (void *)(p + ss_follow_branch(p, br));
                MSHookFunction(internal, (void *)ss_mg_internal, (void **)&orig_mg_internal);
                ss_gprobe("MGCopyAnswer_internal hooked");
                ss_probe("c-hook", @"gestalt internal hooked");
            } else {
                ss_gprobe("Gestalt internal branch not found");
                ss_probe("c-hook", @"gestalt branch not found");
            }
        } else {
            ss_gprobe("MGCopyAnswer symbol missing");
            ss_probe("c-hook", @"MGCopyAnswer sym missing");
        }
    } else {
        ss_gprobe("libMobileGestalt dlopen failed");
        ss_probe("c-hook", @"gestalt dlopen fail");
    }

    ss_probe("C-hook", [@"installed via " stringByAppendingString:[NSString stringWithUTF8String:resolved]]);
}

#pragma mark - UIDevice

@interface UIDevice (SS)
- (NSUUID *)ss_identifierForVendor;
- (NSString *)ss_model;
- (NSString *)ss_systemVersion;
- (NSString *)ss_name;
@end

@implementation UIDevice (SS)

- (NSUUID *)ss_identifierForVendor {
    NSUUID *orig = [self ss_identifierForVendor];
    NSUUID *fake = ss_uuid(@"idfv");
    NSUUID *ret = fake ?: orig;
    ss_probe("IDFV", ret.UUIDString);
    return ret;
}

- (NSString *)ss_model {
    NSString *ret = ss_field(@"productType", [self ss_model]);
    ss_probe("model", ret);
    return ret;
}

- (NSString *)ss_systemVersion {
    NSString *ret = ss_field(@"productVersion", [self ss_systemVersion]);
    ss_probe("systemVersion", ret);
    return ret;
}

- (NSString *)ss_name {
    NSString *ret = ss_field(@"deviceName", [self ss_name]);
    ss_probe("deviceName", ret);
    return ret;
}

@end

#pragma mark - ASIdentifierManager

@interface ASIdentifierManager (SS)
- (NSUUID *)ss_advertisingIdentifier;
@end

@implementation ASIdentifierManager (SS)

- (NSUUID *)ss_advertisingIdentifier {
    NSUUID *orig = [self ss_advertisingIdentifier];
    NSUUID *fake = ss_uuid(@"idfa");
    NSUUID *ret = fake ?: orig;
    ss_probe("IDFA", ret.UUIDString);
    return ret;
}

@end

#pragma mark - NSTimeZone（时区）

@interface NSTimeZone (SS)
+ (NSTimeZone *)ss_defaultTimeZone;
+ (NSTimeZone *)ss_systemTimeZone;
@end

@implementation NSTimeZone (SS)

+ (NSTimeZone *)ss_defaultTimeZone {
    NSString *tz = ss_field(@"timezone", nil);
    NSTimeZone *orig = [self ss_defaultTimeZone];
    NSTimeZone *ret = tz ? ([NSTimeZone timeZoneWithName:tz] ?: orig) : orig;
    ss_probe("timezone", ret.name);
    return ret;
}
+ (NSTimeZone *)ss_systemTimeZone {
    NSString *tz = ss_field(@"timezone", nil);
    NSTimeZone *orig = [self ss_systemTimeZone];
    NSTimeZone *ret = tz ? ([NSTimeZone timeZoneWithName:tz] ?: orig) : orig;
    ss_probe("systemTimeZone", ret.name);
    return ret;
}
@end

#pragma mark - NSLocale（地区 / 语言）

@interface NSLocale (SS)
+ (NSLocale *)ss_currentLocale;
+ (NSLocale *)ss_autoupdatingCurrentLocale;
@end

@implementation NSLocale (SS)

+ (NSLocale *)ss_currentLocale {
    NSString *lg = ss_field(@"language", nil);
    NSLocale *orig = [self ss_currentLocale];
    NSLocale *ret = lg ? [[NSLocale alloc] initWithLocaleIdentifier:lg] : orig;
    ss_probe("locale", ret.localeIdentifier);
    return ret;
}
+ (NSLocale *)ss_autoupdatingCurrentLocale {
    NSString *lg = ss_field(@"language", nil);
    NSLocale *orig = [self ss_autoupdatingCurrentLocale];
    NSLocale *ret = lg ? [[NSLocale alloc] initWithLocaleIdentifier:lg] : orig;
    ss_probe("autoLocale", ret.localeIdentifier);
    return ret;
}
@end

#pragma mark - NSProcessInfo（系统版本字符串）

@interface NSProcessInfo (SS)
- (NSString *)ss_operatingSystemVersionString;
@end

@implementation NSProcessInfo (SS)

- (NSString *)ss_operatingSystemVersionString {
    NSString *ver = ss_field(@"productVersion", nil);
    NSString *ret = ver ?: [self ss_operatingSystemVersionString];
    ss_probe("systemVersionString", ret);
    return ret;
}

@end

#pragma mark - Constructor

__attribute__((constructor))
static void ss_init(void) {
    ss_probe("init", @"SessionSwitchTweak loaded");
    ss_swizzle([UIDevice class], @selector(identifierForVendor), @selector(ss_identifierForVendor));
    ss_swizzle([UIDevice class], @selector(model), @selector(ss_model));
    ss_swizzle([UIDevice class], @selector(systemVersion), @selector(ss_systemVersion));
    ss_swizzle([UIDevice class], @selector(name), @selector(ss_name));
    ss_swizzle([ASIdentifierManager class], @selector(advertisingIdentifier), @selector(ss_advertisingIdentifier));
    ss_swizzle_class([NSTimeZone class], @selector(defaultTimeZone), @selector(ss_defaultTimeZone));
    ss_swizzle_class([NSTimeZone class], @selector(systemTimeZone), @selector(ss_systemTimeZone));
    ss_swizzle_class([NSLocale class], @selector(currentLocale), @selector(ss_currentLocale));
    ss_swizzle_class([NSLocale class], @selector(autoupdatingCurrentLocale), @selector(ss_autoupdatingCurrentLocale));
    ss_swizzle([NSProcessInfo class], @selector(operatingSystemVersionString), @selector(ss_operatingSystemVersionString));

    // 先安装 C 层 hook，再主动读取验证。
    ss_install_c_hooks();
    ss_cmd_listen();
    // 钥匙串必须在 App 自己读凭证之前就位：构造函数早于 didFinishLaunching，先同步做一次，
    // 失败再 1s / 3s 各兜底重试一次（成功后标记被删，后续调用直接返回）。
    ss_pending_keychain_sync();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ ss_pending_keychain_sync(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ ss_pending_keychain_sync(); });
    ss_watch_keychain();
    ss_probe("profile", ss_profile().description ?: @"(nil)");

    @autoreleasepool {
        UIDevice *dev = [UIDevice currentDevice];
        ss_probe("IDFV", dev.identifierForVendor.UUIDString);
        ss_probe("model", dev.model);
        ss_probe("systemVersion", dev.systemVersion);
        ss_probe("deviceName", dev.name);
        ss_probe("systemVersionString", [[NSProcessInfo processInfo] operatingSystemVersionString]);
        ss_probe("timezone", [NSTimeZone defaultTimeZone].name);
        ss_probe("locale", [NSLocale currentLocale].localeIdentifier);
    }
    ss_probe_c_layer();
}
