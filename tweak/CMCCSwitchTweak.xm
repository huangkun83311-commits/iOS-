// CMCCSwitchTweak.xm
// 仅注入 cn.10086.app；从本机 /var/mobile/CMCC_Switch/active/profile.json 读取当前记录画像并返回。
// 读不到画像时一律回落原实现，保证 APP 正常启动。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AdSupport/AdSupport.h>

static NSDictionary *cmcc_profile(void) {
    static NSDictionary *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = @"/var/mobile/CMCC_Switch/active/profile.json";
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:NSDictionary.class]) cached = obj;
        }
    });
    return cached;
}

static NSString *cmcc_field(NSString *key, NSString *fallback) {
    NSDictionary *p = cmcc_profile();
    id v = p[key];
    if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) return v;
    return fallback;
}

static NSUUID *cmcc_uuid(NSString *key) {
    NSDictionary *p = cmcc_profile();
    id v = p[key];
    if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) {
        return [[NSUUID alloc] initWithUUIDString:v];
    }
    return nil;
}

%hook UIDevice

- (NSUUID *)identifierForVendor {
    NSUUID *fake = cmcc_uuid(@"idfv");
    return fake ?: [self %orig];
}

- (NSString *)model {
    return cmcc_field(@"productType", [self %orig]);
}

- (NSString *)systemVersion {
    return cmcc_field(@"systemVersion", [self %orig]);
}

- (NSString *)name {
    return cmcc_field(@"deviceName", [self %orig]);
}

%end

%hook ASIdentifierManager

- (NSUUID *)advertisingIdentifier {
    NSUUID *fake = cmcc_uuid(@"idfa");
    return fake ?: [self %orig];
}

%end
