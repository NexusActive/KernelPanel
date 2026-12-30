// src/main.mm — FFVN Kernel Instrumentation Standalone App Entry (ARM64 iOS)
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#include <stdio.h>
#include <unistd.h>
#include <pthread.h>
#include <string.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sqlite3.h>
#include "kernel_mem.h"
#include "hud_panel.h"
#include "offsets.h"
#include "types.h"

extern "C" {
bool     entity_resolve_frame_pointers(
    const KernelContext *ctx,
    uint64_t *out_local_player,
    uint64_t *out_native_cam,
    Vec3 *out_cam_pos,
    uint64_t *out_player_ptrs,
    uint32_t max_players,
    uint32_t *out_player_count);
bool     entity_read_native_camera_vp(const KernelContext *ctx, uint64_t native_cam, Matrix4x4 *out_vp);
uint32_t entity_collect_frame(
    const KernelContext *ctx,
    const uint64_t *player_ptrs,
    uint32_t ptr_count,
    uint64_t local_player_ptr,
    const Matrix4x4 *vp,
    Vec3 local_cam_pos,
    float screen_w,
    float screen_h,
    bool full_bones,
    EntitySnapshot *out_list,
    uint32_t max_out);

uint64_t aim_ctrl_tick(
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
void ffvn_auto_clean_logs(void);
}

static pthread_mutex_t g_ctx_lock = PTHREAD_MUTEX_INITIALIZER;
static KernelContext   g_ctx = {0};
static bool            g_worker_running = false;
static AVAudioPlayer  *g_keepalive_player = nil;

static void start_background_keepalive(void) {
    if (g_keepalive_player) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:nil];
    [session setActive:YES error:nil];

    // Minimal 1-second 8kHz mono 16-bit PCM silent WAV header + zeroed samples
    uint32_t sampleRate = 8000;
    uint32_t numSamples = 8000;
    uint32_t dataSize   = numSamples * 2;
    uint32_t riffSize   = 36 + dataSize;
    NSMutableData *wav  = [NSMutableData dataWithLength:44 + dataSize];
    uint8_t *b = (uint8_t *)wav.mutableBytes;
    memcpy(b + 0, "RIFF", 4);
    memcpy(b + 4, &riffSize, 4);
    memcpy(b + 8, "WAVEfmt ", 8);
    uint32_t fmtSize = 16; uint16_t pcm = 1; uint16_t ch = 1;
    uint32_t byteRate = sampleRate * 2; uint16_t align = 2; uint16_t bps = 16;
    memcpy(b + 16, &fmtSize, 4);
    memcpy(b + 20, &pcm, 2);
    memcpy(b + 22, &ch, 2);
    memcpy(b + 24, &sampleRate, 4);
    memcpy(b + 28, &byteRate, 4);
    memcpy(b + 32, &align, 2);
    memcpy(b + 34, &bps, 2);
    memcpy(b + 36, "data", 4);
    memcpy(b + 40, &dataSize, 4);

    g_keepalive_player = [[AVAudioPlayer alloc] initWithData:wav error:nil];
    g_keepalive_player.numberOfLoops = -1;
    g_keepalive_player.volume = 0.0f;
    [g_keepalive_player prepareToPlay];
    [g_keepalive_player play];
}

static AppConfig default_config(void) {
    AppConfig cfg;
    cfg.esp_enabled       = true;
    cfg.esp_boxes         = true;
    cfg.esp_lines         = true;
    cfg.esp_health        = true;
    cfg.esp_distance      = true;
    cfg.esp_names         = true;
    cfg.esp_skeleton      = true;
    cfg.esp_count         = true;
    cfg.esp_fov_circle    = true;
    cfg.esp_alert360      = true;
    cfg.esp_corner_box    = false;
    cfg.esp_crosshair     = false;
    cfg.esp_target_line   = true;
    cfg.esp_max_dist      = 250.0f;
    cfg.aim_enabled       = false; // Safe read-only ESP by default; enable in Aim tab
    cfg.aim_client        = true;
    cfg.aim_silent        = false;
    cfg.aim_rage          = false;
    cfg.kill_game_aa      = false;
    cfg.antiban_max       = true;
    cfg.aim_bone          = BONE_NECK;
    cfg.aim_target_mode   = TARGET_CROSSHAIR;
    cfg.aim_fov_deg       = 15.0f;
    cfg.aim_smooth        = 1.4f;
    cfg.aim_max_dist      = 200.0f;
    cfg.headshot_pct      = 100.0f;
    cfg.max_aim_step_deg  = 16.0f;
    cfg.recoil_delay      = 0.0f;
    cfg.skip_knocked      = true;
    cfg.skip_bots         = false;
    cfg.visible_only      = true;
    cfg.antiban_clamping  = true;
    cfg.aim_ads_only      = false;
    cfg.hide_screenshot   = false;
    cfg.write_interval_ms = 16;
    cfg.locked_target_ptr = 0;
    return cfg;
}

static void on_attach_toggle(void) {
    pthread_mutex_lock(&g_ctx_lock);
    if (g_ctx.attached) {
        kmem_detach(&g_ctx);
        pthread_mutex_unlock(&g_ctx_lock);
        hud_panel_set_status("Detached", false);
        return;
    }

    KernelContext new_ctx;
    bool ok = kmem_attach(&new_ctx, "FreeFireVN") && antiban_verify_unity_header(&new_ctx);
    if (ok) {
        g_ctx = new_ctx;
        antiban_reset_state();
        ffvn_auto_clean_logs();
        char buf[32];
        snprintf(buf, sizeof(buf), "PID %d", g_ctx.pid);
        pthread_mutex_unlock(&g_ctx_lock);
        hud_panel_set_status(buf, true);
    } else {
        kmem_detach(&new_ctx);
        pthread_mutex_unlock(&g_ctx_lock);
        hud_panel_set_status("Not Found", false);
    }
}

static void start_worker_if_needed(void) {
    pthread_mutex_lock(&g_ctx_lock);
    if (g_worker_running) {
        pthread_mutex_unlock(&g_ctx_lock);
        return;
    }
    g_worker_running = true;
    pthread_mutex_unlock(&g_ctx_lock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        EntitySnapshot snapshots[MAX_ENTITIES];
        uint64_t player_ptrs[MAX_ENTITIES];
        uint32_t frame_tick = 0;
        uint32_t lobby_ticks = 0;

        for (;;) {
            frame_tick++;
            pthread_mutex_lock(&g_ctx_lock);
            KernelContext ctx = g_ctx;
            pthread_mutex_unlock(&g_ctx_lock);

            AppConfig cfg = hud_panel_get_config();
            bool any_active = (cfg.esp_enabled || cfg.aim_enabled);

            // Release task port when all features are off so no Mach port stays open
            if (!any_active && ctx.attached) {
                pthread_mutex_lock(&g_ctx_lock);
                kmem_detach(&g_ctx);
                ctx = g_ctx;
                pthread_mutex_unlock(&g_ctx_lock);
                hud_panel_set_status("Idle (Safe)", false);
            }

            // Auto-attach every ~2.0s only when at least one feature is enabled
            if (any_active && !ctx.attached && (frame_tick % 60 == 1)) {
                KernelContext new_ctx;
                if (kmem_attach(&new_ctx, "FreeFireVN") && antiban_verify_unity_header(&new_ctx)) {
                    pthread_mutex_lock(&g_ctx_lock);
                    g_ctx = new_ctx;
                    ctx = g_ctx;
                    pthread_mutex_unlock(&g_ctx_lock);
                    antiban_reset_state();
                    ffvn_auto_clean_logs();
                    lobby_ticks = 0;
                    char buf[32];
                    snprintf(buf, sizeof(buf), "PID %d", ctx.pid);
                    hud_panel_set_status(buf, true);
                } else {
                    kmem_detach(&new_ctx);
                }
            }

            CGSize screen = [UIScreen mainScreen].bounds.size;
            float screen_w = (float)screen.width;
            float screen_h = (float)screen.height;
            if (screen_h > screen_w) {
                float tmp = screen_w;
                screen_w = screen_h;
                screen_h = tmp;
            }

            bool submitted = false;
            if (any_active && ctx.attached) {
                uint64_t local_player_ptr = 0;
                uint64_t native_cam = 0;
                Vec3 cam_pos = {0, 0, 0};
                uint32_t ptr_count = 0;
                Matrix4x4 vp;
                bool has_vp = false;

                if (entity_resolve_frame_pointers(
                        &ctx, &local_player_ptr, &native_cam, &cam_pos,
                        player_ptrs, MAX_ENTITIES, &ptr_count)) {
                    lobby_ticks = 0;
                    if (native_cam >= 0x100000ULL) {
                        has_vp = entity_read_native_camera_vp(&ctx, native_cam, &vp);
                    }
                    uint32_t count = entity_collect_frame(
                        &ctx, player_ptrs, ptr_count, local_player_ptr,
                        has_vp ? &vp : NULL, cam_pos, screen_w, screen_h,
                        (cfg.aim_enabled || cfg.esp_skeleton), snapshots, MAX_ENTITIES
                    );
                    if (has_vp && (cfg.aim_enabled || cfg.kill_game_aa)) {
                        cfg.locked_target_ptr = aim_ctrl_tick(&ctx, local_player_ptr, cam_pos, snapshots, count, &cfg, screen_w, screen_h, antiban_now_ms());
                    } else {
                        cfg.locked_target_ptr = 0;
                    }
                    esp_overlay_submit(snapshots, count, cfg);
                    if (frame_tick % 30 == 0) {
                        char sbuf[48];
                        snprintf(sbuf, sizeof(sbuf), "PID %d P:%u E:%u %s", ctx.pid, ptr_count, count, has_vp ? "CAM" : "NoCam");
                        hud_panel_set_status(sbuf, true);
                    }
                    if (cfg.antiban_max && (frame_tick % 300 == 0)) {
                        ffvn_auto_clean_logs();
                    }
                    submitted = true;
                } else {
                    lobby_ticks++;
                    if (lobby_ticks == 1) {
                        ffvn_auto_clean_logs();
                    }
                    // Release task_port while idle in lobby (>3s) so no Mach port stays open during lobby scans
                    if (lobby_ticks > 90) {
                        pthread_mutex_lock(&g_ctx_lock);
                        kmem_detach(&g_ctx);
                        pthread_mutex_unlock(&g_ctx_lock);
                        hud_panel_set_status("Standby (Lobby)", false);
                    } else if (frame_tick % 30 == 0) {
                        char sbuf[48];
                        snprintf(sbuf, sizeof(sbuf), "PID %d (Lobby)", ctx.pid);
                        hud_panel_set_status(sbuf, true);
                    }
                }
            }
            if (!submitted) {
                esp_overlay_submit(snapshots, 0, cfg);
            }
            // Pace read-only ESP at ~30 Hz + randomized jitter to avoid fixed-frequency read signatures
            uint32_t base_us = cfg.aim_enabled ? 16666U : 33333U;
            usleep(base_us + arc4random_uniform(6000U));
        }
    });
}

@interface FFVNMainDashboardVC : UIViewController
@property (nonatomic, strong) UILabel *infoLabel;
@end

@implementation FFVNMainDashboardVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.09 blue:0.16 alpha:1.0];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"DisplayMetrics Dual";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:22.0 weight:UIFontWeightBold];
    title.textAlignment = NSTextAlignmentCenter;

    UILabel *ver = [[UILabel alloc] init];
    ver.text = [NSString stringWithFormat:@"iOS %@ • FFVN v1.135.1", [UIDevice currentDevice].systemVersion];
    ver.textColor = [UIColor colorWithRed:0.22 green:0.74 blue:0.97 alpha:1.0];
    ver.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    ver.textAlignment = NSTextAlignmentCenter;

    self.infoLabel = [[UILabel alloc] init];
    self.infoLabel.text = @"Overlay initialized. If running via TrollStore, tap the floating DM button in FreeFireVN.\n\nOn jailed iOS 27.x without task_for_pid, inject FFVNInGame.dylib into ffvn.ipa.";
    self.infoLabel.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.infoLabel.font = [UIFont systemFontOfSize:13.0];
    self.infoLabel.numberOfLines = 0;
    self.infoLabel.textAlignment = NSTextAlignmentCenter;

    UIButton *attachBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    attachBtn.backgroundColor = [UIColor colorWithRed:0.14 green:0.55 blue:0.92 alpha:1.0];
    [attachBtn setTitle:@"Attach to FreeFireVN" forState:UIControlStateNormal];
    [attachBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    attachBtn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    attachBtn.layer.cornerRadius = 10.0;
    [attachBtn.heightAnchor constraintEqualToConstant:42.0].active = YES;
    [attachBtn addTarget:self action:@selector(onAttachTap) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, ver, self.infoLabel, attachBtn]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:28.0],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-28.0]
    ]];
}

- (void)onAttachTap {
    on_attach_toggle();
    pthread_mutex_lock(&g_ctx_lock);
    bool att = g_ctx.attached;
    pid_t pid = g_ctx.pid;
    pthread_mutex_unlock(&g_ctx_lock);
    self.infoLabel.text = att
        ? [NSString stringWithFormat:@"Attached to FreeFireVN (PID %d)", pid]
        : @"Attach failed (FreeFireVN not running or task_for_pid restricted on this iOS).";
}
@end

@interface FFVNAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation FFVNAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application;
    (void)launchOptions;

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[FFVNMainDashboardVC alloc] init];
    [self.window makeKeyAndVisible];

    esp_overlay_init();
    hud_panel_init(default_config(), on_attach_toggle);
    start_background_keepalive();
    start_worker_if_needed();
    return YES;
}

@end

static void kill_proc_root(const char *proc_name) {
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

static int reset_guest_keychain_as_root(void) {
    kill_proc_root("FreeFireVN");
    int deleted = 0;
    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2("/var/Keychains/keychain-2.db", &db, SQLITE_OPEN_READWRITE, NULL);
    if (rc != SQLITE_OK || !db) {
        return 255; // Signal open failure
    }
    const char *sql1 =
        "DELETE FROM genp WHERE agrp LIKE '%8QUD5J6Y6L%' OR agrp LIKE '%garena%' OR agrp LIKE '%ffvn%' "
        "OR svce LIKE '%Garena%' OR svce LIKE '%ffvn%' OR svce LIKE '%Guest%' "
        "OR acct LIKE '%Guest%' OR acct LIKE '%garena%';";
    const char *sql2 =
        "DELETE FROM inet WHERE agrp LIKE '%8QUD5J6Y6L%' OR agrp LIKE '%garena%' OR agrp LIKE '%ffvn%';";
    if (sqlite3_exec(db, sql1, NULL, NULL, NULL) == SQLITE_OK) {
        deleted += sqlite3_changes(db);
    }
    if (sqlite3_exec(db, sql2, NULL, NULL, NULL) == SQLITE_OK) {
        deleted += sqlite3_changes(db);
    }
    sqlite3_wal_checkpoint_v2(db, NULL, SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
    sqlite3_close(db);

    // Restart securityd & cfprefsd so they drop cached guest Keychain & plist entries
    kill_proc_root("securityd");
    kill_proc_root("cfprefsd");
    return (deleted > 250) ? 250 : deleted;
}

static int lock_telemetry_caches_as_root(const char *data_dir) {
    if (!data_dir || data_dir[0] == '\0') return 0;
    @autoreleasepool {
        NSString *base = [NSString stringWithUTF8String:data_dir];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *relDirs = @[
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
        int locked = 0;
        for (NSString *rel in relDirs) {
            NSString *full = [base stringByAppendingPathComponent:rel];
            [fm removeItemAtPath:full error:nil];
            [fm createDirectoryAtPath:full withIntermediateDirectories:YES attributes:nil error:nil];
            const char *cpath = [full fileSystemRepresentation];
            if (chown(cpath, 0, 0) == 0 && chmod(cpath, 0555) == 0) {
                locked++;
            }
        }
        return locked;
    }
}

static int var_clean_as_root(void) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *blacklist = @[
            @"jb", @"stash", @"alternatives", @"ap", @"apt", @"bin", @"bzip2",
            @"cache", @"dpkg", @"etc", @"gzip", @"local", @"lib", @"Lib",
            @"libexec", @"Library", @"LIY", @"Liy", @"newuser", @"opt",
            @"private", @"sbin", @"sh", @"share", @"ssh", @"sudo", @"usr", @"var", @"zsh"
        ];
        int cleaned = 0;
        for (NSString *name in blacklist) {
            NSString *p = [@"/var" stringByAppendingPathComponent:name];
            if ([fm fileExistsAtPath:p] && [fm removeItemAtPath:p error:nil]) {
                cleaned++;
            }
        }
        return cleaned;
    }
}

int main(int argc, char *argv[]) {
    if (argc >= 2 && strcmp(argv[1], "--reset-guest-root") == 0) {
        return reset_guest_keychain_as_root();
    }
    if (argc >= 3 && strcmp(argv[1], "--lock-telemetry-root") == 0) {
        return lock_telemetry_caches_as_root(argv[2]);
    }
    if (argc >= 2 && strcmp(argv[1], "--var-clean-root") == 0) {
        return var_clean_as_root();
    }
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([FFVNAppDelegate class]));
    }
}
