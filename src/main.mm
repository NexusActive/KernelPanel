// src/main.mm — FFVN Kernel Instrumentation Entry Point (ARM64 iOS)
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <stdio.h>
#include <unistd.h>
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
}

extern "C" void esp_overlay_init(void);
extern "C" void esp_overlay_submit(const EntitySnapshot *entities, uint32_t count, AppConfig cfg);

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

int main(int argc, char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        KernelContext ctx;
        if (!kmem_attach(&ctx, "FreeFireVN")) {
            fprintf(stderr, "[ffvn] failed to attach to FreeFireVN (requires tfp0/task_for_pid entitlement)\n");
            return 1;
        }

        if (!antiban_verify_unity_header(&ctx)) {
            fprintf(stderr, "[ffvn] UnityFramework Mach-O header check failed at 0x%llx\n", ctx.unity_framework_base);
            kmem_detach(&ctx);
            return 1;
        }

        printf("[ffvn] attached pid=%d UnityFramework=0x%llx (version %s)\n",
               ctx.pid, ctx.unity_framework_base, FFVN_VERSION);

        AppConfig cfg = default_config();
        antiban_reset_state();
        esp_overlay_init();

        CGSize screen = [UIScreen mainScreen].bounds.size;
        float screen_w = (float)screen.width;
        float screen_h = (float)screen.height;

        EntitySnapshot snapshots[MAX_ENTITIES];
        uint64_t player_ptrs[MAX_ENTITIES] = {0};
        uint64_t local_player_ptr = 0;
        uint64_t camera_obj = 0;

        for (;;) {
            // Runtime loop: caller / match-state resolver populates camera_obj, local_player_ptr, player_ptrs
            Matrix4x4 vp;
            if (camera_obj >= 0x100000ULL && entity_read_camera_vp(&ctx, camera_obj, &vp)) {
                Vec3 cam_pos = {0, 0, 0};
                uint32_t count = entity_collect_frame(
                    &ctx, player_ptrs, MAX_ENTITIES, local_player_ptr,
                    &vp, cam_pos, screen_w, screen_h, snapshots, MAX_ENTITIES
                );
                esp_overlay_submit(snapshots, count, cfg);
                aim_ctrl_tick(&ctx, local_player_ptr, cam_pos, snapshots, count, &cfg, screen_w, screen_h, antiban_now_ms());
            }
            usleep(16666); // ~60 Hz frame cadence
        }

        kmem_detach(&ctx);
    }
    return 0;
}
