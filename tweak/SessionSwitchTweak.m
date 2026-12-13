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

static NSString * const kRelKeychain  = @"keychain.json";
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
             (__bridge id)kSecAttrGeneric];
}

static NSDictionary *kc_serialize_item(NSDictionary *attrs, NSString *cls) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *k in kc_attr_keys()) {
        id v = attrs[k];
        if (!v) continue;
        if ([v isKindOfClass:[NSData class]]) d[k] = [v base64EncodedStringWithOptions:0];
        else d[k] = [v description];
    }
    NSData *data = attrs[(__bridge id)kSecValueData];
    if (data) d[@"data"] = [data base64EncodedStringWithOptions:0];
    d[@"class"] = cls;
    return d;
}

static NSArray *kc_export_class(NSString *secClass, NSString *clsTag) {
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
    ss_probe("keychain-export", [NSString stringWithFormat:@"%@ count=%lu status=%d", clsTag, (unsigned long)arr.count, st]);
    return arr;
}

static NSUInteger kc_export(NSString *dir) {
    NSMutableArray *items = [NSMutableArray array];
    [items addObjectsFromArray:kc_export_class((__bridge id)kSecClassGenericPassword, @"genp")];
    [items addObjectsFromArray:kc_export_class((__bridge id)kSecClassInternetPassword, @"inet")];
    [items addObjectsFromArray:kc_export_class((__bridge id)kSecClassKey, @"keys")];
    NSDictionary *out = @{@"items": items};
    NSData *d = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
    [d writeToFile:[dir stringByAppendingPathComponent:kRelKeychain] atomically:YES];
    return items.count;
}

static void kc_import(NSString *dir) {
    NSData *d = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:kRelKeychain]];
    if (!d) { ss_probe("keychain-import", @"no keychain.json"); return; }
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    NSArray *items = obj[@"items"];
    NSUInteger ok = 0;
    for (NSDictionary *row in items) {
        NSString *cls = row[@"class"] ?: @"genp";
        NSString *secClass = [cls isEqualToString:@"keys"] ? (__bridge id)kSecClassKey
                            : [cls isEqualToString:@"inet"] ? (__bridge id)kSecClassInternetPassword
                            : (__bridge id)kSecClassGenericPassword;
        // 先删同标识旧条目，避免重复。
        NSMutableDictionary *del = [NSMutableDictionary dictionary];
        del[(__bridge id)kSecClass] = secClass;
        for (NSString *k in @[(__bridge id)kSecAttrAccount, (__bridge id)kSecAttrService, (__bridge id)kSecAttrAccessGroup]) {
            if (row[k]) del[k] = row[k];
        }
        SecItemDelete((__bridge CFDictionaryRef)del);

        NSMutableDictionary *add = [NSMutableDictionary dictionary];
        add[(__bridge id)kSecClass] = secClass;
        for (NSString *k in kc_attr_keys()) {
            if (!row[k]) continue;
            if ([k isEqualToString:(__bridge id)kSecAttrGeneric]) {
                add[k] = [[NSData alloc] initWithBase64EncodedString:row[k] options:0];
            } else {
                add[k] = row[k];
            }
        }
        if (row[@"data"]) add[(__bridge id)kSecValueData] = [[NSData alloc] initWithBase64EncodedString:row[@"data"] options:0];
        OSStatus st = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
        if (st == errSecSuccess) ok++;
    }
    ss_probe("keychain-import", [NSString stringWithFormat:@"imported=%lu/%lu", (unsigned long)ok, (unsigned long)items.count]);
}

#pragma mark - 命令文件监听（与 root 助手握手）

static void ss_cmd_poll(void) {
    NSString *dir = ss_dir();
    NSString *cmdPath = [dir stringByAppendingPathComponent:kRelCmd];
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:cmdPath];
    ss_probe("cmd", [NSString stringWithFormat:@"dir=%s path=%s exists=%d",
                     dir.UTF8String, cmdPath.UTF8String, exists]);
    NSData *d = exists ? [NSData dataWithContentsOfFile:cmdPath] : nil;
    if (!d) { ss_probe("cmd", @"no-file"); return; }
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
            kc_import(dir);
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

#pragma mark - C 层 hook

static int (*orig_sysctlbyname)(const char *name, void *oldp, size_t *oldlenp,
                                 void *newp, size_t newlen);
static int (*orig_uname)(struct utsname *buf);

// pvs(NSProcessInfo.operatingSystemVersionString) IMP 级补丁在 arm64e 上触发 SIGILL，
// 本轮回退；ObjC 方法伪装改走 swizzle，底层 Gestalt 入口待后续单独验证。
#if 0
static NSString *(*orig_pvs)(id self, SEL _cmd);

static NSString *repl_pvs(id self, SEL _cmd) {
    NSString *ver = ss_field(@"productVersion", nil);
    if (ver.length) {
        ss_probe("systemVersionString", ver);
        return ver;
    }
    NSString *orig = orig_pvs(self, _cmd);
    ss_probe("systemVersionString", orig);
    return orig;
}
#endif

static NSString *ss_spoof_machine(void) {
    return ss_field(@"productType", nil);
}

#pragma mark - sysctl 索引式 / IORegistry / MobileGestalt（本轮回退，待二分后恢复）

#if 0
static int (*orig_sysctl)(int *name, u_int namelen, void *oldp, size_t *oldlenp,
                          void *newp, size_t newlen);
static CFTypeRef (*orig_ioreg_prop)(io_service_t entry, CFStringRef key,
                                    CFAllocatorRef allocator, UInt32 options);
static CFTypeRef (*orig_mg_copy)(CFStringRef key);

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

// MGCopyAnswer 键 → 画像字段（仅覆盖字符串型标识；Data/Number 类回落原值，避免类型不符崩溃）。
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

static CFTypeRef ss_hook_mg_copy(CFStringRef key) {
    NSString *val = ss_mg_value((__bridge NSString *)key);
    if (val.length) return (__bridge CFTypeRef)val;
    return orig_mg_copy(key);
}
#endif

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

static void ss_install_c_hooks(void) {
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
    if (!h) { ss_probe("C-hook", @"dlopen failed"); return; }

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
    if (!MSHookFunction) { ss_probe("C-hook", @"MSHookFunction missing"); return; }

    MSHookFunction((void *)&sysctlbyname, (void *)ss_hook_sysctlbyname,
                   (void **)&orig_sysctlbyname);
    MSHookFunction((void *)&uname, (void *)ss_hook_uname, (void **)&orig_uname);

    // 本轮先回退未在真机验证稳定的 C hook（sysctl 索引式 / IORegistry / MGCopyAnswer）：
    // 真机探针显示其干扰原 UIDevice.model 内部读取导致 SIGABRT（relativeString 未识别）。
    // 待单独二分定位类型/符号问题后再逐个恢复。
#if 0
    MSHookFunction((void *)&sysctl, (void *)ss_hook_sysctl, (void **)&orig_sysctl);
    MSHookFunction((void *)&IORegistryEntryCreateCFProperty, (void *)ss_hook_ioreg_prop,
                   (void **)&orig_ioreg_prop);

    void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_NOW);
    if (mg) {
        void *mgSym = dlsym(mg, "MGCopyAnswer");
        if (mgSym) {
            MSHookFunction(mgSym, (void *)ss_hook_mg_copy, (void **)&orig_mg_copy);
            ss_probe("C-hook", @"MGCopyAnswer hooked");
        } else {
            ss_probe("C-hook", @"MGCopyAnswer symbol missing");
        }
    } else {
        ss_probe("C-hook", @"libMobileGestalt dlopen failed");
    }
#endif

#if 0
    // NSProcessInfo.operatingSystemVersionString：IMP 级补丁在 arm64e 触发 SIGILL，已回退。
    Method pvs = class_getInstanceMethod([NSProcessInfo class],
                                        @selector(operatingSystemVersionString));
    if (pvs) {
        IMP pvsOrig = method_getImplementation(pvs);
        MSHookFunction((void *)pvsOrig, (void *)repl_pvs, (void **)&orig_pvs);
        ss_probe("C-hook", @"pvs IMP hooked");
    } else {
        ss_probe("C-hook", @"pvs method not found");
    }
#endif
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

    // 先安装 C 层 hook（含 pvs IMP 兜底），再主动读取验证。
    ss_install_c_hooks();
    ss_cmd_listen();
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
