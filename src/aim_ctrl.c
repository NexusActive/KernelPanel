// src/aim_ctrl.c — FOV-gated smoothed targeting controller with visibility check, bone selection & anti-ban guard
#include "kernel_mem.h"
#include "offsets.h"
#include "types.h"
#include <math.h>

#define RAD2DEG 57.29577951308232f

extern Quat  math_look_rotation(Vec3 from, Vec3 to);
extern Quat  math_nlerp_clamped(Quat cur, Quat target, float t, float max_step_deg);
extern bool  antiban_allow_write(uint64_t now_ms, uint32_t min_interval_ms);
extern bool  antiban_allow_target_switch(uint64_t target_ptr, uint64_t now_ms);
extern float antiban_next_jitter(float scale);
extern bool  entity_read_local_is_sighting(const KernelContext *ctx, uint64_t local_player_ptr);

static const EntitySnapshot *select_best_target(
    const EntitySnapshot *entities,
    uint32_t count,
    const AppConfig *cfg,
    float screen_w,
    float screen_h
) {
    float cx = screen_w * 0.5f;
    float cy = screen_h * 0.5f;
    float max_px_dist = (cfg->aim_fov_deg / 60.0f) * (screen_h * 0.5f);

    const EntitySnapshot *best = NULL;
    float best_score = 1e9f;

    for (uint32_t i = 0; i < count; i++) {
        const EntitySnapshot *e = &entities[i];
        if (!e->on_screen || e->is_dead || e->is_teammate) continue;
        if (cfg->skip_knocked && e->is_knocked) continue;
        if (cfg->skip_bots && e->is_bot) continue;
        if (cfg->visible_only && !e->is_visible) continue;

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

    if (cfg->aim_ads_only && !entity_read_local_is_sighting(ctx, local_player_ptr)) {
        return;
    }

    const EntitySnapshot *target = select_best_target(entities, count, cfg, screen_w, screen_h);
    if (!target) return;

    if (cfg->antiban_clamping) {
        if (!antiban_allow_target_switch(target->player_ptr, now_ms)) return;
        if (!antiban_allow_write(now_ms, cfg->write_interval_ms)) return;
    }

    Vec3 aim_pos = target->head_pos;
    if (cfg->aim_bone == BONE_NECK)       aim_pos = target->neck_pos;
    else if (cfg->aim_bone == BONE_TORSO) aim_pos = target->torso_pos;

    Quat desired = math_look_rotation(local_cam_pos, aim_pos);

    Quat current;
    if (!kmem_read(ctx, local_player_ptr + OFF_PLAYER_AIM_ROTATION_NET, &current, sizeof(Quat))) {
        return;
    }

    float dot = fabsf(current.x * desired.x + current.y * desired.y + current.z * desired.z + current.w * desired.w);
    if (dot > 1.0f) dot = 1.0f;
    float err_deg = 2.0f * acosf(dot) * RAD2DEG;

    // Deadzone: skip unnecessary writes once crosshair is already within 0.35°
    if (cfg->antiban_clamping && err_deg < 0.35f) {
        return;
    }

    float t = (cfg->aim_smooth <= 1.1f) ? 1.0f : (1.0f / cfg->aim_smooth);
    float max_step = cfg->antiban_clamping ? cfg->max_aim_step_deg : 180.0f;

    Quat next_rot = math_nlerp_clamped(current, desired, t, max_step);
    if (cfg->antiban_clamping) {
        // Organic breathing sway + non-periodic micro-humanization
        float sway = sinf((float)now_ms * 0.0045f) * 0.00045f;
        next_rot.x += sway + antiban_next_jitter(0.00055f);
        next_rot.y += antiban_next_jitter(0.00055f);
        float n = sqrtf(next_rot.x * next_rot.x + next_rot.y * next_rot.y + next_rot.z * next_rot.z + next_rot.w * next_rot.w);
        if (n > 1e-6f) {
            next_rot.x /= n; next_rot.y /= n; next_rot.z /= n; next_rot.w /= n;
        }
        kmem_write(ctx, local_player_ptr + OFF_PLAYER_AIM_ROTATION_NET, &next_rot, sizeof(Quat));
    } else {
        kmem_write(ctx, local_player_ptr + OFF_PLAYER_AIM_ROTATION_NET, &next_rot, sizeof(Quat));
        kmem_write(ctx, local_player_ptr + OFF_PLAYER_CURRENT_AIM_ROT, &next_rot, sizeof(Quat));
    }
}
