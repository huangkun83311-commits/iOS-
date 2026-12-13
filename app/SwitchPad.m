// SwitchPad.m
// 手机端本地快照控制台：独立 SpringBoard APP，内嵌 WKWebView 加载本地前端。
// JS 桥协议：前端 postMessage {id, action, payload}；原生回 {id, ok, data, error}。
// 路径与元数据结构与管理端 CLI 对齐：profiles/<名称>/ 内含 container.tar + meta.json，
// registry.json 记录 profiles 元数据。

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

static NSString * const kBundleId = @"cn.10086.app";
static NSString * const kExecName = @"ChinaMobile";
static NSString * const kSwitchRoot = @"/var/mobile/Switcher";
static NSString * const kProfileDir = @"/var/mobile/Switcher/profiles";
static NSString * const kRegistry = @"/var/mobile/Switcher/registry.json";

static void pad_diag(NSString *line) {
    NSString *p = @"/var/mobile/Switcher/pad_diag.log";
    FILE *f = fopen(p.UTF8String, "a");
    if (!f) return;
    time_t t = time(NULL);
    char ts[32];
    strftime(ts, sizeof(ts), "%H:%M:%S", localtime(&t));
    fprintf(f, "[%s] %s\n", ts, line.UTF8String);
    fclose(f);
}

static BOOL looksLikePhone(NSString *s) {
    if (s.length != 11) return NO;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    return [s rangeOfCharacterFromSet:digits.invertedSet].location == NSNotFound && [s hasPrefix:@"1"];
}

// 按 bundle id 解析目标 APP 数据容器路径
static NSString *resolveDataDir(NSFileManager *fm) {
    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSArray *uuids = [fm contentsOfDirectoryAtPath:base error:nil];
    for (NSString *uuid in uuids) {
        NSString *mp = [base stringByAppendingPathComponent:
                        [uuid stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"]];
        NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:mp];
        if ([meta[@"MCMMetadataIdentifier"] isEqualToString:kBundleId]) {
            return [base stringByAppendingPathComponent:uuid];
        }
    }
    return nil;
}

// 读当前登录账号（偏好 plist + userInfo.a）
static NSDictionary *readAccount(NSFileManager *fm, NSString *dir) {
    NSMutableDictionary *info = [@{
        @"account": @"", @"masked": @"", @"loggedIn": @NO,
    } mutableCopy];
    if (!dir) return info;

    NSString *prefs = [dir stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"Library/Preferences/%@.plist", kBundleId]];
    NSDictionary *pl = [NSDictionary dictionaryWithContentsOfFile:prefs];
    if (pl) {
        for (NSString *k in @[@"UserPhone", @"theUserAccountID", @"kHNCaiYunUserPhone", @"ASSDKUserIdKeyString"]) {
            NSString *v = [pl[k] description];
            if (looksLikePhone(v)) { info[@"account"] = v; break; }
        }
    }

    NSString *ui = [dir stringByAppendingPathComponent:@"Documents/userInfo.a"];
    NSDictionary *u = [NSDictionary dictionaryWithContentsOfFile:ui];
    if (u) {
        info[@"masked"] = [u[@"username"] description] ?: @"";
        info[@"loggedIn"] = @([u[@"isLogin"] boolValue]);
    }
    return info;
}

static NSDictionary *loadRegistry(NSFileManager *fm) {
    NSData *d = [NSData dataWithContentsOfFile:kRegistry];
    if (d) {
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) return obj;
    }
    return @{ @"profiles": @[] };
}

#pragma mark - ViewController

@interface PadViewController : UIViewController <WKScriptMessageHandler, WKNavigationDelegate>
@property (nonatomic, strong) WKWebView *webView;
@end

@implementation PadViewController

- (void)loadView {
    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.preferences.javaScriptCanOpenWindowsAutomatically = YES;
    WKUserContentController *uc = [[WKUserContentController alloc] init];
    [uc addScriptMessageHandler:self name:@"pad"];
    cfg.userContentController = uc;

    self.webView = [[WKWebView alloc] initWithFrame:[UIScreen mainScreen].bounds configuration:cfg];
    self.webView.navigationDelegate = self;
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.opaque = NO;
    self.webView.backgroundColor = [UIColor colorWithRed:0.93 green:0.94 blue:0.96 alpha:1.0];
    self.view = self.webView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSURL *url = [[NSBundle mainBundle] URLForResource:@"index" withExtension:@"html"];
    pad_diag([NSString stringWithFormat:@"bundle url=%@", url]);
    if (url) {
        [self.webView loadFileURL:url allowingReadAccessToURL:url.URLByDeletingLastPathComponent];
    }
}

#pragma mark - WebView navigation

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    pad_diag([NSString stringWithFormat:@"web didFinish bounds=%@", NSStringFromCGRect(webView.bounds)]);
    NSString *js = @"var h=document.getElementById('page-home');var r=h.getBoundingClientRect();JSON.stringify({homeDisplay:getComputedStyle(h).display,h:h.offsetHeight,w:h.offsetWidth,top:Math.round(r.top),scrollH:document.body.scrollHeight,text:(h.innerText||'').slice(0,40)})";
    [webView evaluateJavaScript:js completionHandler:^(id v, NSError *e) {
        pad_diag([NSString stringWithFormat:@"dom=%@", v]);
    }];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    pad_diag([NSString stringWithFormat:@"web didFailProvisional: %@", error.localizedDescription]);
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    pad_diag([NSString stringWithFormat:@"web didFail: %@", error.localizedDescription]);
}

#pragma mark - JS bridge

- (void)userContentController:(WKUserContentController *)ucc didReceiveScriptMessage:(WKScriptMessage *)message {
    id body = message.body;
    if (![body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *req = (NSDictionary *)body;
    NSString *reqId = [req[@"id"] description];
    NSString *action = [req[@"action"] description];
    NSDictionary *payload = [req[@"payload"] isKindOfClass:[NSDictionary class]] ? req[@"payload"] : @{};

    NSDictionary *result = [self handleAction:action payload:payload];
    NSMutableDictionary *reply = [@{
        @"id": reqId ?: @"",
        @"ok": result[@"error"] ? @NO : @YES,
    } mutableCopy];
    if (result[@"data"]) reply[@"data"] = result[@"data"];
    if (result[@"error"]) reply[@"error"] = result[@"error"];

    NSData *json = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
    if (!json) return;
    NSString *js = [NSString stringWithFormat:@"window.__padReply(%@);",
                    [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]];
    [self.webView evaluateJavaScript:js completionHandler:nil];
}

- (NSDictionary *)handleAction:(NSString *)action payload:(NSDictionary *)payload {
    NSFileManager *fm = [NSFileManager defaultManager];
    pad_diag([NSString stringWithFormat:@"recv action=%@ payload=%@", action, payload]);

    if ([action isEqualToString:@"list"]) {
        NSDictionary *reg = loadRegistry(fm);
        NSArray *profiles = reg[@"profiles"] ?: @[];
        NSMutableArray *backups = [NSMutableArray array];
        for (NSDictionary *p in profiles) {
            [backups addObject:@{
                @"name": p[@"name"] ?: @"",
                @"phone": p[@"phone"] ?: @"",
                @"masked": p[@"masked"] ?: @"",
                @"created": p[@"created"] ?: @"",
                @"size": p[@"size"] ?: @0,
            }];
        }
        pad_diag([NSString stringWithFormat:@"list count=%lu", (unsigned long)backups.count]);
        return @{ @"data": @{ @"backups": backups } };
    }

    if ([action isEqualToString:@"current"]) {
        NSString *dir = resolveDataDir(fm);
        NSMutableDictionary *acc = [[NSMutableDictionary alloc] initWithDictionary:readAccount(fm, dir)];
        acc[@"active"] = @"";
        pad_diag([NSString stringWithFormat:@"current dir=%@ acc=%@", dir, acc]);
        return @{ @"data": acc };
    }

    // 写操作：备份 / 还原 / 删除 / 清空 —— 执行层接入中。
    return @{ @"error": [NSString stringWithFormat:@"action '%@' 待接入执行层", action ?: @"(null)"] };
}

@end

#pragma mark - AppDelegate

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[PadViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
