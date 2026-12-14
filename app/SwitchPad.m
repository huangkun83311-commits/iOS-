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

@interface SettingsVC : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *groups;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableSet *> *sel;
@property (nonatomic, strong) NSMutableSet<NSString *> *expanded;
- (instancetype)initWithPool:(NSDictionary *)pool settings:(NSDictionary *)settings;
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
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    NSString *masked = self.account[@"masked"] ?: self.account[@"account"] ?: @"—";
    ss_log([NSString stringWithFormat:@"viewDidAppear bounds=%@ subviews=%lu target=%@ backups=%lu",
           NSStringFromCGRect(self.view.bounds),
           (unsigned long)countSub(self.view), masked,
           (unsigned long)self.backups.count]);
    [self autoOpenSettingsIfRequested];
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

#pragma mark - 随机参数设置页

@implementation SettingsVC

- (NSArray *)itemsFrom:(NSArray *)raw kind:(NSString *)kind {
    NSMutableArray *out = [NSMutableArray array];
    for (id o in raw) {
        if ([kind isEqualToString:@"device"]) {
            NSDictionary *d = [o isKindOfClass:NSDictionary.class] ? o : @{};
            NSString *pt = d[@"pt"] ?: @"";
            NSString *nm = d[@"name"] ?: @"";
            [out addObject:@{@"v": pt, @"t": [NSString stringWithFormat:@"%@（%@）", nm, pt]}];
        } else if ([kind isEqualToString:@"ver"]) {
            NSString *s = [o description] ?: @"";
            [out addObject:@{@"v": s, @"t": [@"iOS " stringByAppendingString:s]}];
        } else if ([kind isEqualToString:@"disk"]) {
            NSString *s = [o description] ?: @"";
            [out addObject:@{@"v": s, @"t": [s stringByAppendingString:@"GB"]}];
        } else {
            NSString *s = [o description] ?: @"";
            [out addObject:@{@"v": s, @"t": s}];
        }
    }
    return out;
}

- (instancetype)initWithPool:(NSDictionary *)pool settings:(NSDictionary *)settings {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"随机参数";
        self.groups = [@[
            @{@"key": @"devices",  @"title": @"机型",     @"items": [self itemsFrom:pool[@"devices"] ?: @[] kind:@"device"]},
            @{@"key": @"versions", @"title": @"系统版本", @"items": [self itemsFrom:pool[@"versions"] ?: @[] kind:@"ver"]},
            @{@"key": @"carriers", @"title": @"运营商",   @"items": [self itemsFrom:pool[@"carriers"] ?: @[] kind:@"text"]},
            @{@"key": @"radios",   @"title": @"网络制式", @"items": [self itemsFrom:pool[@"radios"] ?: @[] kind:@"text"]},
            @{@"key": @"cities",   @"title": @"定位地区", @"items": [self itemsFrom:pool[@"cities"] ?: @[] kind:@"text"]},
            @{@"key": @"disks",    @"title": @"存储容量", @"items": [self itemsFrom:pool[@"disks"] ?: @[] kind:@"disk"]},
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
        self.expanded = [NSMutableSet set];
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:@"关闭" style:UIBarButtonItemStylePlain target:self action:@selector(closeSelf)];
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(saveSettings)];
    }
    return self;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    return (NSInteger)self.groups.count;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    NSDictionary *g = self.groups[section];
    return [self.expanded containsObject:g[@"key"]] ? (NSInteger)[g[@"items"] count] : 0;
}

- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)section {
    return 44;
}

- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)section {
    NSDictionary *g = self.groups[section];
    NSString *key = g[@"key"];
    NSSet *set = self.sel[key];
    BOOL open = [self.expanded containsObject:key];
    CGFloat w = tv.bounds.size.width;

    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 44)];
    UIButton *h = [UIButton buttonWithType:UIButtonTypeSystem];
    h.frame = CGRectMake(4, 0, w - 96, 44);
    h.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    NSString *t = [NSString stringWithFormat:@"%@ %@   已选 %lu",
                   open ? @"▾" : @"▸", g[@"title"], (unsigned long)set.count];
    [h setTitle:t forState:UIControlStateNormal];
    h.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    h.tag = section;
    [h addTarget:self action:@selector(toggleGroup:) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:h];

    UIButton *all = [UIButton buttonWithType:UIButtonTypeSystem];
    all.frame = CGRectMake(w - 88, 0, 80, 44);
    BOOL full = (set.count > 0 && set.count == [g[@"items"] count]);
    [all setTitle:(full ? @"清空" : @"全选") forState:UIControlStateNormal];
    all.titleLabel.font = [UIFont systemFontOfSize:14];
    all.tag = section;
    [all addTarget:self action:@selector(toggleAll:) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:all];
    return v;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    return @"不勾选 = 整池随机；勾选后只从勾选项里随机。";
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"opt"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"opt"];
    NSDictionary *g = self.groups[ip.section];
    NSArray *items = g[@"items"];
    if ((NSUInteger)ip.row >= items.count) return cell;
    NSDictionary *it = items[ip.row];
    cell.textLabel.text = it[@"t"];
    cell.textLabel.font = [UIFont systemFontOfSize:15];
    cell.accessoryType = [self.sel[g[@"key"]] containsObject:it[@"v"]]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *g = self.groups[ip.section];
    NSArray *items = g[@"items"];
    if ((NSUInteger)ip.row >= items.count) return;
    NSDictionary *it = items[ip.row];
    NSMutableSet *set = self.sel[g[@"key"]];
    if ([set containsObject:it[@"v"]]) [set removeObject:it[@"v"]];
    else [set addObject:it[@"v"]];
    [tv reloadSections:[NSIndexSet indexSetWithIndex:ip.section] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)toggleGroup:(UIButton *)b {
    NSDictionary *g = self.groups[b.tag];
    NSString *key = g[@"key"];
    if ([self.expanded containsObject:key]) [self.expanded removeObject:key];
    else [self.expanded addObject:key];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:b.tag]
                 withRowAnimation:UITableViewRowAnimationFade];
}

- (void)toggleAll:(UIButton *)b {
    NSDictionary *g = self.groups[b.tag];
    NSMutableSet *set = self.sel[g[@"key"]];
    NSArray *items = g[@"items"];
    BOOL full = (set.count > 0 && set.count == items.count);
    [set removeAllObjects];
    if (!full) {
        for (NSDictionary *it in items) [set addObject:it[@"v"]];
    }
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:b.tag]
                 withRowAnimation:UITableViewRowAnimationNone];
}

- (void)closeSelf {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)saveSettings {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSDictionary *g in self.groups) {
        out[g[@"key"]] = [self.sel[g[@"key"]] allObjects];
    }
    NSDictionary *resp = helperCall(@{@"cmd": @"save-settings", @"settings": out});
    BOOL ok = [resp[@"ok"] boolValue];
    ss_log([NSString stringWithFormat:@"save-settings ok=%d resp=%@", ok, resp]);
    UIAlertController *a = [UIAlertController alertControllerWithTitle:(ok ? @"已保存" : @"保存失败")
                                                              message:(resp[@"msg"] ?: @"")
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        if (ok) [self dismissViewControllerAnimated:YES completion:nil];
    }]];
    [self presentViewController:a animated:YES completion:nil];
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
