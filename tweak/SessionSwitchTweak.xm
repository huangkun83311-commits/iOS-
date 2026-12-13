// SessionSwitchTweak.xm
// 仅注入目标 APP；从本机 /var/mobile/Switcher/active/profile.json 读取当前记录画像并返回。
// 读不到画像时一律回落原实现，保证 APP 正常启动。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AdSupport/AdSupport.h>

static NSDictionary *ss_profile(void) {
    static NSDictionary *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = @"/var/mobile/Switcher/active/profile.json";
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

%hook UIDevice

- (NSUUID *)identifierForVendor {
    NSUUID *fake = ss_uuid(@"idfv");
    return fake ?: %orig;
}

- (NSString *)model {
    return ss_field(@"productType", %orig);
}

- (NSString *)systemVersion {
    return ss_field(@"systemVersion", %orig);
}

- (NSString *)name {
    return ss_field(@"deviceName", %orig);
}

%end

%hook ASIdentifierManager

- (NSUUID *)advertisingIdentifier {
    NSUUID *fake = ss_uuid(@"idfa");
    return fake ?: %orig;
}

%end
