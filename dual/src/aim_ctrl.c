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
        if (cfg->aim_max_dist > 1.0f && e->distance > cfg->aim_max_dist) continue;
        if (cfg->skip_knocked && e->is_knocked) continue;
        if (cfg->skip_bots && e->is_bot) continue;
        if (cfg->visible_only && !e->is_visible) continue;

        Vec2 bone_pt = e->screen_head;
        if (cfg->aim_bone == BONE_NECK && e->has_skeleton)       bone_pt = e->screen_neck;
        else if (cfg->aim_bone == BONE_TORSO && e->has_skeleton) bone_pt = e->screen_torso;
        float dx = bone_pt.x - cx;
        float dy = bone_pt.y - cy;
        float px_dist = sqrtf(dx * dx + dy * dy);

        float score = px_dist;
        if (cfg->aim_target_mode == TARGET_LOW_HP) {
            score = (float)e->hp + px_dist * 0.01f;
        } else if (cfg->aim_target_mode == TARGET_CLOSEST) {
            score = e->distance + px_dist * 0.01f;
        }

        if (px_dist <= max_px_dist && score < best_score) {
            best_score = score;
            best = e;
        }
    }
    return best;
}

uint64_t aim_ctrl_tick(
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
    static uint64_t s_engage_ms = 0;
    static float    s_last_fire_t = -1.0f;
    static uint64_t s_last_fire_ms = 0;
    static uint64_t s_last_local_ptr = 0;

    static uint64_t s_last_aa_killed_ptr = 0;
    if (local_player_ptr >= 0x100000ULL && cfg && cfg->kill_game_aa && s_last_aa_killed_ptr != local_player_ptr) {
        int32_t aa_off = 2; // COW.EAimAssist::AllOff
        if (kmem_write(ctx, local_player_ptr + OFF_PLAYER_AIM_ASSIST, &aa_off, sizeof(aa_off))) {
            s_last_aa_killed_ptr = local_player_ptr;
        }
    }

    if (!ctx || !ctx->attached || !cfg || !cfg->aim_enabled) {
        s_engage_ms = 0;
        return 0;
    }
    if (local_player_ptr < 0x100000ULL) {
        s_engage_ms = 0;
        return 0;
    }
    if (local_player_ptr != s_last_local_ptr) {
        s_last_local_ptr = local_player_ptr;
        s_last_fire_t = -1.0f;
        s_last_fire_ms = 0;
    }

    bool is_sighting = entity_read_local_is_sighting(ctx, local_player_ptr);
    float fire_t = 0.0f;
    if (kmem_read(ctx, local_player_ptr + OFF_PLAYER_LAST_FIRE_TIME, &fire_t, sizeof(float))) {
        if (s_last_fire_t >= 0.0f && fire_t > s_last_fire_t) {
            s_last_fire_ms = now_ms;
        }
        s_last_fire_t = fire_t;
    }
    bool is_firing = (s_last_fire_ms != 0 && (now_ms - s_last_fire_ms) < 400ULL);

    // Anti-ban engage gate (skipped in Rage mode): only write while scoping (ADS) or actively firing
    if (!cfg->aim_rage) {
        if (cfg->aim_ads_only) {
            if (!is_sighting) {
                s_engage_ms = 0;
                return 0;
            }
        } else if (!is_sighting && !is_firing) {
            s_engage_ms = 0;
            return 0;
        }
    }

    const EntitySnapshot *target = select_best_target(entities, count, cfg, screen_w, screen_h);
    if (!target) {
        s_engage_ms = 0;
        return 0;
    }

    if (s_engage_ms == 0) {
        s_engage_ms = now_ms;
    }
    float rdelay = cfg->recoil_delay;
    if (rdelay < 0.0f) rdelay = 0.0f;
    if (rdelay > 1.0f) rdelay = 1.0f;
    if (!cfg->aim_rage && (now_ms - s_engage_ms < (uint64_t)(rdelay * 1000.0f))) {
        return target->player_ptr;
    }

    if (!cfg->aim_rage && !antiban_allow_target_switch(target->player_ptr, now_ms)) return target->player_ptr;
    if (!antiban_allow_write(now_ms, cfg->aim_rage ? 8 : cfg->write_interval_ms)) return target->player_ptr;

    Vec3 aim_pos = target->head_pos;
    if (cfg->aim_bone == BONE_NECK) {
        aim_pos = target->neck_pos;
    } else if (cfg->aim_bone == BONE_TORSO) {
        aim_pos = target->torso_pos;
    } else if (cfg->headshot_pct < 99.5f) {
        uint32_t roll = (uint32_t)((target->player_ptr ^ (now_ms / 700ULL)) * 2654435761U) % 100U;
        if ((float)roll >= cfg->headshot_pct) {
            aim_pos = target->torso_pos;
        }
    }

    Quat desired = math_look_rotation(local_cam_pos, aim_pos);

    uint64_t read_off = cfg->aim_client ? OFF_PLAYER_CURRENT_AIM_ROT : OFF_PLAYER_AIM_ROTATION_NET;
    Quat current;
    if (!kmem_read(ctx, local_player_ptr + read_off, &current, sizeof(Quat))) {
        return target->player_ptr;
    }

    float dot = fabsf(current.x * desired.x + current.y * desired.y + current.z * desired.z + current.w * desired.w);
    if (dot > 1.0f) dot = 1.0f;
    float err_deg = 2.0f * acosf(dot) * RAD2DEG;

    // Deadzone & sanity cap
    if (err_deg < 0.25f || err_deg > 60.0f) {
        return target->player_ptr;
    }

    float t = cfg->aim_rage ? 0.96f : ((cfg->aim_smooth <= 1.2f) ? 0.92f : (1.0f / cfg->aim_smooth));
    float max_step = cfg->aim_rage ? 35.0f : ((cfg->max_aim_step_deg > 0.5f && cfg->max_aim_step_deg <= 25.0f) ? cfg->max_aim_step_deg : 16.0f);
    if (!cfg->aim_rage && (cfg->antiban_clamping || cfg->antiban_max) && max_step > 20.0f) {
        max_step = 20.0f;
    }

    Quat next_rot = math_nlerp_clamped(current, desired, t, max_step);
    // Always-on organic breathing sway + non-periodic micro-humanization in Legit mode
    if (!cfg->aim_rage) {
        float sway = sinf((float)now_ms * 0.0045f) * 0.00045f;
        next_rot.x += sway + antiban_next_jitter(0.00055f);
        next_rot.y += antiban_next_jitter(0.00055f);
        float n = sqrtf(next_rot.x * next_rot.x + next_rot.y * next_rot.y + next_rot.z * next_rot.z + next_rot.w * next_rot.w);
        if (n > 1e-6f) {
            next_rot.x /= n; next_rot.y /= n; next_rot.z /= n; next_rot.w /= n;
        }
    }

    // AIM CLIENT writes local camera/aim rotation (0x1C94); AIM SILENT writes net rotation (0x68C)
    if (cfg->aim_client) {
        kmem_write(ctx, local_player_ptr + OFF_PLAYER_CURRENT_AIM_ROT, &next_rot, sizeof(Quat));
    }
    if (cfg->aim_silent || !cfg->aim_client || is_firing || is_sighting) {
        kmem_write(ctx, local_player_ptr + OFF_PLAYER_AIM_ROTATION_NET, &next_rot, sizeof(Quat));
    }
    return target->player_ptr;
}
