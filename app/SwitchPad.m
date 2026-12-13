// SwitchPad.m
// 手机端本地快照控制台：纯 UIKit 原生界面（不内嵌 WKWebView）。
// 数据结构与管理端 CLI 对齐：profiles/<名称>/container.tar + meta.json，registry.json 记元数据。

#import <UIKit/UIKit.h>

static NSString * const kBundleId = @"cn.10086.app";
static NSString * const kRegistry = @"/var/mobile/Switcher/registry.json";

static void ss_log(NSString *line);
static NSUInteger countSub(UIView *v);

#pragma mark - 数据读取

static BOOL looksLikePhone(NSString *s) {
    if (s.length != 11) return NO;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    return [s rangeOfCharacterFromSet:digits.invertedSet].location == NSNotFound && [s hasPrefix:@"1"];
}

static NSString *resolveDataDir(NSFileManager *fm) {
    NSString *base = @"/var/mobile/Containers/Data/Application";
    NSError *err = nil;
    NSArray *uuids = [fm contentsOfDirectoryAtPath:base error:&err];
    NSUInteger metaNil = 0;
    NSString *found = nil;
    for (NSString *uuid in uuids) {
        NSString *mp = [base stringByAppendingPathComponent:
                        [uuid stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"]];
        NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:mp];
        if (meta == nil) { metaNil++; continue; }
        if ([meta[@"MCMMetadataIdentifier"] isEqualToString:kBundleId]) {
            found = [base stringByAppendingPathComponent:uuid];
        }
    }
    ss_log([NSString stringWithFormat:@"resolve uuids=%lu metaNil=%lu err=%@ found=%@",
           (unsigned long)uuids.count, (unsigned long)metaNil,
           err.localizedDescription ?: @"none", found ?: @"(nil)"]);
    return found;
}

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
    ss_log([NSString stringWithFormat:@"readAccount prefs=%@ pl=%lu ui=%@ u=%lu acct=%@ masked=%@",
           [fm fileExistsAtPath:prefs] ? @"y" : @"n", (unsigned long)pl.count,
           [fm fileExistsAtPath:ui] ? @"y" : @"n", (unsigned long)u.count,
           info[@"account"] ?: @"", info[@"masked"] ?: @""]);
    return info;
}

static NSArray<NSDictionary *> *loadBackups(void) {
    NSData *d = [NSData dataWithContentsOfFile:kRegistry];
    if (d) {
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSArray *p = obj[@"profiles"];
            if ([p isKindOfClass:[NSArray class]]) return p;
        }
    }
    return @[];
}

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
@property (nonatomic, copy) NSDictionary *account;
@property (nonatomic, strong) UILabel *homeTarget;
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
}

- (void)buildLayout {
    self.scroll = [[UIScrollView alloc] init];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.showsVerticalScrollIndicator = YES;
    [self.view addSubview:self.scroll];

    // 主页面板
    self.homePanel = [self buildHome];
    [self.scroll addSubview:self.homePanel];

    // 备份面板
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
    [panels enumerateObjectsUsingBlock:^(UIView *p, NSUInteger i, BOOL *stop) {
        [p.leadingAnchor constraintEqualToAnchor:self.scroll.leadingAnchor constant:14].active = YES;
        [p.trailingAnchor constraintEqualToAnchor:self.scroll.trailingAnchor constant:-14].active = YES;
        [p.widthAnchor constraintEqualToAnchor:self.scroll.widthAnchor constant:-28].active = YES;
        if (i == 0) {
            [p.topAnchor constraintEqualToAnchor:self.scroll.topAnchor constant:12].active = YES;
        } else {
            UIView *prev = panels[i-1];
            [p.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:12].active = YES;
        }
        [p.bottomAnchor constraintEqualToAnchor:self.scroll.bottomAnchor constant:-12].active = YES;
    }];

    [self buildTabBar];
    [self showPanel:0];
}

- (UIView *)buildHome {
    UIView *panel = [[UIView alloc] init];
    panel.translatesAutoresizingMaskIntoConstraints = NO;

    // 导航标题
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

    // 公告
    UIView *ann = cardView();
    ann.backgroundColor = [UIColor colorWithRed:0.918 green:0.953 blue:1.0 alpha:1];
    UILabel *annText = label(@"公告 · 遇到应用适配问题请联系代理", 14, cBlue(), UIFontWeightRegular);
    [ann addSubview:annText];
    [panel addSubview:ann];

    // 设备信息卡
    UIView *dev = cardView();
    UILabel *devTitle = label(@"设备信息", 16, cText(), UIFontWeightSemibold);
    UILabel *devModel = label(@"—", 14, cText(), UIFontWeightRegular);
    UILabel *devOs = label(@"—", 14, cText(), UIFontWeightRegular);
    [dev addSubview:devTitle];
    [dev addSubview:devModel];
    [dev addSubview:devOs];
    [panel addSubview:dev];

    // 目标应用卡
    UIView *target = cardView();
    UILabel *tTitle = label(@"目标应用", 16, cText(), UIFontWeightSemibold);
    self.homeTarget = label(@"—", 13, cSub(), UIFontWeightRegular);
    [target addSubview:tTitle];
    [target addSubview:self.homeTarget];
    [panel addSubview:target];

    // 大按钮
    UIButton *clean = [UIButton buttonWithType:UIButtonTypeSystem];
    [clean setTitle:@"✨ 隐私清理" forState:UIControlStateNormal];
    [clean setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    clean.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    clean.backgroundColor = cOrange();
    clean.layer.cornerRadius = 16;
    clean.translatesAutoresizingMaskIntoConstraints = NO;
    [clean addTarget:self action:@selector(placeholder:) forControlEvents:UIControlEventTouchUpInside];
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
        [devModel.topAnchor constraintEqualToAnchor:devTitle.bottomAnchor constant:6],
        [devModel.trailingAnchor constraintEqualToAnchor:dev.trailingAnchor constant:-14],
        [devModel.leadingAnchor constraintEqualToAnchor:dev.leadingAnchor constant:14],
        [devOs.topAnchor constraintEqualToAnchor:devModel.bottomAnchor constant:4],
        [devOs.trailingAnchor constraintEqualToAnchor:dev.trailingAnchor constant:-14],
        [devOs.leadingAnchor constraintEqualToAnchor:dev.leadingAnchor constant:14],
        [devOs.bottomAnchor constraintEqualToAnchor:dev.bottomAnchor constant:-16],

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
    [self.table registerClass:UITableViewCell.class forCellReuseIdentifier:@"cell"];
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

- (void)tabTap:(UIButton *)b { [self showPanel:b.tag]; }

- (void)showPanel:(NSInteger)idx {
    self.homePanel.hidden = (idx != 0);
    self.backupPanel.hidden = (idx != 1);
    UIColor *active = cBlue();
    [self.tabHome setTitleColor:(idx == 0 ? active : cSub()) forState:UIControlStateNormal];
    [self.tabBackup setTitleColor:(idx == 1 ? active : cSub()) forState:UIControlStateNormal];
}

- (void)refresh {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = resolveDataDir(fm);
    self.account = readAccount(fm, dir);
    self.backups = loadBackups();
    NSString *masked = self.account[@"masked"] ?: self.account[@"account"] ?: @"—";
    self.homeTarget.text = masked;
    [self.table reloadData];
    self.statLabel.text = [NSString stringWithFormat:@"共 %lu 条备份 · 当前第 0 条", (unsigned long)self.backups.count];
}

- (void)placeholder:(UIButton *)b {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"提示" message:@"执行层待接入" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.backups.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell" forIndexPath:indexPath];
    NSDictionary *p = self.backups[indexPath.row];
    cell.backgroundColor = UIColor.clearColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSString *name = p[@"name"] ?: @"";
    NSString *sub = p[@"masked"] ?: p[@"phone"] ?: @"目标应用";
    cell.textLabel.text = name;
    cell.textLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    cell.detailTextLabel.text = sub;
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return 72;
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
