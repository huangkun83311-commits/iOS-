// SwitchPad.m
// 手机端本地快照控制台：独立 SpringBoard APP，内嵌 WKWebView 加载本地前端。
// JS 桥协议：前端 postMessage {id, action, payload}；原生回 {id, ok, data, error}。
// 第一版只读快照列表；备份/还原/删除走特权执行通道，接口预留，待接入。

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

static NSString * const kSwitchRoot = @"/var/mobile/Switcher";

#pragma mark - ViewController

@interface PadViewController : UIViewController <WKScriptMessageHandler>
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
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = self.webView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSURL *url = [[NSBundle mainBundle] URLForResource:@"index" withExtension:@"html"];
    if (url) {
        [self.webView loadFileURL:url allowingReadAccessToURL:url.URLByDeletingLastPathComponent];
    }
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
    if ([action isEqualToString:@"list"]) {
        return [self listBackups];
    }
    if ([action isEqualToString:@"current"]) {
        // 当前账号/选中备份：特权通道接入后回填容器登录态。
        return @{ @"data": @{ @"account": @"", @"masked": @"", @"loggedIn": @NO, @"active": @"" } };
    }
    // 写操作：备份 / 还原 / 删除 / 清空 —— 待特权执行通道。
    return @{ @"error": [NSString stringWithFormat:@"action '%@' 待特权执行通道接入", action ?: @"(null)"] };
}

- (NSDictionary *)listBackups {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *backups = [NSMutableArray array];
    NSArray *entries = [fm contentsOfDirectoryAtPath:kSwitchRoot error:nil];
    for (NSString *name in entries) {
        if ([name hasPrefix:@"."]) continue;
        NSString *full = [kSwitchRoot stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            NSDate *mtime = attrs[NSFileModificationDate];
            [backups addObject:@{
                @"name": name,
                @"mtime": mtime ? @([mtime timeIntervalSince1970]) : @0,
            }];
        }
    }
    [backups sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES]]];
    return @{ @"data": @{ @"backups": backups } };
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
