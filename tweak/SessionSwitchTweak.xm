// SessionSwitchTweak.xm
// 仅注入目标 APP；画像与探针均落在本进程容器内（Documents/.session/）。
// 读不到画像时一律回落原实现，保证 APP 正常启动。
// hook_probe.log 为真机探针：记录加载事件与各标识返回值，验证 Hook 是否生效。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AdSupport/AdSupport.h>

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

%ctor {
    ss_probe("init", @"SessionSwitchTweak loaded");
}

%hook UIDevice

- (NSUUID *)identifierForVendor {
    NSUUID *orig = %orig;
    NSUUID *fake = ss_uuid(@"idfv");
    NSUUID *ret = fake ?: orig;
    ss_probe("IDFV", ret.UUIDString);
    return ret;
}

- (NSString *)model {
    NSString *ret = ss_field(@"productType", %orig);
    ss_probe("model", ret);
    return ret;
}

- (NSString *)systemVersion {
    NSString *ret = ss_field(@"systemVersion", %orig);
    ss_probe("systemVersion", ret);
    return ret;
}

- (NSString *)name {
    NSString *ret = ss_field(@"deviceName", %orig);
    ss_probe("deviceName", ret);
    return ret;
}

%end

%hook ASIdentifierManager

- (NSUUID *)advertisingIdentifier {
    NSUUID *orig = %orig;
    NSUUID *fake = ss_uuid(@"idfa");
    NSUUID *ret = fake ?: orig;
    ss_probe("IDFA", ret.UUIDString);
    return ret;
}

%end
