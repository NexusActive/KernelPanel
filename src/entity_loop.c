// src/entity_loop.c — Reads COW.GamePlay.Player coordinates & camera matrix via kernel memory
#include "kernel_mem.h"
#include "offsets.h"
#include "types.h"
#include <stdio.h>
#include <string.h>

extern bool      math_world_to_screen(const Matrix4x4 *vp, Vec3 world_pos, float screen_w, float screen_h, Vec2 *out_screen);
extern float     math_vec3_dist(Vec3 a, Vec3 b);
extern Matrix4x4 math_mul_mat4(const Matrix4x4 *a, const Matrix4x4 *b);

static bool read_transform_pos(const KernelContext *ctx, uint64_t transform_obj, Vec3 *out_pos) {
    if (transform_obj < 0x100000ULL || !out_pos) return false;
    uint64_t internal_tf = kmem_read_u64(ctx, transform_obj + OFF_UNITY_TF_INTERNAL_PTR);
    if (internal_tf < 0x100000ULL) return false;
    return kmem_read(ctx, internal_tf + OFF_UNITY_TF_WORLD_POS, out_pos, sizeof(Vec3));
}

bool entity_read_camera_vp(const KernelContext *ctx, uint64_t camera_obj, Matrix4x4 *out_vp) {
    if (camera_obj < 0x100000ULL || !out_vp) return false;
    uint64_t native_cam = kmem_read_u64(ctx, camera_obj + OFF_UNITY_CAMERA_NATIVE_PTR);
    if (native_cam < 0x100000ULL) return false;

    Matrix4x4 view_mat, proj_mat;
    if (!kmem_read(ctx, native_cam + OFF_UNITY_CAMERA_VIEW_MATRIX, &view_mat, sizeof(Matrix4x4))) return false;
    if (!kmem_read(ctx, native_cam + OFF_UNITY_CAMERA_PROJ_MATRIX, &proj_mat, sizeof(Matrix4x4))) return false;

    *out_vp = math_mul_mat4(&proj_mat, &view_mat);
    return true;
}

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
    uint32_t max_out
) {
    if (!ctx || !ctx->attached || !player_ptrs || !out_list || !vp) return 0;

    uint32_t local_team = 0;
    if (local_player_ptr >= 0x100000ULL) {
        local_team = kmem_read_u32(ctx, local_player_ptr + OFF_PLAYER_TEAM_MODE_ID);
    }

    uint32_t count = 0;
    for (uint32_t i = 0; i < ptr_count && count < max_out; i++) {
        uint64_t p = player_ptrs[i];
        if (p < 0x100000ULL || p == local_player_ptr) continue;

        EntitySnapshot snap;
        memset(&snap, 0, sizeof(snap));
        snap.player_ptr = p;
        snap.team_id = kmem_read_u32(ctx, p + OFF_PLAYER_TEAM_MODE_ID);
        snap.is_teammate = (local_team != 0 && snap.team_id == local_team);
        if (snap.is_teammate) continue;

        uint8_t knocked = 0, die_para = 0, is_bot = 0;
        kmem_read(ctx, p + OFF_PLAYER_IS_KNOCKED_BLEED, &knocked, 1);
        kmem_read(ctx, p + OFF_PLAYER_IS_DIEING_PARACHUTE, &die_para, 1);
        kmem_read(ctx, p + OFF_PLAYER_IS_CLIENT_BOT, &is_bot, 1);

        snap.is_knocked = (knocked != 0);
        snap.is_dead    = (die_para != 0);
        snap.is_bot     = (is_bot != 0);
        if (snap.is_dead) continue;

        uint64_t tf_obj = kmem_read_u64(ctx, p + OFF_PLAYER_TRANSFORM_OBJ);
        if (!read_transform_pos(ctx, tf_obj, &snap.root_pos)) continue;

        // Derive head & hip world coordinates relative to root transform
        // (1.65m standing head offset, 0.95m hip offset when bone TF is not invoked RPC-side)
        snap.head_pos = snap.root_pos;
        snap.head_pos.y += snap.is_knocked ? 0.55f : 1.62f;
        snap.hip_pos = snap.root_pos;
        snap.hip_pos.y += snap.is_knocked ? 0.30f : 0.95f;

        snap.distance = math_vec3_dist(local_cam_pos, snap.head_pos);
        if (snap.distance > 450.0f) continue;

        uint64_t nick_ptr = kmem_read_u64(ctx, p + OFF_PLAYER_ORIGINAL_NICKNAME);
        kmem_read_il2cpp_string(ctx, nick_ptr, snap.nickname, sizeof(snap.nickname));
        if (snap.nickname[0] == '\0') {
            snprintf(snap.nickname, sizeof(snap.nickname), "%s", snap.is_bot ? "BOT" : "PLAYER");
        }

        bool ok_root = math_world_to_screen(vp, snap.root_pos, screen_w, screen_h, &snap.screen_root);
        bool ok_head = math_world_to_screen(vp, snap.head_pos, screen_w, screen_h, &snap.screen_head);
        snap.on_screen = (ok_root && ok_head);

        out_list[count++] = snap;
    }
    return count;
}
