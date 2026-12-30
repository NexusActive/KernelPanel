// src/dylib_entry.mm — In-game dylib entry point (injected into FreeFireVN)
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include "kernel_mem.h"
#include "hud_panel.h"
#include "offsets.h"
#include "types.h"

@interface FFVNBlockURLProtocol : NSURLProtocol
@end

@implementation FFVNBlockURLProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSString *host = request.URL.host.lowercaseString;
    if (!host) return NO;
    static NSSet<NSString *> *kBlocked = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        kBlocked = [NSSet setWithArray:@[
            @"api-sdk.datadome.co",
            @"crashlyticsreports-pa.googleapis.com",
            @"firebase-settings.crashlytics.com",
            @"firebaselogging.googleapis.com",
            @"logging-pa.googleapis.com",
            @"reports.crashlytics.com",
            @"update.crashlytics.com"
        ]];
    });
    return [kBlocked containsObject:host];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    NSError *err = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotConnectToHost userInfo:nil];
    [self.client URLProtocol:self didFailWithError:err];
}
- (void)stopLoading {}
@end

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
}

static KernelContext g_self_ctx = {0};
static bool g_initialized = false;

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
    cfg.aim_enabled       = false;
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

static uint64_t find_local_unity_base(void) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, "UnityFramework.framework/UnityFramework")) {
            return (uint64_t)_dyld_get_image_header(i);
        }
    }
    return 0;
}

static void on_self_attach(void) {
    [NSURLProtocol registerClass:[FFVNBlockURLProtocol class]];
    g_self_ctx.pid = getpid();
    g_self_ctx.task_port = mach_task_self();
    g_self_ctx.unity_framework_base = find_local_unity_base();
    g_self_ctx.attached = (g_self_ctx.unity_framework_base != 0) && antiban_verify_unity_header(&g_self_ctx);

    if (g_self_ctx.attached) {
        antiban_reset_state();
        hud_panel_set_status("In-Game", true);
    } else {
        hud_panel_set_status("No Unity", false);
    }
}

static void start_ingame_hud(void) {
    if (g_initialized) return;
    g_initialized = true;

    esp_overlay_init();
    hud_panel_init(default_config(), on_self_attach);
    on_self_attach();

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        EntitySnapshot snapshots[MAX_ENTITIES];
        uint64_t player_ptrs[MAX_ENTITIES];

        for (;;) {
            AppConfig cfg = hud_panel_get_config();
            CGSize screen = [UIScreen mainScreen].bounds.size;
            float screen_w = (float)screen.width;
            float screen_h = (float)screen.height;
            if (screen_h > screen_w) {
                float tmp = screen_w;
                screen_w = screen_h;
                screen_h = tmp;
            }

            bool submitted = false;
            if (g_self_ctx.attached) {
                uint64_t local_player_ptr = 0;
                uint64_t native_cam = 0;
                Vec3 cam_pos = {0, 0, 0};
                uint32_t ptr_count = 0;
                Matrix4x4 vp;

                if (entity_resolve_frame_pointers(
                        &g_self_ctx, &local_player_ptr, &native_cam, &cam_pos,
                        player_ptrs, MAX_ENTITIES, &ptr_count) &&
                    entity_read_native_camera_vp(&g_self_ctx, native_cam, &vp)) {
                    uint32_t count = entity_collect_frame(
                        &g_self_ctx, player_ptrs, ptr_count, local_player_ptr,
                        &vp, cam_pos, screen_w, screen_h, (cfg.aim_enabled || cfg.esp_skeleton), snapshots, MAX_ENTITIES
                    );
                    cfg.locked_target_ptr = aim_ctrl_tick(&g_self_ctx, local_player_ptr, cam_pos, snapshots, count, &cfg, screen_w, screen_h, antiban_now_ms());
                    esp_overlay_submit(snapshots, count, cfg);
                    submitted = true;
                }
            }
            if (!submitted) {
                esp_overlay_submit(snapshots, 0, cfg);
            }
            usleep(16666);
        }
    });
}

__attribute__((constructor))
static void ffvn_dylib_init(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        (void)note;
        start_ingame_hud();
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        start_ingame_hud();
    });
}
