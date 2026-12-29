// src/aim_ctrl.c — FOV-gated smoothed targeting controller with angular-velocity clamping
#include "kernel_mem.h"
#include "offsets.h"
#include "types.h"
#include <math.h>

extern Quat math_look_rotation(Vec3 from, Vec3 to);
extern Quat math_nlerp_clamped(Quat cur, Quat target, float t, float max_step_deg);
extern bool antiban_allow_write(uint64_t now_ms, uint32_t min_interval_ms);

static const EntitySnapshot *select_best_target(
    const EntitySnapshot *entities,
    uint32_t count,
    const AppConfig *cfg,
    float screen_w,
    float screen_h
) {
    float cx = screen_w * 0.5f;
    float cy = screen_h * 0.5f;
    // Approximate pixel radius from FOV degrees
    float max_px_dist = (cfg->aim_fov_deg / 60.0f) * (screen_h * 0.5f);

    const EntitySnapshot *best = NULL;
    float best_score = 1e9f;

    for (uint32_t i = 0; i < count; i++) {
        const EntitySnapshot *e = &entities[i];
        if (!e->on_screen || e->is_dead || e->is_teammate) continue;
        if (cfg->skip_knocked && e->is_knocked) continue;
        if (cfg->skip_bots && e->is_bot) continue;

        float dx = e->screen_head.x - cx;
        float dy = e->screen_head.y - cy;
        float px_dist = sqrtf(dx * dx + dy * dy);

        if (px_dist <= max_px_dist && px_dist < best_score) {
            best_score = px_dist;
            best = e;
        }
    }
    return best;
}

void aim_ctrl_tick(
    const KernelContext *ctx,
    uint64_t local_player_ptr,
    Vec3 local_cam_pos,
    const EntitySnapshot *entities,
    uint32_t count,
    const AppConfig *cfg,
    float screen_w,
    float screen_h,
    uint64_t now_ms
) {
    if (!ctx || !ctx->attached || !cfg || !cfg->aim_enabled) return;
    if (local_player_ptr < 0x100000ULL) return;

    const EntitySnapshot *target = select_best_target(entities, count, cfg, screen_w, screen_h);
    if (!target) return;

    if (cfg->antiban_clamping && !antiban_allow_write(now_ms, cfg->write_interval_ms)) {
        return;
    }

    Vec3 aim_pos = (cfg->aim_bone == BONE_HEAD) ? target->head_pos : target->hip_pos;
    Quat desired = math_look_rotation(local_cam_pos, aim_pos);

    Quat current;
    if (!kmem_read(ctx, local_player_ptr + OFF_PLAYER_AIM_ROTATION_NET, &current, sizeof(Quat))) {
        return;
    }

    float smooth = (cfg->aim_smooth < 1.0f) ? 1.0f : cfg->aim_smooth;
    float t = 1.0f / smooth;
    float max_step = cfg->antiban_clamping ? cfg->max_aim_step_deg : 180.0f;

    Quat next_rot = math_nlerp_clamped(current, desired, t, max_step);
    kmem_write(ctx, local_player_ptr + OFF_PLAYER_AIM_ROTATION_NET, &next_rot, sizeof(Quat));
    kmem_write(ctx, local_player_ptr + OFF_PLAYER_CURRENT_AIM_ROT, &next_rot, sizeof(Quat));
}
