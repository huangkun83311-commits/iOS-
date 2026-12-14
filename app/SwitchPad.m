// SwitchPad.m
// 手机端本地快照控制台：纯 UIKit 原生界面。
// 所有容器读写 / 进程控制经本地 Unix socket 交给 root 特权助手 SwitchHelper，
// 壳自身受 iOS 沙盒限制，不直读目标应用容器。

#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <unistd.h>
#import <string.h>
#import <dispatch/dispatch.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString * const kSockPath = @"/var/mobile/Switcher/helper.sock";

static void ss_log(NSString *line);
static NSUInteger countSub(UIView *v);

@class SettingsVC;

@interface ParamsVC : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *sections;
- (instancetype)initWithProfile:(NSDictionary *)prof sys:(NSDictionary *)sys;
@end

@interface AppsVC : UITableViewController <UITextFieldDelegate>
@property (nonatomic, strong) NSArray<NSDictionary *> *apps;
@property (nonatomic, copy) NSString *targetBundle;
@property (nonatomic, strong) UITextField *search;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, copy) void (^onSelect)(NSDictionary *app);
- (UIImage *)scaled:(UIImage *)img size:(CGFloat)side;
@end

@interface SettingsVC : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *groups;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableSet *> *sel;
- (instancetype)initWithPool:(NSDictionary *)pool settings:(NSDictionary *)settings;
- (void)persist;
@end

@interface PoolVC : UITableViewController
@property (nonatomic, weak) SettingsVC *owner;
@property (nonatomic, strong) NSDictionary *group;
- (instancetype)initWithGroup:(NSDictionary *)g owner:(SettingsVC *)owner;
@end

// 导出 / 导入的二级页：先看清路径和内容，再确认。
@interface TransferVC : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, assign) NSInteger mode;        // 0 导出 1 导入
@property (nonatomic, strong) NSArray<NSDictionary *> *items;
@property (nonatomic, copy) NSString *dir;
@property (nonatomic, copy) NSString *pickedPath;
@property (nonatomic, strong) NSMutableSet<NSString *> *checked;   // 导出页勾了哪些（默认全勾）
@property (nonatomic, copy) void (^onDone)(void);
- (instancetype)initWithMode:(NSInteger)mode items:(NSArray *)items dir:(NSString *)dir;
@end

#pragma mark - 助手客户端（本地 Unix socket）

static NSDictionary *helperCall(NSDictionary *req) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, [kSockPath UTF8String], sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) { close(fd); return nil; }
    NSData *reqData = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    NSMutableData *out = [NSMutableData dataWithData:reqData];
    char nl = '\n';
    [out appendBytes:&nl length:1];
    send(fd, out.bytes, out.length, 0);

    NSMutableData *resp = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = recv(fd, buf, sizeof(buf), 0)) > 0) {
        [resp appendBytes:buf length:n];
        if (memchr(buf, '\n', n)) break;
    }
    close(fd);
    id o = resp.length ? [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil] : nil;
    return [o isKindOfClass:[NSDictionary class]] ? o : nil;
}

#pragma mark - 诊断 / 视图计数

static NSUInteger countSub(UIView *v) {
    NSUInteger n = v.subviews.count;
    for (UIView *s in v.subviews) n += countSub(s);
    return n;
}

static void ss_log(NSString *line) {
    NSString *path = @"/var/mobile/Switcher/pad_diag.log";
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!h) return;
    [h seekToEndOfFile];
    [h writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

#pragma mark - 配色

static UIColor *cBg(void) { return [UIColor colorWithRed:0.957 green:0.961 blue:0.976 alpha:1]; }
static UIColor *cCard(void) { return UIColor.whiteColor; }
static UIColor *cText(void) { return [UIColor colorWithRed:0.11 green:0.11 blue:0.12 alpha:1]; }
static UIColor *cSub(void) { return [UIColor colorWithRed:0.54 green:0.54 blue:0.56 alpha:1]; }
static UIColor *cOrange(void) { return [UIColor colorWithRed:1.0 green:0.54 blue:0.0 alpha:1]; }
static UIColor *cBlue(void) { return [UIColor colorWithRed:0.184 green:0.502 blue:0.929 alpha:1]; }

#pragma mark - 工具视图

static UIView *cardView(void) {
    UIView *v = [[UIView alloc] init];
    v.backgroundColor = cCard();
    v.layer.cornerRadius = 16;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    return v;
}

static UILabel *label(NSString *text, CGFloat size, UIColor *color, UIFontWeight weight) {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

#pragma mark - 主控制器

static NSString *fmtSize(unsigned long long b) {
    double gb = b / 1000000000.0;
    if (gb >= 10) return [NSString stringWithFormat:@"%.0f GB", gb];
    if (gb >= 1)  return [NSString stringWithFormat:@"%.1f GB", gb];
    return [NSString stringWithFormat:@"%.0f MB", b / 1000000.0];
}

// 备份名一律按原样显示（2026-12-14-19-30-39），不再缩成 12-14 19:30：
// 缩了以后同一天多条备份分不清，而且爱思里看到的目录名和界面要能对上。
static NSString *prettyName(NSString *name) {
    if (![name isKindOfClass:NSString.class] || !name.length) return @"全新环境";
    return name;
}

@interface RootVC : UIViewController <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIScrollView *homeScroll;   // 清理页独立滚动，内容多也不会压扁卡片
@property (nonatomic, strong) UIScrollView *bkScroll;     // 备份页独立滚动
@property (nonatomic, strong) UIView *homePanel;
@property (nonatomic, strong) UIView *backupPanel;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<NSDictionary *> *backups;
@property (nonatomic, copy) NSString *activeName;
@property (nonatomic, copy) NSDictionary *account;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *homeTarget;
@property (nonatomic, strong) UILabel *devModel;
@property (nonatomic, strong) UILabel *devOs;
@property (nonatomic, strong) UILabel *statLabel;
// 首页卡片：环境 / IP / 归属地 / 定位 / 存储 / 内存
@property (nonatomic, strong) UILabel *envLabel;
@property (nonatomic, strong) UILabel *ipLabel;
@property (nonatomic, strong) UILabel *addrLabel;
@property (nonatomic, strong) UILabel *locLabel;
@property (nonatomic, strong) UILabel *diskPctLabel;
@property (nonatomic, strong) UILabel *diskText;
@property (nonatomic, strong) UIProgressView *diskBar;
@property (nonatomic, strong) UILabel *memPctLabel;
@property (nonatomic, strong) UIProgressView *memBar;
// 备份列表工具条
@property (nonatomic, strong) UIButton *sortBtn;
@property (nonatomic, strong) UIButton *editBtn;
@property (nonatomic, assign) NSInteger cursor;
@property (nonatomic, assign) BOOL sortLatest;
@property (nonatomic, copy) NSString *keyword;
@property (nonatomic, strong) NSDictionary *sysInfo;
@property (nonatomic, strong) NSDictionary *targetInfo;
@property (nonatomic, strong) NSDictionary *profile;
@property (nonatomic, strong) UIButton *tabHome, *tabBackup;
// 目标应用图标 + 备份多选导出
@property (nonatomic, strong) UIImageView *targetIconView;
@property (nonatomic, strong) UIImage *targetIcon;
@property (nonatomic, copy) NSString *targetIconBundle;
@property (nonatomic, strong) NSMutableSet<NSString *> *picked;
@property (nonatomic, strong) UIButton *allBtn;
// 备份页新版工具条：一条常态条（导出/导入/上一条/下一条/编辑）+ 一条编辑条（删除(N)/全选/取消）
@property (nonatomic, strong) UIView *toolsBar;
@property (nonatomic, strong) UIView *editBar;
@property (nonatomic, strong) UIButton *delBtn;
@property (nonatomic, assign) BOOL editMode;
- (UIView *)toolBarWithTitles:(NSArray *)titles tags:(NSArray *)tags;
- (void)enterEdit:(BOOL)on;
- (void)syncEditBar;
- (void)batchDelete;
- (UIImage *)scaled:(UIImage *)img size:(CGFloat)side;
@end

@implementation RootVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = cBg();
    self.picked = [NSMutableSet set];
    [self buildLayout];
    [self refresh];
    // 常驻轮询调试请求通道：不用重启壳，SSH 写个文件就能触发命令并拿到耗时。
    [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(autoRunTick)
                                   userInfo:nil repeats:YES];
}

- (void)autoRunTick {
    [self autoRunIfRequested];
    [self applyDebugTab];
    [self debugShotIfRequested];
}

// 调试用：SSH 写 Documents/want_shot，2 秒内把当前这一屏存成 Documents/shot.png 并删标记。
// （设备上没有靠谱的远程截图通道，自渲染最省事，也方便对照设计稿逐像素看。）
- (void)debugShotIfRequested {
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *flag = [doc stringByAppendingPathComponent:@"want_shot"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:flag]) return;
    // 沙箱里删不掉这个标记文件，于是用「内容令牌」去重：SSH 每次都写一个新的数字。
    NSString *token = [NSString stringWithContentsOfFile:flag encoding:NSUTF8StringEncoding error:nil] ?: @"";
    static NSString *lastToken = nil;
    if ([token isEqualToString:lastToken]) return;
    lastToken = token;
    UIWindow *w = self.view.window;
    if (!w) return;
    // 用 layer 的 renderInContext 而不是 drawViewHierarchyInRect：App 被压到后台时
    // 前者仍能画出内容，后者只会得到一张纯白图。
    CGSize size = self.view.bounds.size;
    UIGraphicsBeginImageContextWithOptions(size, NO, 0);
    [self.view.layer renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    NSData *png = UIImagePNGRepresentation(img);
    // 容器 Documents 在 rootless 真机上偶发写不进去，直接落到爱思能看的公共目录
    NSString *out = @"/var/mobile/Media/AKUNBackup/shot.png";
    [[NSFileManager defaultManager] createDirectoryAtPath:@"/var/mobile/Media/AKUNBackup"
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *err = nil;
    BOOL ok = png && [png writeToFile:out options:NSDataWritingAtomic error:&err];
    if (!ok) {
        out = [doc stringByAppendingPathComponent:@"shot.png"];
        err = nil;
        ok = png && [png writeToFile:out options:NSDataWritingAtomic error:&err];
    }
    ss_log([NSString stringWithFormat:@"debugShot %@ %lu bytes -> %@ err=%@",
            ok ? @"ok" : @"fail", (unsigned long)png.length, out, err.localizedDescription ?: @"-"]);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    NSString *masked = self.account[@"masked"] ?: self.account[@"account"] ?: @"—";
    ss_log([NSString stringWithFormat:@"viewDidAppear bounds=%@ subviews=%lu target=%@ backups=%lu",
           NSStringFromCGRect(self.view.bounds),
           (unsigned long)countSub(self.view), masked,
           (unsigned long)self.backups.count]);
    // 启动一律落在主界面：早前调试用的“自动进设置页”标记也一并清掉。
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    [[NSFileManager defaultManager] removeItemAtPath:[doc stringByAppendingPathComponent:@"open_settings"] error:nil];
    [self applyDebugTab];
    [self autoRunIfRequested];
}

// 调试钩子：SSH 写 Documents/start_tab（1=备份页 10=备份页+导出二级页 11=导入二级页），
// 真机上不用手点也能把指定页面拉起来截图。除了启动时看，也在 2 秒轮询里看，
// 这样 App 已经在前台时写标记也能生效（前台时 viewDidAppear 不会再触发）。
- (void)applyDebugTab {
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *tabPath = [doc stringByAppendingPathComponent:@"start_tab"];
    NSString *tab = [NSString stringWithContentsOfFile:tabPath encoding:NSUTF8StringEncoding error:nil];
    tab = [tab stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!tab.length) return;
    static NSString *lastTab = nil;
    if ([tab isEqualToString:lastTab]) return;
    lastTab = tab;
    NSInteger v = tab.integerValue;
    ss_log([NSString stringWithFormat:@"applyDebugTab tab=%@ v=%ld doc=%@", tab, (long)v, doc]);
    if (v <= 0) return;
    [self showPanel:1];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (v == 10) [self exportPicked];
        else if (v == 11) [self pickImport];
    });
}

// 调试用：Documents/run_cmd.json 存在时，把里面的请求原样发给助手并把耗时写进日志。
// 用 SSH 就能压测备份/还原，不用手点界面。
- (void)autoRunIfRequested {
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *path = [doc stringByAppendingPathComponent:@"run_cmd.json"];
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d) return;
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    NSDictionary *req = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![req isKindOfClass:NSDictionary.class]) return;
    ss_log([NSString stringWithFormat:@"autoRun start %@", req]);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDate *t0 = [NSDate date];
        NSDictionary *resp = helperCall(req);
        NSTimeInterval cost = [[NSDate date] timeIntervalSinceDate:t0];
        ss_log([NSString stringWithFormat:@"autoRun done cmd=%@ cost=%.2fs resp=%@",
                req[@"cmd"] ?: @"?", cost, resp ?: @{}]);
        NSData *out = [NSJSONSerialization dataWithJSONObject:(resp ?: @{}) options:0 error:nil];
        if (out) [out writeToFile:[doc stringByAppendingPathComponent:@"run_cmd.result"] atomically:YES];
    });
}

- (void)buildLayout {
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;

    // 两个页面各自一个滚动视图：内容高度跟着内容走，卡片不会被挤扁。
    self.homeScroll = [self makeScroll];
    [self.view addSubview:self.homeScroll];
    self.bkScroll = [self makeScroll];
    self.bkScroll.hidden = YES;
    [self.view addSubview:self.bkScroll];
    for (UIScrollView *sv in @[self.homeScroll, self.bkScroll]) {
        [NSLayoutConstraint activateConstraints:@[
            [sv.topAnchor constraintEqualToAnchor:g.topAnchor],
            [sv.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-84],
            [sv.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
            [sv.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        ]];
    }
    self.scroll = self.homeScroll;

    self.homePanel = [self buildHome];
    [self pinPanel:self.homePanel into:self.homeScroll];

    self.backupPanel = [self buildBackup];
    [self pinPanel:self.backupPanel into:self.bkScroll];

    [self buildTabBar];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.spinner.hidesWhenStopped = YES;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.spinner];
    [self.spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor].active = YES;
    [self.spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor].active = YES;

    [self showPanel:0];
}

- (UIScrollView *)makeScroll {
    UIScrollView *sv = [[UIScrollView alloc] init];
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    sv.showsVerticalScrollIndicator = YES;
    sv.alwaysBounceVertical = YES;
    return sv;
}

// 面板高度由内容决定（不再钉死到底部），宽跟随滚动区，这样才能真正滚动。
- (void)pinPanel:(UIView *)p into:(UIScrollView *)sv {
    [sv addSubview:p];          // 必须先加进滚动视图，否则约束没有共同父视图会直接抛异常
    UILayoutGuide *cg = sv.contentLayoutGuide;
    UILayoutGuide *fg = sv.frameLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [p.topAnchor constraintEqualToAnchor:cg.topAnchor constant:12],
        [p.bottomAnchor constraintEqualToAnchor:cg.bottomAnchor constant:-16],
        [p.leadingAnchor constraintEqualToAnchor:fg.leadingAnchor constant:14],
        [p.trailingAnchor constraintEqualToAnchor:fg.trailingAnchor constant:-14],
    ]];
}

- (UIView *)buildHome {
    UIView *panel = [[UIView alloc] init];
    panel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:panel.topAnchor constant:4],
        [stack.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
    ]];

    // 标题行（不要公告、不要增强模式）
    UIView *head = [[UIView alloc] init];
    UILabel *title = label(@"AKUN备份", 24, cText(), UIFontWeightBold);
    [head addSubview:title];
    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:head.topAnchor constant:8],
        [title.leadingAnchor constraintEqualToAnchor:head.leadingAnchor constant:4],
        [title.bottomAnchor constraintEqualToAnchor:head.bottomAnchor constant:-6],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:head.trailingAnchor constant:-4],
    ]];
    [stack addArrangedSubview:head];

    // ① 环境卡：当前环境 + 外网 IP + 归属地 + 定位
    UIView *env = cardView();
    UIView *envIcon = [[UIView alloc] init];
    envIcon.backgroundColor = [cBlue() colorWithAlphaComponent:0.12];
    envIcon.layer.cornerRadius = 10;
    envIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [env addSubview:envIcon];
    UILabel *envGlyph = label(@"移", 14, cBlue(), UIFontWeightBold);
    envGlyph.textAlignment = NSTextAlignmentCenter;
    [envIcon addSubview:envGlyph];

    self.envLabel = label(@"全新环境", 17, cText(), UIFontWeightBold);
    self.ipLabel = label(@"IP —", 13, cText(), UIFontWeightRegular);
    self.addrLabel = label(@"归属地 —", 13, cSub(), UIFontWeightRegular);
    self.locLabel = label(@"定位 —", 13, cSub(), UIFontWeightRegular);
    [env addSubview:self.envLabel];
    [env addSubview:self.ipLabel];
    [env addSubview:self.addrLabel];
    [env addSubview:self.locLabel];

    [NSLayoutConstraint activateConstraints:@[
        [envIcon.topAnchor constraintEqualToAnchor:env.topAnchor constant:14],
        [envIcon.leadingAnchor constraintEqualToAnchor:env.leadingAnchor constant:14],
        [envIcon.widthAnchor constraintEqualToConstant:36],
        [envIcon.heightAnchor constraintEqualToConstant:36],
        [envGlyph.centerXAnchor constraintEqualToAnchor:envIcon.centerXAnchor],
        [envGlyph.centerYAnchor constraintEqualToAnchor:envIcon.centerYAnchor],

        [self.envLabel.topAnchor constraintEqualToAnchor:env.topAnchor constant:14],
        [self.envLabel.leadingAnchor constraintEqualToAnchor:envIcon.trailingAnchor constant:12],
        [self.envLabel.trailingAnchor constraintEqualToAnchor:env.trailingAnchor constant:-14],
        [self.ipLabel.topAnchor constraintEqualToAnchor:self.envLabel.bottomAnchor constant:5],
        [self.ipLabel.leadingAnchor constraintEqualToAnchor:self.envLabel.leadingAnchor],
        [self.ipLabel.trailingAnchor constraintEqualToAnchor:self.envLabel.trailingAnchor],
        [self.addrLabel.topAnchor constraintEqualToAnchor:self.ipLabel.bottomAnchor constant:3],
        [self.addrLabel.leadingAnchor constraintEqualToAnchor:self.envLabel.leadingAnchor],
        [self.addrLabel.trailingAnchor constraintEqualToAnchor:self.envLabel.trailingAnchor],
        [self.locLabel.topAnchor constraintEqualToAnchor:self.addrLabel.bottomAnchor constant:3],
        [self.locLabel.leadingAnchor constraintEqualToAnchor:self.envLabel.leadingAnchor],
        [self.locLabel.trailingAnchor constraintEqualToAnchor:self.envLabel.trailingAnchor],
        [self.locLabel.bottomAnchor constraintEqualToAnchor:env.bottomAnchor constant:-14],
    ]];
    [stack addArrangedSubview:env];

    // ② 存储卡
    UIView *disk = cardView();
    UILabel *diskTitle = label(@"存储空间", 15, cText(), UIFontWeightSemibold);
    self.diskPctLabel = label(@"—", 15, cBlue(), UIFontWeightBold);
    self.diskPctLabel.textAlignment = NSTextAlignmentRight;
    self.diskBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.diskBar.progressTintColor = cBlue();
    self.diskBar.trackTintColor = [UIColor colorWithWhite:0.92 alpha:1];
    self.diskBar.layer.cornerRadius = 3;
    self.diskBar.clipsToBounds = YES;
    self.diskBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.diskText = label(@"已用 — · 剩余 — · 共 —", 12, cSub(), UIFontWeightRegular);
    [disk addSubview:diskTitle];
    [disk addSubview:self.diskPctLabel];
    [disk addSubview:self.diskBar];
    [disk addSubview:self.diskText];
    [NSLayoutConstraint activateConstraints:@[
        [diskTitle.topAnchor constraintEqualToAnchor:disk.topAnchor constant:14],
        [diskTitle.leadingAnchor constraintEqualToAnchor:disk.leadingAnchor constant:14],
        [self.diskPctLabel.centerYAnchor constraintEqualToAnchor:diskTitle.centerYAnchor],
        [self.diskPctLabel.trailingAnchor constraintEqualToAnchor:disk.trailingAnchor constant:-14],
        [self.diskBar.topAnchor constraintEqualToAnchor:diskTitle.bottomAnchor constant:10],
        [self.diskBar.leadingAnchor constraintEqualToAnchor:disk.leadingAnchor constant:14],
        [self.diskBar.trailingAnchor constraintEqualToAnchor:disk.trailingAnchor constant:-14],
        [self.diskBar.heightAnchor constraintEqualToConstant:6],
        [self.diskText.topAnchor constraintEqualToAnchor:self.diskBar.bottomAnchor constant:8],
        [self.diskText.leadingAnchor constraintEqualToAnchor:disk.leadingAnchor constant:14],
        [self.diskText.trailingAnchor constraintEqualToAnchor:disk.trailingAnchor constant:-14],
        [self.diskText.bottomAnchor constraintEqualToAnchor:disk.bottomAnchor constant:-14],
    ]];
    [stack addArrangedSubview:disk];

    // ③ 内存卡
    UIView *mem = cardView();
    UILabel *memTitle = label(@"运行内存", 15, cText(), UIFontWeightSemibold);
    self.memPctLabel = label(@"—", 14, cSub(), UIFontWeightRegular);
    self.memPctLabel.textAlignment = NSTextAlignmentRight;
    self.memBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.memBar.progressTintColor = [UIColor colorWithRed:0.16 green:0.71 blue:0.45 alpha:1];
    self.memBar.trackTintColor = [UIColor colorWithWhite:0.92 alpha:1];
    self.memBar.layer.cornerRadius = 3;
    self.memBar.clipsToBounds = YES;
    self.memBar.translatesAutoresizingMaskIntoConstraints = NO;
    [mem addSubview:memTitle];
    [mem addSubview:self.memPctLabel];
    [mem addSubview:self.memBar];
    [NSLayoutConstraint activateConstraints:@[
        [memTitle.topAnchor constraintEqualToAnchor:mem.topAnchor constant:14],
        [memTitle.leadingAnchor constraintEqualToAnchor:mem.leadingAnchor constant:14],
        [self.memPctLabel.centerYAnchor constraintEqualToAnchor:memTitle.centerYAnchor],
        [self.memPctLabel.trailingAnchor constraintEqualToAnchor:mem.trailingAnchor constant:-14],
        [self.memBar.topAnchor constraintEqualToAnchor:memTitle.bottomAnchor constant:10],
        [self.memBar.leadingAnchor constraintEqualToAnchor:mem.leadingAnchor constant:14],
        [self.memBar.trailingAnchor constraintEqualToAnchor:mem.trailingAnchor constant:-14],
        [self.memBar.heightAnchor constraintEqualToConstant:6],
        [self.memBar.bottomAnchor constraintEqualToAnchor:mem.bottomAnchor constant:-16],
    ]];
    [stack addArrangedSubview:mem];

    // ④ 设备信息卡
    UIView *dev = cardView();
    UILabel *devTitle = label(@"设备信息", 16, cText(), UIFontWeightSemibold);
    self.devModel = label(@"—", 14, cSub(), UIFontWeightRegular);
    self.devModel.textAlignment = NSTextAlignmentRight;
    [dev addSubview:devTitle];
    [dev addSubview:self.devModel];
    [NSLayoutConstraint activateConstraints:@[
        [devTitle.topAnchor constraintEqualToAnchor:dev.topAnchor constant:16],
        [devTitle.leadingAnchor constraintEqualToAnchor:dev.leadingAnchor constant:14],
        [self.devModel.centerYAnchor constraintEqualToAnchor:devTitle.centerYAnchor],
        [self.devModel.trailingAnchor constraintEqualToAnchor:dev.trailingAnchor constant:-14],
        [self.devModel.leadingAnchor constraintGreaterThanOrEqualToAnchor:devTitle.trailingAnchor constant:8],
        [devTitle.bottomAnchor constraintEqualToAnchor:dev.bottomAnchor constant:-16],
    ]];
    [stack addArrangedSubview:dev];
    dev.userInteractionEnabled = YES;
    [dev addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openParams)]];

    // ⑤ 目标应用（一行，跟参考产品一样紧凑）
    UIView *target = cardView();
    target.layer.cornerRadius = 14;
    self.targetIconView = [[UIImageView alloc] init];
    self.targetIconView.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1];
    self.targetIconView.layer.cornerRadius = 6;
    self.targetIconView.clipsToBounds = YES;
    self.targetIconView.translatesAutoresizingMaskIntoConstraints = NO;
    [target addSubview:self.targetIconView];

    UILabel *tTitle = label(@"目标应用", 11, cSub(), UIFontWeightRegular);
    self.homeTarget = label(@"中国移动 · cn.10086.app", 13, cText(), UIFontWeightMedium);
    UILabel *chev = label(@"›", 20, cSub(), UIFontWeightRegular);
    [target addSubview:tTitle];
    [target addSubview:self.homeTarget];
    [target addSubview:chev];
    [NSLayoutConstraint activateConstraints:@[
        [self.targetIconView.leadingAnchor constraintEqualToAnchor:target.leadingAnchor constant:12],
        [self.targetIconView.centerYAnchor constraintEqualToAnchor:target.centerYAnchor],
        [self.targetIconView.widthAnchor constraintEqualToConstant:24],
        [self.targetIconView.heightAnchor constraintEqualToConstant:24],

        [tTitle.topAnchor constraintEqualToAnchor:target.topAnchor constant:10],
        [tTitle.leadingAnchor constraintEqualToAnchor:self.targetIconView.trailingAnchor constant:10],
        [self.homeTarget.topAnchor constraintEqualToAnchor:tTitle.bottomAnchor constant:1],
        [self.homeTarget.leadingAnchor constraintEqualToAnchor:tTitle.leadingAnchor],
        [self.homeTarget.trailingAnchor constraintLessThanOrEqualToAnchor:chev.leadingAnchor constant:-6],
        [self.homeTarget.bottomAnchor constraintEqualToAnchor:target.bottomAnchor constant:-10],

        [chev.trailingAnchor constraintEqualToAnchor:target.trailingAnchor constant:-12],
        [chev.centerYAnchor constraintEqualToAnchor:target.centerYAnchor],
    ]];
    [stack addArrangedSubview:target];
    target.userInteractionEnabled = YES;
    [target addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openApps)]];
    self.targetIconView.userInteractionEnabled = NO;

    // ⑥ 操作按钮
    UIView *btnRow = [[UIView alloc] init];
    UIButton *clean = [UIButton buttonWithType:UIButtonTypeSystem];
    [clean setTitle:@"✨ 隐私清理" forState:UIControlStateNormal];
    [clean setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    clean.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    clean.backgroundColor = cOrange();
    clean.layer.cornerRadius = 16;
    clean.translatesAutoresizingMaskIntoConstraints = NO;
    [clean addTarget:self action:@selector(doReset) forControlEvents:UIControlEventTouchUpInside];
    [btnRow addSubview:clean];

    UIButton *raw = [UIButton buttonWithType:UIButtonTypeSystem];
    [raw setTitle:@"↺ 原始机器" forState:UIControlStateNormal];
    [raw setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    raw.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    raw.backgroundColor = cBlue();
    raw.layer.cornerRadius = 16;
    raw.translatesAutoresizingMaskIntoConstraints = NO;
    [raw addTarget:self action:@selector(placeholder:) forControlEvents:UIControlEventTouchUpInside];
    [btnRow addSubview:raw];

    [NSLayoutConstraint activateConstraints:@[
        [clean.leadingAnchor constraintEqualToAnchor:btnRow.leadingAnchor],
        [clean.topAnchor constraintEqualToAnchor:btnRow.topAnchor],
        [clean.bottomAnchor constraintEqualToAnchor:btnRow.bottomAnchor],
        [clean.heightAnchor constraintEqualToConstant:52],
        [raw.leadingAnchor constraintEqualToAnchor:clean.trailingAnchor constant:12],
        [raw.trailingAnchor constraintEqualToAnchor:btnRow.trailingAnchor],
        [raw.topAnchor constraintEqualToAnchor:btnRow.topAnchor],
        [raw.bottomAnchor constraintEqualToAnchor:btnRow.bottomAnchor],
        [raw.widthAnchor constraintEqualToAnchor:clean.widthAnchor],
    ]];
    [stack addArrangedSubview:btnRow];

    return panel;
}

- (UIView *)buildBackup {
    UIView *panel = [[UIView alloc] init];
    panel.translatesAutoresizingMaskIntoConstraints = NO;

    // 一条工具条就够，全部置顶：导出 / 导入 / 上一条 / 下一条 / 编辑
    self.toolsBar = [self toolBarWithTitles:@[@"导出", @"导入", @"▲ 上一条", @"▼ 下一条", @"编辑"]
                                      tags:@[@0, @1, @2, @3, @4]];
    [panel addSubview:self.toolsBar];

    // 编辑态：删除(N) / 全选 / 取消
    self.editBar = [self toolBarWithTitles:@[@"删除(0)", @"全选", @"取消"]
                                     tags:@[@10, @11, @12]];
    self.editBar.hidden = YES;
    [panel addSubview:self.editBar];
    self.delBtn = [self.editBar viewWithTag:10];

    self.table = [[UITableView alloc] init];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.table.backgroundColor = UIColor.clearColor;
    self.table.rowHeight = 52;
    [panel addSubview:self.table];

    [NSLayoutConstraint activateConstraints:@[
        [self.toolsBar.topAnchor constraintEqualToAnchor:panel.topAnchor],
        [self.toolsBar.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [self.toolsBar.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [self.toolsBar.heightAnchor constraintEqualToConstant:32],

        [self.editBar.topAnchor constraintEqualToAnchor:self.toolsBar.topAnchor],
        [self.editBar.leadingAnchor constraintEqualToAnchor:self.toolsBar.leadingAnchor],
        [self.editBar.trailingAnchor constraintEqualToAnchor:self.toolsBar.trailingAnchor],
        [self.editBar.heightAnchor constraintEqualToAnchor:self.toolsBar.heightAnchor],

        [self.table.topAnchor constraintEqualToAnchor:self.toolsBar.bottomAnchor constant:8],
        [self.table.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [self.table.heightAnchor constraintEqualToConstant:400],
    ]];
    return panel;
}

// 等宽按钮条；tag 由外部解释
- (UIView *)toolBarWithTitles:(NSArray *)titles tags:(NSArray *)tags {
    UIView *bar = [[UIView alloc] init];
    bar.backgroundColor = [UIColor colorWithWhite:0.96 alpha:1];
    bar.layer.cornerRadius = 9;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    NSMutableArray *btns = [NSMutableArray array];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:cBlue() forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        b.tag = [tags[i] integerValue];
        [b addTarget:self action:@selector(toolTap:) forControlEvents:UIControlEventTouchUpInside];
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [bar addSubview:b];
        [btns addObject:b];
    }
    [btns enumerateObjectsUsingBlock:^(UIButton *b, NSUInteger i, BOOL *stop) {
        [b.topAnchor constraintEqualToAnchor:bar.topAnchor].active = YES;
        [b.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor].active = YES;
        [b.widthAnchor constraintEqualToAnchor:bar.widthAnchor multiplier:1.0 / titles.count].active = YES;
        if (i == 0) [b.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor].active = YES;
        else [b.leadingAnchor constraintEqualToAnchor:((UIButton *)btns[i - 1]).trailingAnchor].active = YES;
    }];
    return bar;
}

// 「导入」二级页：列固定目录里的包 → 点选 → 确认导入
- (void)pickImport {
    __weak typeof(self) wself = self;
    [self runCommand:@{@"cmd": @"packages"} then:^(NSDictionary *r) {
        typeof(self) s = wself;
        if (!s) return;
        NSArray *files = r[@"files"];
        NSString *dir = r[@"dir"] ?: @"/var/mobile/Media/AKUNBackup";
        TransferVC *t = [[TransferVC alloc] initWithMode:1 items:(files ?: @[]) dir:dir];
        t.onDone = ^{ [s refresh]; };
        // 根控制器不在 UINavigationController 里，push 会静默无效，必须模态包一层导航。
        ss_log([NSString stringWithFormat:@"pickImport present files=%lu nav=%d",
                (unsigned long)(files ?: @[]).count, s.navigationController != nil]);
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:t];
        [s presentViewController:nav animated:YES completion:nil];
    }];
}

- (void)documentPicker:(UIDocumentPickerViewController *)c didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *u = urls.firstObject;
    if (!u) return;
    NSData *d = [NSData dataWithContentsOfURL:u];
    if (!d.length) { [self toast:@"读不到这个文件"]; return; }
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dst = [doc stringByAppendingPathComponent:@"import.zip"];
    if (![d writeToFile:dst atomically:YES]) { [self toast:@"写入失败"]; return; }
    [self runCommand:@{@"cmd": @"import", @"file": dst}];
}

- (void)toolTap:(UIButton *)b {
    NSArray *vis = [self visibleBackups];
    switch (b.tag) {
        case 0:  [self exportPicked]; return;                 // 导出 → 二级页，默认全选
        case 1:  [self pickImport]; return;                   // 导入 → 二级页，选目录里的 zip
        case 4:  [self enterEdit:YES]; return;                // 编辑 → 批量删除
        case 11: [self toggleSelectAll]; return;              // 编辑态：全选 / 取消全选
        case 12: [self enterEdit:NO]; return;                 // 退出编辑
        case 10: [self batchDelete]; return;                  // 删除(N)
        default: break;
    }
    // 上一个 / 下一个：真正切到相邻那条备份，不是只弹提示
    if (self.editMode) { [self toast:@"先点「取消」退出编辑"]; return; }
    if (!vis.count) { [self toast:@"还没有备份记录"]; return; }
    NSInteger idx = -1;
    for (NSUInteger i = 0; i < vis.count; i++) {
        if ([vis[i][@"name"] isEqualToString:self.activeName]) { idx = (NSInteger)i; break; }
    }
    if (idx < 0) {
        // 当前不在列表里（全新环境）：按排序从头开始
        idx = (b.tag == 2) ? (NSInteger)vis.count : -1;
    }
    NSInteger next = (b.tag == 2) ? idx - 1 : idx + 1;
    if (next < 0 || next >= (NSInteger)vis.count) { [self toast:(b.tag == 2 ? @"已经是第一条" : @"已经是最后一条")]; return; }
    self.cursor = next;
    [self.table selectRowAtIndexPath:[NSIndexPath indexPathForRow:next inSection:0]
                            animated:YES scrollPosition:UITableViewScrollPositionMiddle];
    [self runCommand:@{@"cmd": @"restore", @"name": vis[next][@"name"] ?: @""}];
}

// 进入 / 退出编辑态：换一条工具条，列表行改成圆圈勾
- (void)enterEdit:(BOOL)on {
    self.editMode = on;
    self.toolsBar.hidden = on;
    self.editBar.hidden = !on;
    if (!self.picked) self.picked = [NSMutableSet set];
    [self.picked removeAllObjects];
    [self syncEditBar];
    [self.table reloadData];
}

- (void)syncEditBar {
    NSArray *vis = [self visibleBackups];
    NSUInteger n = self.picked.count;
    [self.delBtn setTitle:[NSString stringWithFormat:@"删除(%lu)", (unsigned long)n] forState:UIControlStateNormal];
    self.delBtn.enabled = (n > 0);
    self.delBtn.alpha = (n > 0) ? 1.0 : 0.45;
    UIButton *all = [self.editBar viewWithTag:11];
    NSUInteger selectable = 0;
    for (NSDictionary *p in vis) if (![p[@"name"] isEqualToString:self.activeName]) selectable++;
    [all setTitle:(n && n >= selectable) ? @"取消全选" : @"全选" forState:UIControlStateNormal];
}

// 全选：当前使用那条（正在用的环境）不参与批量删除
- (void)toggleSelectAll {
    NSArray *vis = [self visibleBackups];
    if (!vis.count) { [self toast:@"没有可选的备份"]; return; }
    NSMutableArray *names = [NSMutableArray array];
    for (NSDictionary *p in vis) {
        NSString *n = p[@"name"] ?: @"";
        if (n.length && ![n isEqualToString:self.activeName]) [names addObject:n];
    }
    BOOL all = (self.picked.count >= names.count && names.count > 0);
    [self.picked removeAllObjects];
    if (!all) [self.picked addObjectsFromArray:names];
    [self syncEditBar];
    [self.table reloadData];
}

- (void)batchDelete {
    if (!self.picked.count) { [self toast:@"先勾要删的备份"]; return; }
    NSArray *names = self.picked.allObjects;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"删除备份"
        message:[NSString stringWithFormat:@"删掉这 %lu 条？删了就找不回来了。", (unsigned long)names.count]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive
                                       handler:^(UIAlertAction *x) {
        [self runCommand:@{@"cmd": @"delete", @"names": names}];
        [self enterEdit:NO];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// 导出：交给二级页，默认全部勾上，可以逐条取消
- (void)exportPicked {
    NSArray *vis = [self visibleBackups];
    if (!vis.count) { [self toast:@"没有可导出的备份"]; return; }
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *p in vis) {
        NSString *n = p[@"name"];
        if (!n.length) continue;
        NSString *phone = p[@"masked"] ?: p[@"phone"] ?: @"";
        if (!phone.length) phone = @"未登录";
        NSString *app = p[@"app"] ?: self.targetInfo[@"name"] ?: @"中国移动";
        [items addObject:@{@"name": n,
                           @"label": n,
                           @"sub": [NSString stringWithFormat:@"%@ · %@", phone, app]}];
    }
    TransferVC *t = [[TransferVC alloc] initWithMode:0 items:items dir:@"/var/mobile/Media/AKUNBackup"];
    __weak typeof(self) wself = self;
    t.onDone = ^{ [wself refresh]; };
    // 同理：不能 push，模态包一层导航，二级页才有返回按钮。
    ss_log([NSString stringWithFormat:@"exportPicked present items=%lu nav=%d",
            (unsigned long)items.count, self.navigationController != nil]);
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:t];
    [self presentViewController:nav animated:YES completion:nil];
}

- (NSArray<NSDictionary *> *)pickedList {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *p in [self visibleBackups]) {
        NSString *n = p[@"name"] ?: @"";
        if (n.length && [self.picked containsObject:n]) [out addObject:p];
    }
    return out;
}


- (void)buildTabBar {
    UIView *bar = [[UIView alloc] init];
    bar.backgroundColor = UIColor.whiteColor;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:bar];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [bar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [bar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [bar.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
        [bar.heightAnchor constraintEqualToConstant:70],
    ]];

    NSArray *titles = @[@"✨ 清理", @"🕒 备份记录", @"🎚 设置", @"▦ 多应用"];
    NSMutableArray *btns = [NSMutableArray array];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b setTitleColor:cSub() forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:12];
        b.tag = i;
        [b addTarget:self action:@selector(tabTap:) forControlEvents:UIControlEventTouchUpInside];
        [bar addSubview:b];
        [btns addObject:b];
    }
    self.tabHome = btns[0];
    self.tabBackup = btns[1];

    [btns enumerateObjectsUsingBlock:^(UIButton *b, NSUInteger i, BOOL *stop) {
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [b.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor].active = YES;
        [b.widthAnchor constraintEqualToAnchor:bar.widthAnchor multiplier:1.0/4].active = YES;
        if (i == 0) {
            [b.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor].active = YES;
        } else {
            UIButton *prev = btns[i-1];
            [b.leadingAnchor constraintEqualToAnchor:prev.trailingAnchor].active = YES;
        }
    }];
}

- (void)tabTap:(UIButton *)b {
    if (b.tag < 2) { [self showPanel:b.tag]; }
    else if (b.tag == 2) { [self openSettings]; }
    else { [self placeholder:nil]; }
}

- (void)openSettings {
    [self setBusy:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *resp = helperCall(@{@"cmd": @"get-settings"});
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO];
            if (![resp[@"ok"] boolValue]) {
                [self toast:resp[@"msg"] ?: @"读取设置失败"];
                return;
            }
            SettingsVC *vc = [[SettingsVC alloc] initWithPool:resp[@"pool"] ?: @{}
                                                      settings:resp[@"settings"] ?: @{}];
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
            [self presentViewController:nav animated:YES completion:nil];
        });
    });
}

- (void)openParams {
    if (!self.profile.count && !self.sysInfo.count) { [self toast:@"参数还没取到，稍后再试"]; return; }
    ParamsVC *vc = [[ParamsVC alloc] initWithProfile:self.profile ?: @{} sys:self.sysInfo ?: @{}];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)openApps {
    AppsVC *vc = [[AppsVC alloc] init];
    __weak typeof(self) weakSelf = self;
    vc.onSelect = ^(NSDictionary *a) { [weakSelf refresh]; };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)showPanel:(NSInteger)idx {
    self.homePanel.hidden = (idx != 0);
    self.backupPanel.hidden = (idx != 1);
    self.homeScroll.hidden = (idx != 0);
    self.bkScroll.hidden = (idx != 1);
    ss_log([NSString stringWithFormat:@"showPanel %ld home=%d backup=%d table=%lu",
            (long)idx, self.homePanel.hidden, self.backupPanel.hidden,
            (unsigned long)self.table.numberOfSections]);
    UIColor *active = cBlue();
    [self.tabHome setTitleColor:(idx == 0 ? active : cSub()) forState:UIControlStateNormal];
    [self.tabBackup setTitleColor:(idx == 1 ? active : cSub()) forState:UIControlStateNormal];
}

#pragma mark - 数据 / 命令

- (void)applyButtonEnabled:(UIView *)v flag:(BOOL)flag {
    if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        b.enabled = flag;
        b.alpha = flag ? 1.0 : 0.5;
    }
    for (UIView *s in v.subviews) [self applyButtonEnabled:s flag:flag];
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    if (busy) [self.spinner startAnimating]; else [self.spinner stopAnimating];
    [self applyButtonEnabled:self.view flag:!busy];
}

- (void)refresh {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *cur = helperCall(@{@"cmd": @"current"});
        NSDictionary *list = helperCall(@{@"cmd": @"list"});
        NSUInteger pcount = [list[@"profiles"] count];
        ss_log([NSString stringWithFormat:@"refresh cur=%@ list=%@ profiles=%lu",
                cur ? @"y" : @"n", list ? @"y" : @"n", (unsigned long)pcount]);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.account = cur[@"account"] ?: @{};
            self.profile = cur[@"profile"] ?: @{};
            self.sysInfo = cur[@"sys"] ?: @{};
    self.targetInfo = cur[@"target"] ?: @{};
            self.backups = list[@"profiles"] ?: @[];
            self.activeName = list[@"active"] ?: cur[@"active"] ?: @"";
            [self updateHome];
            [self reloadTable];
        });
    });
}

// 备份列表：先按关键词过滤，再按时间排序（名称即时间戳，字典序可比）。
- (NSArray<NSDictionary *> *)visibleBackups {
    NSString *kw = [self.keyword stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *p in self.backups) {
        if (kw.length) {
            NSString *n = p[@"name"] ?: @"";
            NSString *m = p[@"masked"] ?: p[@"phone"] ?: @"";
            if ([n rangeOfString:kw].location == NSNotFound &&
                [m rangeOfString:kw].location == NSNotFound) continue;
        }
        [out addObject:p];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *x = a[@"name"] ?: @"", *y = b[@"name"] ?: @"";
        NSComparisonResult r = [x compare:y];
        return self.sortLatest ? (r == NSOrderedDescending ? NSOrderedAscending :
                                  (r == NSOrderedAscending ? NSOrderedDescending : NSOrderedSame)) : r;
    }];
    return out;
}

- (void)reloadTable {
    NSArray *vis = [self visibleBackups];
    [self.table reloadData];
    if (vis.count == 0) {
        UILabel *empty = [[UILabel alloc] initWithFrame:self.table.bounds];
        empty.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        empty.text = self.backups.count ? @"没有匹配的备份" : @"暂无备份记录\n隐私清理或登录新号后会自动留底";
        empty.textColor = cSub();
        empty.textAlignment = NSTextAlignmentCenter;
        empty.numberOfLines = 2;
        empty.font = [UIFont systemFontOfSize:14];
        self.table.backgroundView = empty;
    } else {
        self.table.backgroundView = nil;
    }
    if (self.editMode) [self syncEditBar];
}

// 首页卡片填充：设备 / 外网 IP / 归属地 / 定位 / 存储 / 内存。
- (void)updateHome {
    NSDictionary *prof = self.profile ?: @{};
    NSDictionary *sys = self.sysInfo ?: @{};
    UIDevice *dev = [UIDevice currentDevice];

    NSString *masked = self.account[@"masked"] ?: @"";
    NSString *phone = self.account[@"account"] ?: @"";
    NSString *envName = self.activeName.length ? self.activeName : @"全新环境";
    if (phone.length) {
        self.envLabel.text = [NSString stringWithFormat:@"%@ · %@", prettyName(envName), masked.length ? masked : phone];
    } else {
        self.envLabel.text = [NSString stringWithFormat:@"%@ · 未登录", prettyName(envName)];
    }

    NSString *ip = sys[@"ip"] ?: @"";
    NSString *isp = sys[@"isp"] ?: @"";
    if (ip.length) {
        self.ipLabel.text = isp.length ? [NSString stringWithFormat:@"IP %@ · %@", ip, isp]
                                       : [NSString stringWithFormat:@"IP %@", ip];
    } else {
        self.ipLabel.text = @"IP 获取中…（联网后自动刷新）";
    }

    NSMutableArray *addr = [NSMutableArray array];
    for (NSString *k in @[@"ipCountry", @"ipRegion", @"ipCity"]) {
        NSString *v = sys[k];
        if (v.length && ![addr containsObject:v]) [addr addObject:v];
    }
    self.addrLabel.text = addr.count ? [NSString stringWithFormat:@"归属地 %@", [addr componentsJoinedByString:@" "]]
                                     : @"归属地 —";

    NSString *loc = prof[@"locationName"] ?: @"";
    NSNumber *lat = prof[@"latitude"], *lon = prof[@"longitude"];
    if (loc.length) {
        self.locLabel.text = [NSString stringWithFormat:@"定位 %@（%.2f, %.2f）· 已伪装",
                              loc, [lat doubleValue], [lon doubleValue]];
    } else {
        self.locLabel.text = @"定位 未获取";
    }

    unsigned long long total = [sys[@"diskTotal"] unsignedLongLongValue];
    unsigned long long freeB = [sys[@"diskFree"] unsignedLongLongValue];
    if (total) {
        unsigned long long used = total > freeB ? total - freeB : 0;
        self.diskBar.progress = (float)((double)used / (double)total);
        self.diskPctLabel.text = [NSString stringWithFormat:@"%.0f%%", (double)used * 100.0 / (double)total];
        self.diskText.text = [NSString stringWithFormat:@"已用 %@ · 剩余 %@ · 共 %@",
                              fmtSize(used), fmtSize(freeB), fmtSize(total)];
    } else {
        self.diskText.text = @"存储信息读取失败";
    }

    unsigned long long mt = [sys[@"memTotal"] unsignedLongLongValue];
    unsigned long long mf = [sys[@"memFree"] unsignedLongLongValue];
    if (mt) {
        unsigned long long used = mt > mf ? mt - mf : 0;
        self.memBar.progress = (float)((double)used / (double)mt);
        self.memPctLabel.text = [NSString stringWithFormat:@"可用 %.2f / %.0f GB",
                                 (double)mf / 1073741824.0, (double)mt / 1073741824.0];
    } else {
        self.memPctLabel.text = @"—";
    }

    NSString *model = prof[@"productType"] ?: dev.model;
    NSString *osVer = prof[@"productVersion"] ?: dev.systemVersion;
    self.devModel.text = [NSString stringWithFormat:@"%@ · iOS %@", model ?: @"—", osVer ?: @"—"];
    NSString *tName = self.targetInfo[@"name"] ?: @"中国移动";
    NSString *tBundle = self.targetInfo[@"bundle"] ?: @"cn.10086.app";
    self.homeTarget.text = [NSString stringWithFormat:@"%@ · %@", tName, tBundle];
    if (![self.targetIconBundle isEqualToString:tBundle]) {
        self.targetIconBundle = tBundle;
        NSString *b64 = self.targetInfo[@"icon"];
        NSData *d = b64.length ? [[NSData alloc] initWithBase64EncodedString:b64
                                                                    options:NSDataBase64DecodingIgnoreUnknownCharacters] : nil;
        self.targetIcon = d.length ? [UIImage imageWithData:d] : nil;
        [self.table reloadData];   // 图标换了，列表行跟着换
    }
    self.targetIconView.image = self.targetIcon;
}

- (void)runCommand:(NSDictionary *)req {
    [self runCommand:req share:NO];
}

// 静默取数据：不弹提示，直接把结果交给回调（给「导入」二级页列包用）。
- (void)runCommand:(NSDictionary *)req then:(void (^)(NSDictionary *resp))then {
    [self setBusy:YES];
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *resp = helperCall(req);
        dispatch_async(dispatch_get_main_queue(), ^{
            [wself setBusy:NO];
            if (then) then(resp);
        });
    });
}

// share=YES：导出成功就把压缩包直接丢进系统分享面板（存到「文件」/隔空投送到另一台手机）。
- (void)runCommand:(NSDictionary *)req share:(BOOL)share {
    ss_log([NSString stringWithFormat:@"runCommand %@", req[@"cmd"]]);
    [self setBusy:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDate *t0 = [NSDate date];
        NSDictionary *resp = helperCall(req);
        ss_log([NSString stringWithFormat:@"runCommand done %@ cost=%.2fs ok=%@",
                req[@"cmd"] ?: @"?", -[t0 timeIntervalSinceNow], resp[@"ok"] ?: @"?"]);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO];
            NSString *msg = resp[@"msg"] ?: (resp[@"ok"] ? @"完成" : @"操作失败");
            [self refresh];
            NSString *path = [resp[@"path"] isKindOfClass:NSString.class] ? resp[@"path"] : @"";
            if (share && [resp[@"ok"] boolValue] && path.length) {
                NSURL *u = [NSURL fileURLWithPath:path];
                UIActivityViewController *av =
                    [[UIActivityViewController alloc] initWithActivityItems:@[u] applicationActivities:nil];
                av.popoverPresentationController.sourceView = self.view;
                av.popoverPresentationController.sourceRect =
                    CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height - 90, 1, 1);
                [self presentViewController:av animated:YES completion:nil];
                return;
            }
            [self toast:msg];
        });
    });
}

- (void)toast:(NSString *)msg {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"提示" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)doReset {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"隐私清理" message:@"将先把当前环境留存为一条备份记录，再清空当前应用会话、还原为全新未登录环境，确认继续？" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"清理" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull act) {
        [self runCommand:@{@"cmd": @"reset"}];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)placeholder:(UIButton *)b {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"提示" message:@"该功能待接入" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[self visibleBackups].count;
}

// 小图标 + 名称 + 副标题（运营商/号码 + 时间），贴合参考产品的卡片行。
- (UIImage *)badgeImageWithText:(NSString *)t {
    CGSize s = CGSizeMake(26, 26);
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:s];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 26, 26) cornerRadius:7];
        [cOrange() setFill];
        [p fill];
        NSDictionary *attr = @{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightBold],
                               NSForegroundColorAttributeName: UIColor.whiteColor};
        CGSize ts = [t sizeWithAttributes:attr];
        [t drawAtPoint:CGPointMake((26 - ts.width) / 2, (26 - ts.height) / 2) withAttributes:attr];
    }];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    NSArray *vis = [self visibleBackups];
    if (indexPath.row >= (NSInteger)vis.count) return cell;
    NSDictionary *p = vis[indexPath.row];
    cell.backgroundColor = UIColor.whiteColor;
    cell.contentView.backgroundColor = UIColor.whiteColor;
    // 有目标应用真实图标就用它，没有才退回橙色字牌（26pt 小图标，别撑满整行）
    NSString *tName = p[@"app"] ?: self.targetInfo[@"name"] ?: @"中国移动";
    UIImage *ico = self.targetIcon ?: [self badgeImageWithText:[tName substringToIndex:1]];
    cell.imageView.image = [self scaled:ico size:26];
    cell.imageView.layer.cornerRadius = 7;
    cell.imageView.clipsToBounds = YES;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    NSString *name = p[@"name"] ?: @"";
    // 副标题只有两段：号码（取不到就写「未登录」）· 目标应用名
    NSString *phone = p[@"masked"] ?: p[@"phone"] ?: @"";
    if (!phone.length) phone = @"未登录";
    BOOL isActive = [name isEqualToString:self.activeName];
    BOOL picked = [self.picked containsObject:name];
    cell.textLabel.text = prettyName(name);
    cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    cell.textLabel.textColor = (isActive || (self.editMode && picked)) ? cBlue() : cText();
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@%@", phone, tName,
                                 isActive ? @" · 当前使用" : @""];
    cell.detailTextLabel.textColor = cSub();
    cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
    if (self.editMode) {                        // 编辑态：圆圈勾，当前使用那条不给勾
        if (isActive) {
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.textLabel.textColor = cSub();
        } else {
            cell.accessoryType = picked ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        }
    } else {
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    cell.tintColor = cBlue();
    cell.separatorInset = UIEdgeInsetsMake(0, 52, 0, 14);
    return cell;
}

// 缩到指定方形尺寸，避免系统按原始像素放大
- (UIImage *)scaled:(UIImage *)img size:(CGFloat)side {
    if (!img) return nil;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:CGRectMake(0, 0, side, side)];
    }];
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return 52;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *vis = [self visibleBackups];
    if (indexPath.row >= (NSInteger)vis.count) return nil;
    NSDictionary *p = vis[indexPath.row];
    NSString *name = p[@"name"] ?: @"";
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                     title:@"删除"
                                                                   handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        [self runCommand:@{@"cmd": @"delete", @"name": name}];
        done(YES);
    }];
    UIContextualAction *exp = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                     title:@"导出包"
                                                                   handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
        [self runCommand:@{@"cmd": @"export", @"name": name}];
        done(YES);
    }];
    exp.backgroundColor = cBlue();
    return [UISwipeActionsConfiguration configurationWithActions:@[del, exp]];
}


- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return YES;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    NSArray *vis = [self visibleBackups];
    if (indexPath.row >= (NSInteger)vis.count) return;
    NSDictionary *p = vis[indexPath.row];
    NSString *name = p[@"name"] ?: @"";
    // 编辑态：点一下勾选 / 取消，不发命令；当前使用那条不参与
    if (self.editMode) {
        if ([name isEqualToString:self.activeName]) { [self toast:@"当前使用中的环境不能删"]; return; }
        if ([self.picked containsObject:name]) [self.picked removeObject:name];
        else [self.picked addObject:name];
        [self syncEditBar];
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    NSString *phone = p[@"masked"] ?: p[@"phone"] ?: @"";
    if (!phone.length) phone = @"未登录";
    NSString *app = p[@"app"] ?: self.targetInfo[@"name"] ?: @"中国移动";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"还原备份"
                                                             message:[NSString stringWithFormat:@"切换到 %@（%@ · %@）？", name, phone, app]
                                                      preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"还原" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull act) {
        [self runCommand:@{@"cmd": @"restore", @"name": name}];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        NSArray *vis = [self visibleBackups];
        if (indexPath.row >= (NSInteger)vis.count) return;
        NSDictionary *p = vis[indexPath.row];
        [self runCommand:@{@"cmd": @"delete", @"name": p[@"name"] ?: @""}];
    }
}

@end

#pragma mark - 导出 / 导入二级页（先看清路径和内容，再确认）

@implementation TransferVC {
    UITableView *_table;
    UILabel *_pathLabel;
    UIButton *_confirm;
}

- (void)closeSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (instancetype)initWithMode:(NSInteger)mode items:(NSArray *)items dir:(NSString *)dir {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _mode = mode;
        _items = items ?: @[];
        _dir = dir ?: @"/var/mobile/Media/AKUNBackup";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = cBg();
    self.title = (self.mode == 0 ? @"导出备份" : @"导入备份");
    // 现在是模态弹出，必须有返回入口
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(closeSelf)];
    self.navigationController.navigationBar.tintColor = cBlue();

    UILabel *tip = label((self.mode == 0 ? @"进来就是全勾，点一行可以取消；只导勾上的。"
                                         : @"把 zip 放进下面这个目录，点一个包，再确认导入。"),
                         13, cSub(), UIFontWeightRegular);
    tip.numberOfLines = 0;
    tip.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:tip];

    _pathLabel = label([NSString stringWithFormat:@"路径 %@", self.dir ?: @"/var/mobile/Media/AKUNBackup/"],
                       12, cBlue(), UIFontWeightMedium);
    _pathLabel.numberOfLines = 0;
    _pathLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_pathLabel];

    _table = [[UITableView alloc] init];
    _table.backgroundColor = UIColor.whiteColor;
    _table.layer.cornerRadius = 12;
    _table.rowHeight = 52;
    _table.dataSource = self;
    _table.delegate = self;
    _table.separatorInset = UIEdgeInsetsMake(0, 16, 0, 16);
    _table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_table];

    _confirm = [UIButton buttonWithType:UIButtonTypeSystem];
    [_confirm setTitle:(self.mode == 0 ? @"确认导出" : @"确认导入") forState:UIControlStateNormal];
    [_confirm setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _confirm.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _confirm.backgroundColor = cBlue();
    _confirm.layer.cornerRadius = 12;
    _confirm.translatesAutoresizingMaskIntoConstraints = NO;
    [_confirm addTarget:self action:@selector(confirmTap) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_confirm];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [tip.topAnchor constraintEqualToAnchor:g.topAnchor constant:14],
        [tip.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [tip.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],

        [_pathLabel.topAnchor constraintEqualToAnchor:tip.bottomAnchor constant:6],
        [_pathLabel.leadingAnchor constraintEqualToAnchor:tip.leadingAnchor],
        [_pathLabel.trailingAnchor constraintEqualToAnchor:tip.trailingAnchor],

        [_table.topAnchor constraintEqualToAnchor:_pathLabel.bottomAnchor constant:12],
        [_table.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:14],
        [_table.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-14],
        [_table.bottomAnchor constraintEqualToAnchor:_confirm.topAnchor constant:-12],

        [_confirm.leadingAnchor constraintEqualToAnchor:_table.leadingAnchor],
        [_confirm.trailingAnchor constraintEqualToAnchor:_table.trailingAnchor],
        [_confirm.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-16],
        [_confirm.heightAnchor constraintEqualToConstant:46],
    ]];

    if (self.mode == 1 && self.items.count) [self pickFirst];
    if (self.mode == 0) {
        self.checked = [NSMutableSet set];
        for (NSDictionary *it in self.items) if (it[@"name"]) [self.checked addObject:it[@"name"]];
        [self syncConfirm];
    }
}

// 导出按钮上的条数跟着勾选变；一条没勾就变灰点不动
- (void)syncConfirm {
    if (self.mode != 0) {
        [_confirm setTitle:(self.items.count ? @"确认导入" : @"目录里没有 zip") forState:UIControlStateNormal];
        _confirm.enabled = (self.items.count > 0);
        _confirm.alpha = _confirm.enabled ? 1.0 : 0.5;
        return;
    }
    NSUInteger n = self.checked.count;
    if (n == 0) {
        [_confirm setTitle:@"未选择备份" forState:UIControlStateNormal];
        _confirm.backgroundColor = [UIColor colorWithWhite:0.78 alpha:1];
        _confirm.enabled = NO;
        _confirm.alpha = 1.0;
    } else {
        [_confirm setTitle:[NSString stringWithFormat:@"确认导出（%lu 条 · 一个 zip）", (unsigned long)n]
                  forState:UIControlStateNormal];
        _confirm.backgroundColor = cBlue();
        _confirm.enabled = YES;
        _confirm.alpha = 1.0;
    }
}

- (void)pickFirst {
    self.pickedPath = self.items.firstObject[@"path"];
    [_table reloadData];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return (NSInteger)self.items.count; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"t"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"t"];
    NSDictionary *it = self.items[ip.row];
    cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    cell.textLabel.textColor = cText();
    cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
    cell.detailTextLabel.textColor = cSub();
    cell.tintColor = cBlue();
    if (self.mode == 0) {
        cell.textLabel.text = it[@"label"] ?: it[@"name"];         // 导出：备份名（完整时间戳）
        cell.detailTextLabel.text = it[@"sub"] ?: @"";
        BOOL sel = [self.checked containsObject:it[@"name"]];
        cell.accessoryType = sel ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        cell.textLabel.textColor = sel ? cBlue() : cText();
    } else {
        cell.textLabel.text = it[@"name"];                        // 导入：目录里的 zip
        long long sz = [it[@"size"] longLongValue];
        cell.detailTextLabel.text = [NSByteCountFormatter stringFromByteCount:sz
                                                                  countStyle:NSByteCountFormatterCountStyleFile];
        BOOL sel = [it[@"path"] isEqualToString:self.pickedPath];
        cell.accessoryType = sel ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *it = self.items[ip.row];
    if (self.mode == 0) {                       // 导出：点一下就在勾/不勾之间切
        NSString *n = it[@"name"];
        if (!n.length) return;
        if ([self.checked containsObject:n]) [self.checked removeObject:n];
        else [self.checked addObject:n];
        [self syncConfirm];
        [tv reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
        return;
    }
    self.pickedPath = it[@"path"];
    [tv reloadData];
}

- (void)confirmTap {
    NSDictionary *req = nil;
    if (self.mode == 0) {
        NSMutableArray *names = [NSMutableArray array];
        for (NSDictionary *it in self.items)
            if (it[@"name"] && [self.checked containsObject:it[@"name"]]) [names addObject:it[@"name"]];
        if (!names.count) { [self alert:@"先勾要导出的备份"]; return; }
        req = @{@"cmd": @"export", @"names": names};
    } else {
        if (!self.pickedPath.length) { [self alert:@"先点一个包"]; return; }
        req = @{@"cmd": @"import", @"file": self.pickedPath};
    }
    _confirm.enabled = NO;
    __weak typeof(self) wself = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *r = helperCall(req);
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = wself;
            if (!s) return;
            s->_confirm.enabled = YES;
            if (s.onDone) s.onDone();
            if (s.mode == 0) [s syncConfirm];
            NSString *msg = r[@"msg"] ?: (r[@"ok"] ? @"完成" : @"失败");
            UIAlertController *a = [UIAlertController alertControllerWithTitle:(r[@"ok"] ? @"完成" : @"失败")
                                                                      message:msg
                                                               preferredStyle:UIAlertControllerStyleAlert];
            [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *x) {
                // 导出留在本页（可以接着再导一个）；导入成功就回到备份列表
                if ([r[@"ok"] boolValue] && s.mode == 1) [s.navigationController popViewControllerAnimated:YES];
            }]];
            [s presentViewController:a animated:YES completion:nil];
        });
    });
}

- (void)alert:(NSString *)m {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"提示" message:m
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

#pragma mark - 随机参数设置页（一级：分组入口）

@implementation SettingsVC

- (NSArray *)itemsFrom:(NSArray *)raw kind:(NSString *)kind {
    NSMutableArray *out = [NSMutableArray array];
    for (id o in raw) {
        if ([kind isEqualToString:@"device"]) {
            NSDictionary *d = [o isKindOfClass:NSDictionary.class] ? o : @{};
            NSString *pt = d[@"pt"] ?: @"";
            NSString *nm = d[@"name"] ?: @"";
            [out addObject:@{@"v": pt, @"t": nm, @"s": pt}];
        } else if ([kind isEqualToString:@"ver"]) {
            NSString *s = [o description] ?: @"";
            [out addObject:@{@"v": s, @"t": s, @"s": @"iOS"}];
        } else if ([kind isEqualToString:@"disk"]) {
            NSString *s = [o description] ?: @"";
            [out addObject:@{@"v": s, @"t": [s stringByAppendingString:@"GB"], @"s": @""}];
        } else {
            NSString *s = [o description] ?: @"";
            [out addObject:@{@"v": s, @"t": s, @"s": @""}];
        }
    }
    return out;
}

- (NSComparisonResult)compareVersion:(NSString *)x other:(NSString *)y {
    NSArray *ax = [x componentsSeparatedByString:@"."];
    NSArray *ay = [y componentsSeparatedByString:@"."];
    NSUInteger n = MAX(ax.count, ay.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSInteger vx = i < ax.count ? [ax[i] integerValue] : 0;
        NSInteger vy = i < ay.count ? [ay[i] integerValue] : 0;
        if (vx != vy) return vx < vy ? NSOrderedAscending : NSOrderedDescending;
    }
    return NSOrderedSame;
}

- (instancetype)initWithPool:(NSDictionary *)pool settings:(NSDictionary *)settings {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"随机参数规则";
        // 版本按新→旧、容量按小→大，和系统设置里的原生清单一致。
        NSMutableArray *vers = [[self itemsFrom:pool[@"versions"] ?: @[] kind:@"ver"] mutableCopy];
        [vers sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [self compareVersion:b[@"v"] other:a[@"v"]];
        }];
        NSMutableArray *disks = [[self itemsFrom:pool[@"disks"] ?: @[] kind:@"disk"] mutableCopy];
        [disks sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"v"] integerValue] < [b[@"v"] integerValue] ? NSOrderedAscending : NSOrderedDescending;
        }];
        self.groups = [@[
            @{@"key": @"devices",  @"title": @"机型",     @"hint": @"机型、主板代号与屏幕参数整套跟随", @"items": [self itemsFrom:pool[@"devices"] ?: @[] kind:@"device"]},
            @{@"key": @"versions", @"title": @"系统版本", @"hint": @"含真实 build 号，与机型能力互相校验", @"items": vers},
            @{@"key": @"carriers", @"title": @"运营商",   @"hint": @"MCC/MNC 与网络制式匹配", @"items": [self itemsFrom:pool[@"carriers"] ?: @[] kind:@"text"]},
            @{@"key": @"radios",   @"title": @"网络制式", @"hint": @"2G / 3G / 4G / 5G / Wi-Fi", @"items": [self itemsFrom:pool[@"radios"] ?: @[] kind:@"text"]},
            @{@"key": @"cities",   @"title": @"定位地区", @"hint": @"城市与经纬度成对随机", @"items": [self itemsFrom:pool[@"cities"] ?: @[] kind:@"text"]},
            @{@"key": @"disks",    @"title": @"存储容量", @"hint": @"总容量与可用容量一起给", @"items": disks},
        ] mutableCopy];
        self.sel = [NSMutableDictionary dictionary];
        for (NSDictionary *g in self.groups) {
            NSMutableSet *set = [NSMutableSet set];
            id saved = settings[g[@"key"]];
            if ([saved isKindOfClass:NSArray.class]) {
                for (id v in saved) [set addObject:[v description]];
            }
            self.sel[g[@"key"]] = set;
        }
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone
                                            target:self action:@selector(closeSelf)];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = cBg();
    self.tableView.rowHeight = 48;
    self.navigationController.navigationBar.tintColor = cBlue();
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return (NSInteger)self.groups.count;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return 1;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    return self.groups[section][@"hint"];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"entry";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:cid];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:15];
        cell.detailTextLabel.textColor = cSub();
    }
    NSDictionary *g = self.groups[ip.section];
    NSSet *set = self.sel[g[@"key"]];
    NSUInteger total = [g[@"items"] count];
    cell.textLabel.text = g[@"title"];
    cell.detailTextLabel.text = set.count == 0
        ? [NSString stringWithFormat:@"全池 %lu", (unsigned long)total]
        : [NSString stringWithFormat:@"已选 %lu / %lu", (unsigned long)set.count, (unsigned long)total];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    PoolVC *vc = [[PoolVC alloc] initWithGroup:self.groups[ip.section] owner:self];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)closeSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// 每次勾选即时落盘，不做“记得点保存”的二次操作。
- (void)persist {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSDictionary *g in self.groups) {
        out[g[@"key"]] = [self.sel[g[@"key"]] allObjects];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *resp = helperCall(@{@"cmd": @"save-settings", @"settings": out});
        ss_log([NSString stringWithFormat:@"settings autosave ok=%@ %@",
                resp[@"ok"] ?: @"?", resp[@"msg"] ?: @""]);
    });
}

@end

#pragma mark - 二级：单项勾选列表

@implementation PoolVC

- (instancetype)initWithGroup:(NSDictionary *)g owner:(SettingsVC *)owner {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.group = g;
        self.owner = owner;
        self.title = g[@"title"];
        UIBarButtonItem *all = [[UIBarButtonItem alloc] initWithTitle:@"全选"
            style:UIBarButtonItemStylePlain target:self action:@selector(selectAll)];
        UIBarButtonItem *clr = [[UIBarButtonItem alloc] initWithTitle:@"清除"
            style:UIBarButtonItemStylePlain target:self action:@selector(clearAll)];
        all.tintColor = cBlue();
        clr.tintColor = cBlue();
        self.navigationItem.rightBarButtonItems = @[clr, all];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = cBg();
    self.tableView.rowHeight = 48;
    self.navigationController.navigationBar.tintColor = cBlue();
}

- (NSArray *)items { return self.group[@"items"]; }
- (NSMutableSet *)set { return self.owner.sel[self.group[@"key"]]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return (NSInteger)[self items].count; }

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    return @"清空该项时，随机画像会回落到本机真实参数。";
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *cid = @"opt";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = cSub();
    }
    NSDictionary *it = [self items][ip.row];
    cell.textLabel.text = it[@"t"];
    NSString *sub = it[@"s"];
    cell.detailTextLabel.text = sub.length ? sub : nil;
    cell.accessoryType = [[self set] containsObject:it[@"v"]]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.tintColor = cBlue();
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *it = [self items][ip.row];
    NSMutableSet *s = [self set];
    if ([s containsObject:it[@"v"]]) [s removeObject:it[@"v"]];
    else [s addObject:it[@"v"]];
    [tv reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
    [self.owner persist];
}

- (void)selectAll {
    NSMutableSet *s = [self set];
    for (NSDictionary *it in [self items]) [s addObject:it[@"v"]];
    [self.tableView reloadData];
    [self.owner persist];
}

- (void)clearAll {
    [[self set] removeAllObjects];
    [self.tableView reloadData];
    [self.owner persist];
}

@end

#pragma mark - 目标应用选择页（单选，点击只切换勾选）

@implementation AppsVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择目标应用";
    self.view.backgroundColor = cBg();
    self.tableView.backgroundColor = cBg();
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    self.tableView.rowHeight = 52;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone
                                        target:self action:@selector(closeSelf)];

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 96)];
    self.search = [[UITextField alloc] initWithFrame:CGRectMake(14, 8, self.view.bounds.size.width - 28, 38)];
    self.search.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.search.placeholder = @"搜索应用名称或 Bundle ID";
    self.search.font = [UIFont systemFontOfSize:14];
    self.search.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1];
    self.search.layer.cornerRadius = 10;
    self.search.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    self.search.leftViewMode = UITextFieldViewModeAlways;
    self.search.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.search.delegate = self;
    [self.search addTarget:self action:@selector(searchChanged:) forControlEvents:UIControlEventEditingChanged];
    [header addSubview:self.search];

    self.countLabel = [[UILabel alloc] initWithFrame:CGRectMake(18, 54, 240, 20)];
    self.countLabel.font = [UIFont systemFontOfSize:12];
    self.countLabel.textColor = cSub();
    [header addSubview:self.countLabel];
    self.tableView.tableHeaderView = header;

    [self loadApps];
}

- (void)closeSelf { [self dismissViewControllerAnimated:YES completion:nil]; }

- (UIImage *)scaled:(UIImage *)img size:(CGFloat)side {
    if (!img) return nil;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:CGRectMake(0, 0, side, side)];
    }];
}

- (void)loadApps {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *r = helperCall(@{@"cmd": @"apps"});
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![r[@"ok"] boolValue]) { self.countLabel.text = r[@"msg"] ?: @"读取应用列表失败"; return; }
            self.apps = r[@"apps"] ?: @[];
            NSDictionary *t = [r[@"target"] isKindOfClass:NSDictionary.class] ? r[@"target"] : nil;
            self.targetBundle = t[@"bundle"] ?: @"cn.10086.app";
            [self reloadList];
        });
    });
}

- (NSArray *)visible {
    NSString *kw = [self.search.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!kw.length) return self.apps ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *a in self.apps) {
        NSString *n = a[@"name"] ?: @"", *b = a[@"bundle"] ?: @"";
        if ([n rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [b rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) [out addObject:a];
    }
    return out;
}

- (void)reloadList {
    self.countLabel.text = [NSString stringWithFormat:@"用户应用 %lu 个 · 点击即切换，不拉起 App",
                            (unsigned long)[self visible].count];
    [self.tableView reloadData];
}

- (void)searchChanged:(UITextField *)f { [self reloadList]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return (NSInteger)[self visible].count; }

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    return [self visible].count ? @"用户应用" : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"app"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"app"];
    NSDictionary *a = [self visible][ip.row];
    cell.textLabel.text = ((NSString *)a[@"name"]).length ? a[@"name"] : a[@"bundle"];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    NSString *ver = a[@"version"] ?: @"";
    cell.detailTextLabel.text = ver.length ? [NSString stringWithFormat:@"%@ · %@", a[@"bundle"], ver]
                                           : (a[@"bundle"] ?: @"");
    cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
    cell.detailTextLabel.textColor = cSub();
    NSData *iconData = [[NSData alloc] initWithBase64EncodedString:a[@"icon"] ?: @""
                                                          options:NSDataBase64DecodingIgnoreUnknownCharacters];
    cell.imageView.image = iconData.length ? [self scaled:[UIImage imageWithData:iconData] size:26] : nil;
    cell.imageView.layer.cornerRadius = 7;
    cell.imageView.clipsToBounds = YES;
    BOOL sel = [a[@"bundle"] isEqualToString:self.targetBundle];
    cell.accessoryType = sel ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.tintColor = cBlue();
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *a = [self visible][ip.row];
    self.targetBundle = a[@"bundle"] ?: @"";
    [tv reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        helperCall(@{@"cmd": @"set-target", @"bundle": a[@"bundle"] ?: @"",
                     @"exec": a[@"exec"] ?: @"", @"name": a[@"name"] ?: @""});
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onSelect) self.onSelect(a);
        });
    });
}

@end

#pragma mark - 设备参数页（对照 Make 的字段表，一条条显示）

@implementation ParamsVC

static NSString *pvStr(id v) {
    if (!v) return @"—";
    if ([v isKindOfClass:NSNumber.class]) {
        double d = [v doubleValue];
        if (d == (double)(long long)d) return [NSString stringWithFormat:@"%lld", (long long)d];
        return [NSString stringWithFormat:@"%.6f", d];
    }
    NSString *s = [v description];
    return s.length ? s : @"—";
}

static NSString *pvGB(unsigned long long b) {
    if (!b) return @"—";
    return [NSString stringWithFormat:@"%.2f GB", b / 1073741824.0];
}

- (instancetype)initWithProfile:(NSDictionary *)prof sys:(NSDictionary *)sys {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        NSMutableArray *secs = [NSMutableArray array];
        void (^add)(NSString *, NSArray *) = ^(NSString *t, NSArray *rows) {
            if (rows.count) [secs addObject:@{@"title": t, @"rows": rows}];
        };

        add(@"设备", @[
            @[@"机型", pvStr(prof[@"model"])],
            @[@"产品类型", pvStr(prof[@"productType"])],
            @[@"硬件型号", pvStr(prof[@"productType"])],
            @[@"主板型号", pvStr(prof[@"deviceBoard"])],
            @[@"设备名称", pvStr(prof[@"deviceName"])],
            @[@"设备颜色", pvStr(prof[@"deviceColor"])],
            @[@"设备序列号", pvStr(prof[@"deviceSerial"])],
            @[@"设备标识", pvStr(prof[@"udid"])],
            @[@"认证方式", pvStr(prof[@"certMethod"])],
            @[@"屏幕分辨率", pvStr(prof[@"screen"])],
            @[@"屏幕 PPI", pvStr(prof[@"screenPPI"])],
            @[@"屏幕尺寸", [NSString stringWithFormat:@"%@ 英寸", pvStr(prof[@"screenSize"])]],
            @[@"后置摄像头", pvStr(prof[@"cameraRear"])],
            @[@"前置摄像头", pvStr(prof[@"cameraFront"])],
            @[@"视频拍摄", pvStr(prof[@"videoRecording"])],
        ]);

        add(@"系统", @[
            @[@"系统版本", pvStr(prof[@"productVersion"])],
            @[@"系统构建号", pvStr(prof[@"buildNumber"])],
            @[@"时区", pvStr(prof[@"timezone"])],
            @[@"语言", pvStr(prof[@"language"])],
            @[@"地区标识", pvStr(prof[@"localeIdentifier"])],
            @[@"地区代码", pvStr(prof[@"regionCode"])],
            @[@"运行时间", [NSString stringWithFormat:@"%@ 秒", pvStr(prof[@"uptime"])]],
            @[@"启动时间戳", pvStr(prof[@"bootTime"])],
            @[@"亮度", pvStr(prof[@"brightness"])],
            @[@"音量", pvStr(prof[@"volume"])],
            @[@"电量", pvStr(prof[@"batteryLevel"])],
            @[@"电池容量", [NSString stringWithFormat:@"%@ mAh", pvStr(prof[@"batteryCapacity"])]],
            @[@"充电状态", pvStr(prof[@"batteryState"])],
        ]);

        add(@"芯片 / 内存", @[
            @[@"CPU 型号", pvStr(prof[@"cpuModel"])],
            @[@"CPU 核心数", pvStr(prof[@"cpuCores"])],
            @[@"CPU 频率", [NSString stringWithFormat:@"%@ GHz", pvStr(prof[@"cpuFreq"])]],
            @[@"GPU 型号", pvStr(prof[@"gpuModel"])],
            @[@"GPU 核心数", pvStr(prof[@"gpuCores"])],
            @[@"运行内存", [NSString stringWithFormat:@"%@ GB", pvStr(prof[@"memoryGB"])]],
            @[@"内存字节", pvGB([sys[@"memTotal"] unsignedLongLongValue])],
            @[@"可用内存", pvGB([sys[@"memFree"] unsignedLongLongValue])],
        ]);

        add(@"标识", @[
            @[@"广告标识", pvStr(prof[@"idfa"])],
            @[@"厂商标识", pvStr(prof[@"idfv"])],
            @[@"设备令牌", pvStr(prof[@"deviceToken"])],
            @[@"钥匙串标识", pvStr(prof[@"keychainId"])],
            @[@"沙盒标记", pvStr(prof[@"sandboxId"])],
            @[@"WY CAID", pvStr(prof[@"wyCaid"])],
            @[@"CAID 磁盘扰动", pvStr(prof[@"caidDisk"])],
            @[@"CAID 内存扰动", pvStr(prof[@"caidMem"])],
            @[@"CAID 启动时间", pvStr(prof[@"caidBoot"])],
            @[@"CAID 初始化时间", pvStr(prof[@"caidInit"])],
            @[@"CAID 系统文件时间", pvStr(prof[@"caidSysFile"])],
            @[@"浏览器标识", pvStr(prof[@"browserUA"])],
        ]);

        add(@"网络 / 定位", @[
            @[@"外网 IP", pvStr(sys[@"ip"])],
            @[@"IP 归属地", [NSString stringWithFormat:@"%@ %@ %@",
                           pvStr(sys[@"ipCountry"]), pvStr(sys[@"ipRegion"]), pvStr(sys[@"ipCity"])]],
            @[@"运营商", pvStr(prof[@"carrier"])],
            @[@"运营商 MCC", pvStr(prof[@"carrierMCC"])],
            @[@"运营商 MNC", pvStr(prof[@"carrierMNC"])],
            @[@"网络类型", pvStr(prof[@"radio"])],
            @[@"Wi-Fi 名称", pvStr(prof[@"ssid"])],
            @[@"Wi-Fi 地址", pvStr(prof[@"wifiAddress"])],
            @[@"路由器地址", pvStr(prof[@"routerAddress"] ?: prof[@"bssid"])],
            @[@"Wi-Fi RSSI", pvStr(prof[@"wifiRSSI"])],
            @[@"蜂窝 RSSI", pvStr(prof[@"cellRSSI"])],
            @[@"蜂窝信号格数", pvStr(prof[@"cellBars"])],
            @[@"定位（伪装）", [NSString stringWithFormat:@"%@  %.4f, %.4f",
                            pvStr(prof[@"locationName"]),
                            [prof[@"latitude"] doubleValue], [prof[@"longitude"] doubleValue]]],
            @[@"蓝牙地址", pvStr(prof[@"blueAddress"])],
            @[@"蓝牙名称", pvStr(prof[@"bluetoothName"])],
        ]);

        add(@"SIM", @[
            @[@"手机号码", pvStr(prof[@"phone"] ?: @"" )],
            @[@"SIM 卡数量", pvStr(prof[@"simCount"])],
            @[@"SIM 卡模式", pvStr(prof[@"simMode"])],
            @[@"SIM 卡显示", pvStr(prof[@"simDisplay"])],
            @[@"主卡槽位", pvStr(prof[@"simSlot"])],
        ]);

        add(@"存储", @[
            @[@"存储容量", [NSString stringWithFormat:@"%@ GB", pvStr(prof[@"diskGB"])]],
            @[@"存储总容量", pvGB([sys[@"diskTotal"] unsignedLongLongValue])],
            @[@"可用存储", pvGB([sys[@"diskFree"] unsignedLongLongValue])],
        ]);
        self.sections = secs;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"设备参数";
    self.view.backgroundColor = cBg();
    self.tableView.backgroundColor = cBg();
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return (NSInteger)self.sections.count; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    NSDictionary *sec = self.sections[s];
    return (NSInteger)[(NSArray *)sec[@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    NSDictionary *sec = self.sections[s];
    return sec[@"title"] ?: @"";
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"p"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"p"];
    NSDictionary *sec = self.sections[ip.section];
    NSArray *rows = (NSArray *)sec[@"rows"];
    NSArray *row = rows[ip.row];
    c.textLabel.text = row[0];
    c.textLabel.font = [UIFont systemFontOfSize:14];
    c.detailTextLabel.text = row[1];
    c.detailTextLabel.font = [UIFont systemFontOfSize:12];
    c.detailTextLabel.textColor = cSub();
    c.detailTextLabel.adjustsFontSizeToFitWidth = YES;
    c.detailTextLabel.minimumScaleFactor = 0.7;
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    return c;
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[RootVC alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
