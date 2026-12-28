// src/main.mm — FFVN Kernel Instrumentation Entry Point & Native iOS Panel (ARM64 iOS)
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <stdio.h>
#include <unistd.h>
#include <pthread.h>
#include "kernel_mem.h"
#include "offsets.h"
#include "types.h"

extern "C" {
bool     entity_read_camera_vp(const KernelContext *ctx, uint64_t camera_obj, Matrix4x4 *out_vp);
uint32_t entity_collect_frame(
    const KernelContext *ctx,
    const uint64_t *player_ptrs,
    uint32_t ptr_count,
    uint64_t local_player_ptr,
    const Matrix4x4 *vp,
    Vec3 local_cam_pos,
    float screen_w,
    float screen_h,
    EntitySnapshot *out_list,
    uint32_t max_out);

void     aim_ctrl_tick(
    const KernelContext *ctx,
    uint64_t local_player_ptr,
    Vec3 local_cam_pos,
    const EntitySnapshot *entities,
    uint32_t count,
    const AppConfig *cfg,
    float screen_w,
    float screen_h,
    uint64_t now_ms);

uint64_t antiban_now_ms(void);
bool     antiban_verify_unity_header(const KernelContext *ctx);
void     antiban_reset_state(void);

void esp_overlay_init(void);
void esp_overlay_submit(const EntitySnapshot *entities, uint32_t count, AppConfig cfg);
}

static pthread_mutex_t g_state_lock = PTHREAD_MUTEX_INITIALIZER;
static AppConfig       g_cfg;
static KernelContext   g_ctx = {0};
static bool            g_worker_running = false;

static AppConfig default_config(void) {
    AppConfig cfg;
    cfg.esp_enabled       = true;
    cfg.esp_boxes         = true;
    cfg.esp_lines         = true;
    cfg.esp_health        = true;
    cfg.esp_distance      = true;
    cfg.esp_names         = true;
    cfg.aim_enabled       = true;
    cfg.aim_bone          = BONE_HEAD;
    cfg.aim_fov_deg       = 18.0f;
    cfg.aim_smooth        = 5.5f;
    cfg.max_aim_step_deg  = 6.0f;
    cfg.skip_knocked      = true;
    cfg.skip_bots         = false;
    cfg.antiban_clamping  = true;
    cfg.write_interval_ms = 50; // 20 Hz max write cadence
    return cfg;
}

static void start_worker_if_needed(void) {
    pthread_mutex_lock(&g_state_lock);
    if (g_worker_running) {
        pthread_mutex_unlock(&g_state_lock);
        return;
    }
    g_worker_running = true;
    pthread_mutex_unlock(&g_state_lock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        EntitySnapshot snapshots[MAX_ENTITIES];
        uint64_t player_ptrs[MAX_ENTITIES] = {0};
        uint64_t local_player_ptr = 0;
        uint64_t camera_obj = 0;

        CGSize screen = [UIScreen mainScreen].bounds.size;
        float screen_w = (float)screen.width;
        float screen_h = (float)screen.height;

        for (;;) {
            pthread_mutex_lock(&g_state_lock);
            AppConfig cfg = g_cfg;
            KernelContext ctx = g_ctx;
            pthread_mutex_unlock(&g_state_lock);

            if (ctx.attached && camera_obj >= 0x100000ULL) {
                Matrix4x4 vp;
                if (entity_read_camera_vp(&ctx, camera_obj, &vp)) {
                    Vec3 cam_pos = {0, 0, 0};
                    uint32_t count = entity_collect_frame(
                        &ctx, player_ptrs, MAX_ENTITIES, local_player_ptr,
                        &vp, cam_pos, screen_w, screen_h, snapshots, MAX_ENTITIES
                    );
                    esp_overlay_submit(snapshots, count, cfg);
                    aim_ctrl_tick(&ctx, local_player_ptr, cam_pos, snapshots, count, &cfg, screen_w, screen_h, antiban_now_ms());
                }
            }
            usleep(16666); // ~60 Hz cadence
        }
    });
}

@interface FFVNPanelViewController : UIViewController
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *attachButton;
@property (nonatomic, strong) UISegmentedControl *tabs;
@property (nonatomic, strong) UIStackView *espStack;
@property (nonatomic, strong) UIStackView *aimStack;
@property (nonatomic, strong) UIStackView *guardStack;
@end

@implementation FFVNPanelViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:1.0];

    // Centered compact device-fit panel card (310pt wide)
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor colorWithRed:0.11 green:0.14 blue:0.20 alpha:1.0];
    card.layer.cornerRadius = 16.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;
    [self.view addSubview:card];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:310.0]
    ]];

    UIStackView *root = [[UIStackView alloc] init];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 10.0;
    [card addSubview:root];

    [NSLayoutConstraint activateConstraints:@[
        [root.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [root.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
        [root.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [root.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0]
    ]];

    // Header
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.distribution = UIStackViewDistributionEqualSpacing;
    header.alignment = UIStackViewAlignmentCenter;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"FFVN v" FFVN_VERSION;
    title.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor whiteColor];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"Standby";
    self.statusLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    self.statusLabel.textColor = [UIColor systemOrangeColor];

    [header addArrangedSubview:title];
    [header addArrangedSubview:self.statusLabel];
    [root addArrangedSubview:header];

    // Attach Button
    self.attachButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.attachButton.backgroundColor = [UIColor systemBlueColor];
    [self.attachButton setTitle:@"Attach to FreeFireVN" forState:UIControlStateNormal];
    [self.attachButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.attachButton.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.attachButton.layer.cornerRadius = 8.0;
    [self.attachButton.heightAnchor constraintEqualToConstant:34.0].active = YES;
    [self.attachButton addTarget:self action:@selector(onAttachTapped) forControlEvents:UIControlEventTouchUpInside];
    [root addArrangedSubview:self.attachButton];

    // Segmented Tabs
    self.tabs = [[UISegmentedControl alloc] initWithItems:@[@"ESP", @"Aim", @"Guard"]];
    self.tabs.selectedSegmentIndex = 0;
    [self.tabs addTarget:self action:@selector(onTabChanged) forControlEvents:UIControlEventValueChanged];
    [root addArrangedSubview:self.tabs];

    // Tab Stacks
    self.espStack = [self makeSectionStack];
    self.aimStack = [self makeSectionStack];
    self.guardStack = [self makeSectionStack];
    self.aimStack.hidden = YES;
    self.guardStack.hidden = YES;

    [self addToggle:@"ESP Overlay" tag:100 on:g_cfg.esp_enabled to:self.espStack];
    [self addToggle:@"2D Boxes"    tag:101 on:g_cfg.esp_boxes   to:self.espStack];
    [self addToggle:@"Snaplines"   tag:102 on:g_cfg.esp_lines   to:self.espStack];
    [self addToggle:@"Health Bar"  tag:103 on:g_cfg.esp_health  to:self.espStack];
    [self addToggle:@"Distance"    tag:104 on:g_cfg.esp_distance to:self.espStack];
    [self addToggle:@"Nickname"    tag:105 on:g_cfg.esp_names   to:self.espStack];

    [self addToggle:@"Aimbot"      tag:200 on:g_cfg.aim_enabled  to:self.aimStack];
    [self addToggle:@"Skip Knock"  tag:201 on:g_cfg.skip_knocked to:self.aimStack];
    [self addToggle:@"Skip Bot"    tag:202 on:g_cfg.skip_bots    to:self.aimStack];
    [self addSlider:@"FOV (°)"     tag:300 min:2.0f max:45.0f val:g_cfg.aim_fov_deg to:self.aimStack];
    [self addSlider:@"Smooth"      tag:301 min:1.0f max:15.0f val:g_cfg.aim_smooth  to:self.aimStack];

    [self addToggle:@"Angular Clamping" tag:400 on:g_cfg.antiban_clamping to:self.guardStack];
    [self addSlider:@"Write Interval (ms)" tag:401 min:50.0f max:200.0f val:(float)g_cfg.write_interval_ms to:self.guardStack];

    [root addArrangedSubview:self.espStack];
    [root addArrangedSubview:self.aimStack];
    [root addArrangedSubview:self.guardStack];
}

- (UIStackView *)makeSectionStack {
    UIStackView *s = [[UIStackView alloc] init];
    s.axis = UILayoutConstraintAxisVertical;
    s.spacing = 8.0;
    return s;
}

- (void)addToggle:(NSString *)title tag:(NSInteger)tag on:(BOOL)on to:(UIStackView *)stack {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionEqualSpacing;
    row.alignment = UIStackViewAlignmentCenter;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:13.0];
    lbl.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = tag;
    sw.transform = CGAffineTransformMakeScale(0.85, 0.85);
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
    lbl.font = [UIFont systemFontOfSize:12.0];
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

- (void)onTabChanged {
    NSInteger idx = self.tabs.selectedSegmentIndex;
    self.espStack.hidden = (idx != 0);
    self.aimStack.hidden = (idx != 1);
    self.guardStack.hidden = (idx != 2);
}

- (void)onSwitchChanged:(UISwitch *)sw {
    pthread_mutex_lock(&g_state_lock);
    switch (sw.tag) {
        case 100: g_cfg.esp_enabled      = sw.on; break;
        case 101: g_cfg.esp_boxes        = sw.on; break;
        case 102: g_cfg.esp_lines        = sw.on; break;
        case 103: g_cfg.esp_health       = sw.on; break;
        case 104: g_cfg.esp_distance     = sw.on; break;
        case 105: g_cfg.esp_names        = sw.on; break;
        case 200: g_cfg.aim_enabled      = sw.on; break;
        case 201: g_cfg.skip_knocked     = sw.on; break;
        case 202: g_cfg.skip_bots        = sw.on; break;
        case 400: g_cfg.antiban_clamping = sw.on; break;
        default: break;
    }
    pthread_mutex_unlock(&g_state_lock);
}

- (void)onSliderChanged:(UISlider *)sl {
    pthread_mutex_lock(&g_state_lock);
    if (sl.tag == 300) g_cfg.aim_fov_deg = sl.value;
    else if (sl.tag == 301) g_cfg.aim_smooth = sl.value;
    else if (sl.tag == 401) g_cfg.write_interval_ms = (uint32_t)sl.value;
    pthread_mutex_unlock(&g_state_lock);

    UILabel *lbl = (UILabel *)[self.view viewWithTag:sl.tag + 1000];
    if (lbl) {
        NSString *prefix = (sl.tag == 300) ? @"FOV (°)" : (sl.tag == 301 ? @"Smooth" : @"Write Interval (ms)");
        lbl.text = [NSString stringWithFormat:@"%@: %.1f", prefix, sl.value];
    }
}

- (void)onAttachTapped {
    pthread_mutex_lock(&g_state_lock);
    if (g_ctx.attached) {
        kmem_detach(&g_ctx);
        pthread_mutex_unlock(&g_state_lock);
        self.statusLabel.text = @"Detached";
        self.statusLabel.textColor = [UIColor systemOrangeColor];
        [self.attachButton setTitle:@"Attach to FreeFireVN" forState:UIControlStateNormal];
        return;
    }

    KernelContext new_ctx;
    bool ok = kmem_attach(&new_ctx, "FreeFireVN") && antiban_verify_unity_header(&new_ctx);
    if (ok) {
        g_ctx = new_ctx;
        antiban_reset_state();
    } else {
        kmem_detach(&new_ctx);
    }
    pthread_mutex_unlock(&g_state_lock);

    if (ok) {
        self.statusLabel.text = [NSString stringWithFormat:@"PID %d", g_ctx.pid];
        self.statusLabel.textColor = [UIColor systemGreenColor];
        [self.attachButton setTitle:@"Detach" forState:UIControlStateNormal];
    } else {
        self.statusLabel.text = @"Not Found";
        self.statusLabel.textColor = [UIColor systemRedColor];
    }
}

@end

@interface FFVNAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation FFVNAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application;
    (void)launchOptions;

    pthread_mutex_lock(&g_state_lock);
    g_cfg = default_config();
    pthread_mutex_unlock(&g_state_lock);

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[FFVNPanelViewController alloc] init];
    [self.window makeKeyAndVisible];

    esp_overlay_init();
    start_worker_if_needed();
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([FFVNAppDelegate class]));
    }
}
