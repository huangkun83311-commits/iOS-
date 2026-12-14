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

static NSString * const kSockPath = @"/var/mobile/Switcher/helper.sock";

static void ss_log(NSString *line);
static NSUInteger countSub(UIView *v);

@class SettingsVC;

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

@interface RootVC : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UIScrollView *scroll;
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
@property (nonatomic, strong) UIButton *tabHome, *tabBackup;
@end

@implementation RootVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = cBg();
    [self buildLayout];
    [self refresh];
    // 常驻轮询调试请求通道：不用重启壳，SSH 写个文件就能触发命令并拿到耗时。
    [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(autoRunTick)
                                   userInfo:nil repeats:YES];
}

- (void)autoRunTick {
    [self autoRunIfRequested];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    NSString *masked = self.account[@"masked"] ?: self.account[@"account"] ?: @"—";
    ss_log([NSString stringWithFormat:@"viewDidAppear bounds=%@ subviews=%lu target=%@ backups=%lu",
           NSStringFromCGRect(self.view.bounds),
           (unsigned long)countSub(self.view), masked,
           (unsigned long)self.backups.count]);
    [self autoOpenSettingsIfRequested];
    [self autoRunIfRequested];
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

// 调试用：Documents/open_settings 存在时，启动后自动进设置页（便于 SSH 远程验证界面）。
- (void)autoOpenSettingsIfRequested {
    NSString *doc = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *flag = [doc stringByAppendingPathComponent:@"open_settings"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:flag]) return;
    [fm removeItemAtPath:flag error:nil];
    ss_log(@"autoOpenSettings triggered");
    [self openSettings];
}

- (void)buildLayout {
    self.scroll = [[UIScrollView alloc] init];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.showsVerticalScrollIndicator = YES;
    [self.view addSubview:self.scroll];

    self.homePanel = [self buildHome];
    [self.scroll addSubview:self.homePanel];

    self.backupPanel = [self buildBackup];
    [self.scroll addSubview:self.backupPanel];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.topAnchor constraintEqualToAnchor:g.topAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-84],
        [self.scroll.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
    ]];

    NSArray *panels = @[self.homePanel, self.backupPanel];
    for (UIView *p in panels) {
        [p.leadingAnchor constraintEqualToAnchor:self.scroll.leadingAnchor constant:14].active = YES;
        [p.trailingAnchor constraintEqualToAnchor:self.scroll.trailingAnchor constant:-14].active = YES;
        [p.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor constant:-28].active = YES;
        [p.topAnchor constraintEqualToAnchor:self.scroll.topAnchor constant:12].active = YES;
        [p.bottomAnchor constraintEqualToAnchor:self.scroll.bottomAnchor constant:-12].active = YES;
    }

    [self buildTabBar];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.spinner.hidesWhenStopped = YES;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.spinner];
    [self.spinner.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor].active = YES;
    [self.spinner.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor].active = YES;

    [self showPanel:0];
}

- (UIView *)buildHome {
    UIView *panel = [[UIView alloc] init];
    panel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *title = label(@"支持与授权", 20, cText(), UIFontWeightBold);
    [panel addSubview:title];
    UIButton *mode = [UIButton buttonWithType:UIButtonTypeSystem];
    [mode setTitle:@"增强模式 ▾" forState:UIControlStateNormal];
    [mode setTitleColor:cOrange() forState:UIControlStateNormal];
    mode.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    mode.layer.borderWidth = 1;
    mode.layer.borderColor = cOrange().CGColor;
    mode.layer.cornerRadius = 12;
    mode.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:mode];

    UIView *ann = cardView();
    ann.backgroundColor = [UIColor colorWithRed:0.918 green:0.953 blue:1.0 alpha:1];
    UILabel *annText = label(@"公告 · 遇到应用适配问题请联系代理", 14, cBlue(), UIFontWeightRegular);
    [ann addSubview:annText];
    [panel addSubview:ann];

    UIView *dev = cardView();
    UILabel *devTitle = label(@"设备信息", 16, cText(), UIFontWeightSemibold);
    self.devModel = label(@"—", 14, cText(), UIFontWeightRegular);
    self.devOs = label(@"—", 14, cText(), UIFontWeightRegular);
    [dev addSubview:devTitle];
    [dev addSubview:self.devModel];
    [dev addSubview:self.devOs];
    [panel addSubview:dev];

    UIView *target = cardView();
    UILabel *tTitle = label(@"目标应用", 16, cText(), UIFontWeightSemibold);
    self.homeTarget = label(@"—", 13, cSub(), UIFontWeightRegular);
    [target addSubview:tTitle];
    [target addSubview:self.homeTarget];
    [panel addSubview:target];

    UIButton *clean = [UIButton buttonWithType:UIButtonTypeSystem];
    [clean setTitle:@"✨ 隐私清理" forState:UIControlStateNormal];
    [clean setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    clean.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    clean.backgroundColor = cOrange();
    clean.layer.cornerRadius = 16;
    clean.translatesAutoresizingMaskIntoConstraints = NO;
    [clean addTarget:self action:@selector(doReset) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:clean];

    UIButton *raw = [UIButton buttonWithType:UIButtonTypeSystem];
    [raw setTitle:@"↺ 原始机器" forState:UIControlStateNormal];
    [raw setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    raw.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    raw.backgroundColor = cBlue();
    raw.layer.cornerRadius = 16;
    raw.translatesAutoresizingMaskIntoConstraints = NO;
    [raw addTarget:self action:@selector(placeholder:) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:raw];

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:panel.topAnchor constant:10],
        [title.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:4],
        [mode.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [mode.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-4],

        [ann.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:16],
        [ann.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [ann.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [annText.leadingAnchor constraintEqualToAnchor:ann.leadingAnchor constant:14],
        [annText.trailingAnchor constraintEqualToAnchor:ann.trailingAnchor constant:-14],
        [annText.topAnchor constraintEqualToAnchor:ann.topAnchor constant:12],
        [annText.bottomAnchor constraintEqualToAnchor:ann.bottomAnchor constant:-12],

        [dev.topAnchor constraintEqualToAnchor:ann.bottomAnchor constant:12],
        [dev.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [dev.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [devTitle.topAnchor constraintEqualToAnchor:dev.topAnchor constant:16],
        [devTitle.leadingAnchor constraintEqualToAnchor:dev.leadingAnchor constant:14],
        [self.devModel.topAnchor constraintEqualToAnchor:devTitle.bottomAnchor constant:6],
        [self.devModel.trailingAnchor constraintEqualToAnchor:dev.trailingAnchor constant:-14],
        [self.devModel.leadingAnchor constraintEqualToAnchor:dev.leadingAnchor constant:14],
        [self.devOs.topAnchor constraintEqualToAnchor:self.devModel.bottomAnchor constant:4],
        [self.devOs.trailingAnchor constraintEqualToAnchor:dev.trailingAnchor constant:-14],
        [self.devOs.leadingAnchor constraintEqualToAnchor:dev.leadingAnchor constant:14],
        [self.devOs.bottomAnchor constraintEqualToAnchor:dev.bottomAnchor constant:-16],

        [target.topAnchor constraintEqualToAnchor:dev.bottomAnchor constant:12],
        [target.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [target.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [tTitle.topAnchor constraintEqualToAnchor:target.topAnchor constant:16],
        [tTitle.leadingAnchor constraintEqualToAnchor:target.leadingAnchor constant:14],
        [self.homeTarget.topAnchor constraintEqualToAnchor:tTitle.bottomAnchor constant:3],
        [self.homeTarget.leadingAnchor constraintEqualToAnchor:target.leadingAnchor constant:14],
        [self.homeTarget.bottomAnchor constraintEqualToAnchor:target.bottomAnchor constant:-16],

        [clean.topAnchor constraintEqualToAnchor:target.bottomAnchor constant:16],
        [clean.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [clean.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [clean.heightAnchor constraintEqualToConstant:52],
        [raw.topAnchor constraintEqualToAnchor:target.bottomAnchor constant:16],
        [raw.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [raw.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [raw.heightAnchor constraintEqualToConstant:52],
        [clean.trailingAnchor constraintEqualToAnchor:raw.leadingAnchor constant:-12],
        [raw.widthAnchor constraintEqualToAnchor:clean.widthAnchor],
    ]];
    return panel;
}

- (UIView *)buildBackup {
    UIView *panel = [[UIView alloc] init];
    panel.translatesAutoresizingMaskIntoConstraints = NO;

    self.statLabel = label(@"共 0 条备份 · 当前第 0 条", 14, cSub(), UIFontWeightRegular);
    [panel addSubview:self.statLabel];

    self.table = [[UITableView alloc] init];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.table.backgroundColor = UIColor.clearColor;
    [panel addSubview:self.table];

    [NSLayoutConstraint activateConstraints:@[
        [self.statLabel.topAnchor constraintEqualToAnchor:panel.topAnchor constant:14],
        [self.statLabel.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:4],
        [self.table.topAnchor constraintEqualToAnchor:self.statLabel.bottomAnchor constant:12],
        [self.table.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor],
        [self.table.heightAnchor constraintEqualToConstant:420],
    ]];
    return panel;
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

- (void)showPanel:(NSInteger)idx {
    self.homePanel.hidden = (idx != 0);
    self.backupPanel.hidden = (idx != 1);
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
            self.backups = list[@"profiles"] ?: @[];
            self.activeName = list[@"active"] ?: cur[@"active"] ?: @"";
            self.homeTarget.text = @"目标应用 · 已就绪";
            UIDevice *dev = [UIDevice currentDevice];
            NSDictionary *prof = cur[@"profile"] ?: @{};
            NSString *model = prof[@"productType"] ?: dev.model;
            NSString *osVer = prof[@"productVersion"] ?: dev.systemVersion;
            self.devModel.text = model ?: @"—";
            self.devOs.text = [NSString stringWithFormat:@"iOS %@", osVer ?: @"—"];
            [self.table reloadData];
            if (self.backups.count == 0) {
                UILabel *empty = [[UILabel alloc] initWithFrame:self.table.bounds];
                empty.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                empty.text = @"暂无备份记录\n点击「＋ 备份当前」留存当前环境";
                empty.textColor = cSub();
                empty.textAlignment = NSTextAlignmentCenter;
                empty.numberOfLines = 2;
                empty.font = [UIFont systemFontOfSize:14];
                self.table.backgroundView = empty;
            } else {
                self.table.backgroundView = nil;
            }
            NSString *curName = self.activeName.length ? self.activeName : @"全新环境";
            self.statLabel.text = [NSString stringWithFormat:@"共 %lu 条备份 · 当前：%@",
                                   (unsigned long)self.backups.count, curName];
        });
    });
}

- (void)runCommand:(NSDictionary *)req {
    ss_log([NSString stringWithFormat:@"runCommand %@", req[@"cmd"]]);
    [self setBusy:YES];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *resp = helperCall(req);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO];
            NSString *msg = resp[@"msg"] ?: (resp[@"ok"] ? @"完成" : @"操作失败");
            [self toast:msg];
            [self refresh];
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
    return self.backups.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    NSDictionary *p = self.backups[indexPath.row];
    cell.backgroundColor = UIColor.clearColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    NSString *name = p[@"name"] ?: @"";
    NSString *sub = p[@"masked"] ?: p[@"phone"] ?: @"目标应用";
    NSString *created = p[@"created"] ?: @"";
    cell.textLabel.text = name;
    cell.textLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    BOOL isActive = [name isEqualToString:self.activeName];
    cell.textLabel.textColor = isActive ? cBlue() : cText();
    cell.detailTextLabel.text = created.length ? [NSString stringWithFormat:@"%@ · %@", sub, created] : sub;
    cell.detailTextLabel.textColor = cSub();
    cell.accessoryType = isActive ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return 72;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return YES;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.busy) return;
    NSDictionary *p = self.backups[indexPath.row];
    NSString *name = p[@"name"] ?: @"";
    NSString *sub = p[@"masked"] ?: p[@"phone"] ?: @"";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"还原备份"
                                                             message:[NSString stringWithFormat:@"切换到 %@（%@）？", name, sub]
                                                      preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"还原" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull act) {
        [self runCommand:@{@"cmd": @"restore", @"name": name}];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete) {
        NSDictionary *p = self.backups[indexPath.row];
        [self runCommand:@{@"cmd": @"delete", @"name": p[@"name"] ?: @""}];
    }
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

#pragma mark - AppDelegate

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
