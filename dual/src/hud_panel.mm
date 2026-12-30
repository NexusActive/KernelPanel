// src/hud_panel.mm — Draggable floating icon + compact 310pt toggleable iOS HUD panel
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#include <sqlite3.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <sys/sysctl.h>
#include <sys/wait.h>

extern "C" {
int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, gid_t);
}
#include "hud_panel.h"
#include "offsets.h"

extern "C" void ffvn_host_window_systemwide(UIWindow *window, double level);
extern "C" void ffvn_apply_device_orientation(UIWindow *window, UIView *rootView);
extern "C" void ffvn_start_orientation_observer(void (^on_change)(void));

@interface FFVNPassthroughWindow : UIWindow
@end

@implementation FFVNPassthroughWindow
- (BOOL)_isWindowServerHostingManaged { return NO; }
- (BOOL)_ignoresHitTest { return NO; }
- (BOOL)_usesWindowServerHitTesting { return NO; }
- (BOOL)_wantsSceneAssociation { return YES; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view ||
        (hit && hit.superview == self.rootViewController.view && hit.tag == 9999)) {
        return nil; // Pass game touches through when not touching icon/panel
    }
    return hit;
}
@end

static pthread_mutex_t g_cfg_lock = PTHREAD_MUTEX_INITIALIZER;
static AppConfig g_cfg;
static void (*g_attach_cb)(void) = NULL;
static FFVNPassthroughWindow *g_hud_window = nil;

@interface FFVNHUDViewController : UIViewController
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UIButton *floatingIcon;
@property (nonatomic, strong) UIView *panelCard;
@property (nonatomic, strong) NSLayoutConstraint *panelCenterX;
@property (nonatomic, strong) NSLayoutConstraint *panelCenterY;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *attachButton;
@property (nonatomic, strong) UISegmentedControl *tabs;
@property (nonatomic, strong) UIStackView *espStack;
@property (nonatomic, strong) UIStackView *aimStack;
@property (nonatomic, strong) UIStackView *guardStack;
@end

static FFVNHUDViewController *g_hud_vc = nil;

@implementation FFVNHUDViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    self.contentView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.contentView.tag = 9999;
    self.contentView.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.contentView];

    // 1. Draggable Floating Icon (46x46pt)
    self.floatingIcon = [UIButton buttonWithType:UIButtonTypeCustom];
    self.floatingIcon.frame = CGRectMake(24.0, 90.0, 46.0, 46.0);
    self.floatingIcon.backgroundColor = [UIColor colorWithRed:0.06 green:0.09 blue:0.16 alpha:0.92];
    self.floatingIcon.layer.cornerRadius = 23.0;
    self.floatingIcon.layer.borderWidth = 1.5;
    self.floatingIcon.layer.borderColor = [UIColor colorWithRed:0.22 green:0.74 blue:0.97 alpha:0.95].CGColor;
    [self.floatingIcon setTitle:@"DM" forState:UIControlStateNormal];
    [self.floatingIcon setTitleColor:[UIColor colorWithRed:0.22 green:0.74 blue:0.97 alpha:1.0] forState:UIControlStateNormal];
    self.floatingIcon.titleLabel.font = [UIFont monospacedSystemFontOfSize:14.0 weight:UIFontWeightBold];
    [self.floatingIcon addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onIconPan:)];
    [self.floatingIcon addGestureRecognizer:pan];
    [self.contentView addSubview:self.floatingIcon];

    // 2. Compact Draggable & Scrollable 310pt Floating Panel (hidden until icon tapped)
    self.panelCard = [[UIView alloc] init];
    self.panelCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.panelCard.backgroundColor = [UIColor colorWithRed:0.09 green:0.12 blue:0.18 alpha:0.95];
    self.panelCard.layer.cornerRadius = 16.0;
    self.panelCard.layer.borderWidth = 1.0;
    self.panelCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    self.panelCard.hidden = YES;
    [self.contentView addSubview:self.panelCard];

    UIPanGestureRecognizer *panelPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanelPan:)];
    panelPan.cancelsTouchesInView = NO;
    [self.panelCard addGestureRecognizer:panelPan];

    self.panelCenterX = [self.panelCard.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor];
    self.panelCenterY = [self.panelCard.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor];
    NSLayoutConstraint *maxH = [self.panelCard.heightAnchor constraintLessThanOrEqualToAnchor:self.contentView.heightAnchor constant:-24.0];
    [NSLayoutConstraint activateConstraints:@[
        self.panelCenterX,
        self.panelCenterY,
        [self.panelCard.widthAnchor constraintEqualToConstant:310.0],
        maxH
    ]];

    UIStackView *root = [[UIStackView alloc] init];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 8.0;
    [self.panelCard addSubview:root];

    [NSLayoutConstraint activateConstraints:@[
        [root.topAnchor constraintEqualToAnchor:self.panelCard.topAnchor constant:10.0],
        [root.bottomAnchor constraintEqualToAnchor:self.panelCard.bottomAnchor constant:-10.0],
        [root.leadingAnchor constraintEqualToAnchor:self.panelCard.leadingAnchor constant:14.0],
        [root.trailingAnchor constraintEqualToAnchor:self.panelCard.trailingAnchor constant:-14.0]
    ]];

    // Header + Close Button
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.distribution = UIStackViewDistributionEqualSpacing;
    header.alignment = UIStackViewAlignmentCenter;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"DisplayMetrics";
    title.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    title.textColor = [UIColor whiteColor];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"Standby";
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [UIColor systemOrangeColor];

    UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [hideBtn setTitle:@"Hide" forState:UIControlStateNormal];
    hideBtn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    [hideBtn setTitleColor:[UIColor colorWithWhite:0.80 alpha:1.0] forState:UIControlStateNormal];
    [hideBtn addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];

    [header addArrangedSubview:title];
    [header addArrangedSubview:self.statusLabel];
    [header addArrangedSubview:hideBtn];
    [root addArrangedSubview:header];

    // Attach Button
    self.attachButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.attachButton.backgroundColor = [UIColor systemBlueColor];
    [self.attachButton setTitle:@"Attach to FreeFireVN" forState:UIControlStateNormal];
    [self.attachButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.attachButton.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    self.attachButton.layer.cornerRadius = 8.0;
    [self.attachButton.heightAnchor constraintEqualToConstant:32.0].active = YES;
    [self.attachButton addTarget:self action:@selector(onAttachTapped) forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:self.attachButton];

    // Segmented Tabs
    self.tabs = [[UISegmentedControl alloc] initWithItems:@[@"ESP", @"Aim", @"Guard"]];
    self.tabs.selectedSegmentIndex = 0;
    [self.tabs addTarget:self action:@selector(onTabChanged) forControlEvents:UIControlEventValueChanged];
    [root addArrangedSubview:self.tabs];

    self.espStack = [self makeSectionStack];
    self.aimStack = [self makeSectionStack];
    self.guardStack = [self makeSectionStack];
    self.aimStack.hidden = YES;
    self.guardStack.hidden = YES;

    AppConfig snap = hud_panel_get_config();
    [self addToggle:@"ESP Overlay" tag:100 on:snap.esp_enabled  to:self.espStack];
    [self addToggle:@"2D Boxes"    tag:101 on:snap.esp_boxes    to:self.espStack];
    [self addToggle:@"Snaplines"   tag:102 on:snap.esp_lines    to:self.espStack];
    [self addToggle:@"Health Bar"  tag:103 on:snap.esp_health   to:self.espStack];
    [self addToggle:@"Distance"    tag:104 on:snap.esp_distance to:self.espStack];
    [self addToggle:@"Nickname"    tag:105 on:snap.esp_names    to:self.espStack];
    [self addToggle:@"Skeleton"    tag:106 on:snap.esp_skeleton    to:self.espStack];
    [self addToggle:@"Player Count" tag:111 on:snap.esp_count      to:self.espStack];
    [self addToggle:@"360° Alert"  tag:107 on:snap.esp_alert360    to:self.espStack];
    [self addToggle:@"Corner Box"  tag:108 on:snap.esp_corner_box  to:self.espStack];
    [self addToggle:@"Crosshair"   tag:109 on:snap.esp_crosshair   to:self.espStack];
    [self addToggle:@"Target Line" tag:110 on:snap.esp_target_line to:self.espStack];
    [self addToggle:@"FOV Circle"  tag:112 on:snap.esp_fov_circle  to:self.espStack];
    [self addSlider:@"ESP Distance" tag:304 min:30.0f max:450.0f val:snap.esp_max_dist to:self.espStack];

    [self addToggle:@"Aimbot"           tag:200 on:snap.aim_enabled  to:self.aimStack];
    [self addToggle:@"Aim Client"       tag:206 on:snap.aim_client   to:self.aimStack];
    [self addToggle:@"Aim Silent"       tag:207 on:snap.aim_silent   to:self.aimStack];
    [self addToggle:@"Rage Mode (Fast)" tag:204 on:snap.aim_rage     to:self.aimStack];
    [self addToggle:@"Kill Game AA"     tag:205 on:snap.kill_game_aa to:self.aimStack];
    [self addToggle:@"Visibility Check" tag:203 on:snap.visible_only to:self.aimStack];
    [self addToggle:@"Skip Knock"       tag:201 on:snap.skip_knocked to:self.aimStack];
    [self addToggle:@"Skip Bot"         tag:202 on:snap.skip_bots    to:self.aimStack];

    UISegmentedControl *boneSeg = [[UISegmentedControl alloc] initWithItems:@[@"Head", @"Neck", @"Torso"]];
    boneSeg.selectedSegmentIndex = (NSInteger)snap.aim_bone;
    [boneSeg addTarget:self action:@selector(onBoneChanged:) forControlEvents:UIControlEventValueChanged];
    [self.aimStack addArrangedSubview:boneSeg];

    UISegmentedControl *tgtSeg = [[UISegmentedControl alloc] initWithItems:@[@"Crosshair", @"Low HP", @"Closest"]];
    tgtSeg.selectedSegmentIndex = (NSInteger)snap.aim_target_mode;
    [tgtSeg addTarget:self action:@selector(onTargetModeChanged:) forControlEvents:UIControlEventValueChanged];
    [self.aimStack addArrangedSubview:tgtSeg];

    [self addSlider:@"FOV (°)"          tag:300 min:2.0f  max:45.0f  val:snap.aim_fov_deg  to:self.aimStack];
    [self addSlider:@"Smooth"           tag:301 min:1.0f  max:10.0f  val:snap.aim_smooth   to:self.aimStack];
    [self addSlider:@"Headshot %"       tag:305 min:0.0f  max:100.0f val:snap.headshot_pct to:self.aimStack];
    [self addSlider:@"Max Dist (m)"     tag:303 min:30.0f max:350.0f val:snap.aim_max_dist to:self.aimStack];
    [self addSlider:@"Recoil Delay (s)" tag:302 min:0.0f  max:1.0f   val:snap.recoil_delay to:self.aimStack];

    [self addToggle:@"AntiBan Max"         tag:405 on:snap.antiban_max            to:self.guardStack];
    [self addToggle:@"Hide Screenshot/Rec" tag:404 on:snap.hide_screenshot        to:self.guardStack];
    [self addToggle:@"Aim on Scope Only"   tag:403 on:snap.aim_ads_only           to:self.guardStack];
    [self addSlider:@"Write Interval (ms)" tag:401 min:16.0f max:150.0f val:(float)snap.write_interval_ms to:self.guardStack];
    [self addSlider:@"Max Aim Step (°)"    tag:402 min:5.0f  max:25.0f  val:snap.max_aim_step_deg       to:self.guardStack];

    UIButton *cleanLogsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    cleanLogsBtn.backgroundColor = [UIColor colorWithRed:0.16 green:0.45 blue:0.68 alpha:1.0];
    [cleanLogsBtn setTitle:@"Clean Report Logs" forState:UIControlStateNormal];
    [cleanLogsBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cleanLogsBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    cleanLogsBtn.layer.cornerRadius = 8.0;
    [cleanLogsBtn.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [cleanLogsBtn addTarget:self action:@selector(onCleanLogsTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.guardStack addArrangedSubview:cleanLogsBtn];

    UIButton *lockScanBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    lockScanBtn.backgroundColor = [UIColor colorWithRed:0.22 green:0.52 blue:0.34 alpha:1.0];
    [lockScanBtn setTitle:@"Lock Scan Caches (Root)" forState:UIControlStateNormal];
    [lockScanBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    lockScanBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    lockScanBtn.layer.cornerRadius = 8.0;
    [lockScanBtn.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [lockScanBtn addTarget:self action:@selector(onLockScanCachesTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.guardStack addArrangedSubview:lockScanBtn];

    UIButton *copyDnsBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    copyDnsBtn.backgroundColor = [UIColor colorWithRed:0.34 green:0.34 blue:0.58 alpha:1.0];
    [copyDnsBtn setTitle:@"Copy Scan Blocklist (NextDNS)" forState:UIControlStateNormal];
    [copyDnsBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    copyDnsBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    copyDnsBtn.layer.cornerRadius = 8.0;
    [copyDnsBtn.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [copyDnsBtn addTarget:self action:@selector(onCopyBlocklistTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.guardStack addArrangedSubview:copyDnsBtn];

    UIButton *varCleanBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    varCleanBtn.backgroundColor = [UIColor colorWithRed:0.45 green:0.35 blue:0.18 alpha:1.0];
    [varCleanBtn setTitle:@"VarClean (/var Hygiene)" forState:UIControlStateNormal];
    [varCleanBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    varCleanBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    varCleanBtn.layer.cornerRadius = 8.0;
    [varCleanBtn.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [varCleanBtn addTarget:self action:@selector(onVarCleanTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.guardStack addArrangedSubview:varCleanBtn];

    UIButton *resetGuestBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    resetGuestBtn.backgroundColor = [UIColor colorWithRed:0.75 green:0.18 blue:0.22 alpha:1.0];
    [resetGuestBtn setTitle:@"Reset Guest Account" forState:UIControlStateNormal];
    [resetGuestBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    resetGuestBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    resetGuestBtn.layer.cornerRadius = 8.0;
    [resetGuestBtn.heightAnchor constraintEqualToConstant:30.0].active = YES;
    [resetGuestBtn addTarget:self action:@selector(onResetGuestTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.guardStack addArrangedSubview:resetGuestBtn];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.showsVerticalScrollIndicator = YES;
    [scroll.heightAnchor constraintEqualToConstant:205.0].active = YES;
    [root addArrangedSubview:scroll];

    UIStackView *bodyStack = [[UIStackView alloc] init];
    bodyStack.translatesAutoresizingMaskIntoConstraints = NO;
    bodyStack.axis = UILayoutConstraintAxisVertical;
    [scroll addSubview:bodyStack];

    [NSLayoutConstraint activateConstraints:@[
        [bodyStack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [bodyStack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [bodyStack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [bodyStack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [bodyStack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]
    ]];

    [bodyStack addArrangedSubview:self.espStack];
    [bodyStack addArrangedSubview:self.aimStack];
    [bodyStack addArrangedSubview:self.guardStack];
}

- (UIStackView *)makeSectionStack {
    UIStackView *s = [[UIStackView alloc] init];
    s.axis = UILayoutConstraintAxisVertical;
    s.spacing = 7.0;
    return s;
}

- (void)addToggle:(NSString *)title tag:(NSInteger)tag on:(BOOL)on to:(UIStackView *)stack {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionEqualSpacing;
    row.alignment = UIStackViewAlignmentCenter;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:12.5];
    lbl.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = tag;
    sw.transform = CGAffineTransformMakeScale(0.82, 0.82);
    [sw addTarget:self action:@selector(onSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    [row addArrangedSubview:lbl];
    [row addArrangedSubview:sw];
    [stack addArrangedSubview:row];
}

- (void)addSlider:(NSString *)title tag:(NSInteger)tag min:(float)min max:(float)max val:(float)val to:(UIStackView *)stack {
    UIStackView *box = [[UIStackView alloc] init];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 2.0;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = [NSString stringWithFormat:@"%@: %.1f", title, val];
    lbl.font = [UIFont systemFontOfSize:11.5];
    lbl.textColor = [UIColor colorWithWhite:0.75 alpha:1.0];
    lbl.tag = tag + 1000;

    UISlider *sl = [[UISlider alloc] init];
    sl.minimumValue = min;
    sl.maximumValue = max;
    sl.value = val;
    sl.tag = tag;
    [sl addTarget:self action:@selector(onSliderChanged:) forControlEvents:UIControlEventValueChanged];

    [box addArrangedSubview:lbl];
    [box addArrangedSubview:sl];
    [stack addArrangedSubview:box];
}

- (void)togglePanel {
    self.panelCard.hidden = !self.panelCard.hidden;
}

- (void)onIconPan:(UIPanGestureRecognizer *)pan {
    CGPoint delta = [pan translationInView:self.contentView];
    CGPoint center = self.floatingIcon.center;
    CGRect bounds = self.contentView.bounds;
    CGFloat half = self.floatingIcon.bounds.size.width * 0.5;
    center.x = fmax(half + 6.0, fmin(bounds.size.width - half - 6.0, center.x + delta.x));
    center.y = fmax(half + 20.0, fmin(bounds.size.height - half - 20.0, center.y + delta.y));
    self.floatingIcon.center = center;
    [pan setTranslation:CGPointZero inView:self.contentView];
}

- (void)onPanelPan:(UIPanGestureRecognizer *)pan {
    CGPoint delta = [pan translationInView:self.contentView];
    CGFloat halfW = self.contentView.bounds.size.width * 0.5 - 80.0;
    CGFloat halfH = self.contentView.bounds.size.height * 0.5 - 40.0;
    CGFloat nx = self.panelCenterX.constant + delta.x;
    CGFloat ny = self.panelCenterY.constant + delta.y;
    self.panelCenterX.constant = fmax(-halfW, fmin(halfW, nx));
    self.panelCenterY.constant = fmax(-halfH, fmin(halfH, ny));
    [pan setTranslation:CGPointZero inView:self.contentView];
}

- (void)onBoneChanged:(UISegmentedControl *)seg {
    pthread_mutex_lock(&g_cfg_lock);
    g_cfg.aim_bone = (TargetBone)seg.selectedSegmentIndex;
    pthread_mutex_unlock(&g_cfg_lock);
}

- (void)onTargetModeChanged:(UISegmentedControl *)seg {
    pthread_mutex_lock(&g_cfg_lock);
    g_cfg.aim_target_mode = (TargetMode)seg.selectedSegmentIndex;
    pthread_mutex_unlock(&g_cfg_lock);
}

- (void)onTabChanged {
    NSInteger idx = self.tabs.selectedSegmentIndex;
    self.espStack.hidden = (idx != 0);
    self.aimStack.hidden = (idx != 1);
    self.guardStack.hidden = (idx != 2);
}

- (void)onSwitchChanged:(UISwitch *)sw {
    pthread_mutex_lock(&g_cfg_lock);
    switch (sw.tag) {
        case 100: g_cfg.esp_enabled      = sw.on; break;
        case 101: g_cfg.esp_boxes        = sw.on; break;
        case 102: g_cfg.esp_lines        = sw.on; break;
        case 103: g_cfg.esp_health       = sw.on; break;
        case 104: g_cfg.esp_distance     = sw.on; break;
        case 105: g_cfg.esp_names        = sw.on; break;
        case 106: g_cfg.esp_skeleton     = sw.on; break;
        case 107: g_cfg.esp_alert360     = sw.on; break;
        case 108: g_cfg.esp_corner_box   = sw.on; break;
        case 109: g_cfg.esp_crosshair    = sw.on; break;
        case 110: g_cfg.esp_target_line  = sw.on; break;
        case 111: g_cfg.esp_count        = sw.on; break;
        case 112: g_cfg.esp_fov_circle   = sw.on; break;
        case 200: g_cfg.aim_enabled      = sw.on; break;
        case 201: g_cfg.skip_knocked     = sw.on; break;
        case 202: g_cfg.skip_bots        = sw.on; break;
        case 203: g_cfg.visible_only     = sw.on; break;
        case 204: g_cfg.aim_rage         = sw.on; break;
        case 205: g_cfg.kill_game_aa     = sw.on; break;
        case 206: g_cfg.aim_client       = sw.on; break;
        case 207: g_cfg.aim_silent       = sw.on; break;
        case 403: g_cfg.aim_ads_only     = sw.on; break;
        case 404: g_cfg.hide_screenshot  = sw.on; break;
        case 405: g_cfg.antiban_max      = sw.on; break;
        default: break;
    }
    pthread_mutex_unlock(&g_cfg_lock);
}

- (void)onSliderChanged:(UISlider *)sl {
    pthread_mutex_lock(&g_cfg_lock);
    if (sl.tag == 300) g_cfg.aim_fov_deg = sl.value;
    else if (sl.tag == 301) g_cfg.aim_smooth = sl.value;
    else if (sl.tag == 302) g_cfg.recoil_delay = sl.value;
    else if (sl.tag == 303) g_cfg.aim_max_dist = sl.value;
    else if (sl.tag == 304) g_cfg.esp_max_dist = sl.value;
    else if (sl.tag == 305) g_cfg.headshot_pct = sl.value;
    else if (sl.tag == 401) g_cfg.write_interval_ms = (uint32_t)sl.value;
    else if (sl.tag == 402) g_cfg.max_aim_step_deg = sl.value;
    pthread_mutex_unlock(&g_cfg_lock);

    UILabel *lbl = (UILabel *)[self.view viewWithTag:sl.tag + 1000];
    if (lbl) {
        NSString *prefix = @"Write Interval (ms)";
        if (sl.tag == 300) prefix = @"FOV (°)";
        else if (sl.tag == 301) prefix = @"Smooth";
        else if (sl.tag == 302) prefix = @"Recoil Delay (s)";
        else if (sl.tag == 303) prefix = @"Max Dist (m)";
        else if (sl.tag == 304) prefix = @"ESP Distance";
        else if (sl.tag == 305) prefix = @"Headshot %";
        else if (sl.tag == 402) prefix = @"Max Aim Step (°)";
        lbl.text = [NSString stringWithFormat:@"%@: %.2f", prefix, sl.value];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (g_hud_window && self.contentView) {
        ffvn_apply_device_orientation(g_hud_window, self.contentView);
    }
}

- (void)onAttachTapped {
    if (g_attach_cb) {
        g_attach_cb();
    }
}

static void clean_guest_prefs_at_dir(NSURL *containerURL) {
    if (!containerURL) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *prefsDir = [containerURL URLByAppendingPathComponent:@"Library/Preferences"];
    NSArray<NSURL *> *plists = [fm contentsOfDirectoryAtURL:prefsDir includingPropertiesForKeys:nil options:0 error:nil];
    for (NSURL *plistURL in plists) {
        if (![plistURL.pathExtension isEqualToString:@"plist"]) continue;
        NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfURL:plistURL];
        if (!dict) continue;
        NSMutableArray *toRemove = [NSMutableArray array];
        for (id key in dict.allKeys) {
            if (![key isKindOfClass:[NSString class]]) continue;
            NSString *kl = [(NSString *)key lowercaseString];
            if ([kl containsString:@"guest"] || [kl containsString:@"msdk"] ||
                [kl containsString:@"kguestaccount"] || [kl containsString:@"garena"] ||
                [kl containsString:@"gg_"] || [kl containsString:@"accountid"] ||
                [kl containsString:@"accountpwd"]) {
                [toRemove addObject:key];
            }
        }
        if (toRemove.count > 0) {
            [dict removeObjectsForKeys:toRemove];
            [dict writeToURL:plistURL atomically:YES];
        }
    }
    NSURL *docsDir = [containerURL URLByAppendingPathComponent:@"Documents"];
    NSArray<NSURL *> *docs = [fm contentsOfDirectoryAtURL:docsDir includingPropertiesForKeys:nil options:0 error:nil];
    for (NSURL *f in docs) {
        NSString *nl = f.lastPathComponent.lowercaseString;
        if ([nl containsString:@"guest"] || [nl containsString:@"msdk"]) {
            [fm removeItemAtURL:f error:nil];
        }
    }
}

static void kill_proc_by_name(const char *proc_name) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) != 0 || len == 0) return;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(len);
    if (!procs) return;
    if (sysctl(mib, 4, procs, &len, NULL, 0) == 0) {
        size_t count = len / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < count; i++) {
            if (strncmp(procs[i].kp_proc.p_comm, proc_name, MAXCOMLEN) == 0) {
                kill(procs[i].kp_proc.p_pid, SIGKILL);
            }
        }
    }
    free(procs);
}

- (void)onResetGuestTapped {
    // 1. Terminate FreeFireVN first so it/cfprefsd does not flush stale guest keys back to disk
    kill_proc_by_name("FreeFireVN");

    // 2. Try SecItemDelete for FreeFireVN's access group
    int deletedSec = 0;
    NSArray *classes = @[(__bridge id)kSecClassGenericPassword, (__bridge id)kSecClassInternetPassword];
    for (id secCls in classes) {
        NSDictionary *delGroup = @{
            (__bridge id)kSecClass: secCls,
            (__bridge id)kSecAttrAccessGroup: @"8QUD5J6Y6L.com.garena.ffvn"
        };
        if (SecItemDelete((__bridge CFDictionaryRef)delGroup) == errSecSuccess) {
            deletedSec++;
        }
    }

    // 3. Spawn self as root (uid 0 via TrollStore persona-mgmt) to clean /var/Keychains/keychain-2.db
    int deletedDb = 0;
    const char *exePath = [[NSBundle mainBundle].executablePath UTF8String];
    if (exePath) {
        posix_spawnattr_t attr;
        if (posix_spawnattr_init(&attr) == 0) {
            posix_spawnattr_set_persona_np(&attr, 99, 1);
            posix_spawnattr_set_persona_uid_np(&attr, 0);
            posix_spawnattr_set_persona_gid_np(&attr, 0);
            pid_t child = 0;
            char *argv_root[] = { (char *)exePath, (char *)"--reset-guest-root", NULL };
            extern char **environ;
            if (posix_spawn(&child, exePath, NULL, &attr, argv_root, environ) == 0 && child > 0) {
                int st = 0;
                if (waitpid(child, &st, 0) > 0 && WIFEXITED(st)) {
                    deletedDb = WEXITSTATUS(st);
                }
            }
            posix_spawnattr_destroy(&attr);
        }
    }
    if (deletedDb == 0) {
        sqlite3 *db = NULL;
        if (sqlite3_open_v2("/var/Keychains/keychain-2.db", &db, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK && db) {
            const char *sql1 =
                "DELETE FROM genp WHERE agrp LIKE '%garena%' OR agrp LIKE '%ffvn%' "
                "OR svce LIKE '%Garena%' OR svce LIKE '%ffvn%' OR svce LIKE '%Guest%' "
                "OR acct LIKE '%Guest%' OR acct LIKE '%garena%';";
            if (sqlite3_exec(db, sql1, NULL, NULL, NULL) == SQLITE_OK) {
                deletedDb += sqlite3_changes(db);
            }
            sqlite3_close(db);
        }
    }

    // 4. Clear CFPreferences in-memory cache for com.garena.ffvn
    CFArrayRef cfKeys = CFPreferencesCopyKeyList(CFSTR(FFVN_BUNDLE_ID), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (cfKeys) {
        CFIndex cnt = CFArrayGetCount(cfKeys);
        for (CFIndex i = 0; i < cnt; i++) {
            CFStringRef k = (CFStringRef)CFArrayGetValueAtIndex(cfKeys, i);
            NSString *ks = [(__bridge NSString *)k lowercaseString];
            if ([ks containsString:@"guest"] || [ks containsString:@"msdk"] ||
                [ks containsString:@"garena"] || [ks containsString:@"accountid"] ||
                [ks containsString:@"accountpwd"]) {
                CFPreferencesSetValue(k, NULL, CFSTR(FFVN_BUNDLE_ID), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            }
        }
        CFPreferencesSynchronize(CFSTR(FFVN_BUNDLE_ID), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFRelease(cfKeys);
    }

    // 5. Clean plist & Documents files in app + group containers
    dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    Class proxyCls = NSClassFromString(@"LSApplicationProxy");
    SEL proxySel = sel_registerName("applicationProxyForIdentifier:");
    if (proxyCls && [proxyCls respondsToSelector:proxySel]) {
        id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, proxySel, @FFVN_BUNDLE_ID);
        if (proxy) {
            SEL dataSel = sel_registerName("dataContainerURL");
            if ([proxy respondsToSelector:dataSel]) {
                NSURL *dataURL = ((id (*)(id, SEL))objc_msgSend)(proxy, dataSel);
                clean_guest_prefs_at_dir(dataURL);
            }
            SEL grpSel = sel_registerName("groupContainerURLs");
            if ([proxy respondsToSelector:grpSel]) {
                NSDictionary *grps = ((id (*)(id, SEL))objc_msgSend)(proxy, grpSel);
                for (NSURL *gURL in grps.allValues) {
                    clean_guest_prefs_at_dir(gURL);
                }
            }
        }
    }

    if (deletedDb == 255) {
        self.statusLabel.text = @"Reset Err: DB Open";
        self.statusLabel.textColor = [UIColor systemRedColor];
    } else {
        self.statusLabel.text = [NSString stringWithFormat:@"Reset KC:%d DB:%d", deletedSec, deletedDb];
        self.statusLabel.textColor = [UIColor systemGreenColor];
    }
}

static int clean_report_logs_internal(void) {
    int removed = 0;
    dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    Class proxyCls = NSClassFromString(@"LSApplicationProxy");
    SEL proxySel = sel_registerName("applicationProxyForIdentifier:");
    if (proxyCls && [proxyCls respondsToSelector:proxySel]) {
        id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, proxySel, @FFVN_BUNDLE_ID);
        SEL dataSel = sel_registerName("dataContainerURL");
        if (proxy && [proxy respondsToSelector:dataSel]) {
            NSURL *dataURL = ((id (*)(id, SEL))objc_msgSend)(proxy, dataSel);
            if (dataURL) {
                NSFileManager *fm = [NSFileManager defaultManager];
                NSArray<NSString *> *relDirs = @[
                    @"tmp",
                    @"Library/Caches/com.crashlytics.data",
                    @"Library/Caches/CrashReporter",
                    @"Library/Caches/com.google.firebase.crashlytics",
                    @"Library/Caches/Bugly",
                    @"Library/Caches/AnoSDK",
                    @"Library/Caches/tss_tmp",
                    @"Library/Caches/MTP",
                    @"Documents/AnoTmp",
                    @"Documents/tss_tmp",
                    @"Library/Application Support/CrashReporter"
                ];
                for (NSString *rel in relDirs) {
                    NSURL *dir = [dataURL URLByAppendingPathComponent:rel];
                    NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:dir includingPropertiesForKeys:nil options:0 error:nil];
                    for (NSURL *item in items) {
                        if ([fm removeItemAtURL:item error:nil]) removed++;
                    }
                }
                NSURL *docs = [dataURL URLByAppendingPathComponent:@"Documents"];
                NSArray<NSURL *> *docItems = [fm contentsOfDirectoryAtURL:docs includingPropertiesForKeys:nil options:0 error:nil];
                for (NSURL *f in docItems) {
                    NSString *ext = f.pathExtension.lowercaseString;
                    NSString *nm  = f.lastPathComponent.lowercaseString;
                    if ([ext isEqualToString:@"log"] || [ext isEqualToString:@"dmp"] ||
                        [nm containsString:@"crash"] || [nm containsString:@"report"] ||
                        [nm containsString:@"tss"] || [nm containsString:@"ano"] || [nm containsString:@"mtp"]) {
                        if ([fm removeItemAtURL:f error:nil]) removed++;
                    }
                }
            }
        }
    }
    return removed;
}

extern "C" void ffvn_auto_clean_logs(void) {
    clean_report_logs_internal();
}

- (void)onCleanLogsTapped {
    int removed = clean_report_logs_internal();
    self.statusLabel.text = [NSString stringWithFormat:@"Logs Cleaned (%d)", removed];
    self.statusLabel.textColor = [UIColor systemGreenColor];
}

- (void)onLockScanCachesTapped {
    int locked = 0;
    dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
    Class proxyCls = NSClassFromString(@"LSApplicationProxy");
    SEL proxySel = sel_registerName("applicationProxyForIdentifier:");
    if (proxyCls && [proxyCls respondsToSelector:proxySel]) {
        id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, proxySel, @FFVN_BUNDLE_ID);
        SEL dataSel = sel_registerName("dataContainerURL");
        if (proxy && [proxy respondsToSelector:dataSel]) {
            NSURL *dataURL = ((id (*)(id, SEL))objc_msgSend)(proxy, dataSel);
            if (dataURL) {
                const char *exePath = [[NSBundle mainBundle].executablePath UTF8String];
                if (exePath && exePath[0] != '\0') {
                    posix_spawnattr_t attr;
                    if (posix_spawnattr_init(&attr) == 0) {
                        posix_spawnattr_set_persona_np(&attr, 99, 1);
                        posix_spawnattr_set_persona_uid_np(&attr, 0);
                        posix_spawnattr_set_persona_gid_np(&attr, 0);
                        pid_t child = 0;
                        const char *dirStr = [dataURL.path UTF8String];
                        char *argv_root[] = { (char *)exePath, (char *)"--lock-telemetry-root", (char *)dirStr, NULL };
                        extern char **environ;
                        if (posix_spawn(&child, exePath, NULL, &attr, argv_root, environ) == 0 && child > 0) {
                            int st = 0;
                            if (waitpid(child, &st, 0) > 0 && WIFEXITED(st)) {
                                locked = WEXITSTATUS(st);
                            }
                        }
                        posix_spawnattr_destroy(&attr);
                    }
                }
            }
        }
    }
    self.statusLabel.text = [NSString stringWithFormat:@"Scan Caches Locked (%d)", locked];
    self.statusLabel.textColor = (locked > 0) ? [UIColor systemGreenColor] : [UIColor systemOrangeColor];
}

- (void)onCopyBlocklistTapped {
    NSString *domains =
        @"api-sdk.datadome.co\n"
        @"crashlyticsreports-pa.googleapis.com\n"
        @"firebase-settings.crashlytics.com\n"
        @"firebaselogging.googleapis.com\n"
        @"logging-pa.googleapis.com\n"
        @"reports.crashlytics.com\n"
        @"update.crashlytics.com\n";
    [UIPasteboard generalPasteboard].string = domains;
    self.statusLabel.text = @"7 Scan Domains Copied";
    self.statusLabel.textColor = [UIColor systemGreenColor];
}

- (void)onVarCleanTapped {
    int cleaned = 0;
    const char *exePath = [[NSBundle mainBundle].executablePath UTF8String];
    if (exePath && exePath[0] != '\0') {
        posix_spawnattr_t attr;
        if (posix_spawnattr_init(&attr) == 0) {
            posix_spawnattr_set_persona_np(&attr, 99, 1);
            posix_spawnattr_set_persona_uid_np(&attr, 0);
            posix_spawnattr_set_persona_gid_np(&attr, 0);
            pid_t child = 0;
            char *argv_root[] = { (char *)exePath, (char *)"--var-clean-root", NULL };
            extern char **environ;
            if (posix_spawn(&child, exePath, NULL, &attr, argv_root, environ) == 0 && child > 0) {
                int st = 0;
                if (waitpid(child, &st, 0) > 0 && WIFEXITED(st)) {
                    cleaned = WEXITSTATUS(st);
                }
            }
            posix_spawnattr_destroy(&attr);
        }
    }
    self.statusLabel.text = [NSString stringWithFormat:@"VarClean Done (%d)", cleaned];
    self.statusLabel.textColor = [UIColor systemGreenColor];
}

@end

extern "C" void hud_panel_init(AppConfig initial_cfg, void (*on_attach_tap)(void)) {
    pthread_mutex_lock(&g_cfg_lock);
    g_cfg = initial_cfg;
    g_attach_cb = on_attach_tap;
    pthread_mutex_unlock(&g_cfg_lock);

    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_hud_window) {
            g_hud_window.hidden = NO;
            ffvn_host_window_systemwide(g_hud_window, 100001.0);
            return;
        }
        CGRect bounds = [UIScreen mainScreen].bounds;
        g_hud_window = [[FFVNPassthroughWindow alloc] initWithFrame:bounds];
        g_hud_window.windowLevel = UIWindowLevelAlert + 101.0;
        g_hud_window.backgroundColor = [UIColor clearColor];

        g_hud_vc = [[FFVNHUDViewController alloc] init];
        g_hud_window.rootViewController = g_hud_vc;
        [g_hud_window makeKeyAndVisible];
        ffvn_start_orientation_observer(^{
            if (g_hud_window && g_hud_vc && g_hud_vc.contentView) {
                ffvn_apply_device_orientation(g_hud_window, g_hud_vc.contentView);
            }
        });
        ffvn_apply_device_orientation(g_hud_window, g_hud_vc.contentView);
        ffvn_host_window_systemwide(g_hud_window, 100001.0);

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            (void)note;
            if (g_hud_window) {
                g_hud_window.hidden = NO;
                ffvn_host_window_systemwide(g_hud_window, 100001.0);
            }
        }];
    });
}

extern "C" AppConfig hud_panel_get_config(void) {
    pthread_mutex_lock(&g_cfg_lock);
    AppConfig copy = g_cfg;
    pthread_mutex_unlock(&g_cfg_lock);
    return copy;
}

extern "C" void hud_panel_set_status(const char *text, bool is_attached) {
    NSString *str = text ? [NSString stringWithUTF8String:text] : @"Standby";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_hud_vc) return;
        g_hud_vc.statusLabel.text = str;
        g_hud_vc.statusLabel.textColor = is_attached ? [UIColor systemGreenColor] : [UIColor systemOrangeColor];
        [g_hud_vc.attachButton setTitle:(is_attached ? @"Detach" : @"Attach to FreeFireVN") forState:UIControlStateNormal];
    });
}
