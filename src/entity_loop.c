// src/entity_loop.c — Reads COW.GamePlay.Player coordinates, HP, & camera matrix via kernel memory
#include "kernel_mem.h"
#include "offsets.h"
#include "types.h"
#include <stdio.h>
#include <string.h>

extern bool      math_world_to_screen(const Matrix4x4 *vp, Vec3 world_pos, float screen_w, float screen_h, Vec2 *out_screen);
extern float     math_vec3_dist(Vec3 a, Vec3 b);
extern Matrix4x4 math_mul_mat4(const Matrix4x4 *a, const Matrix4x4 *b);

typedef struct {
    float tx, ty, tz, tw;
    float qx, qy, qz, qw;
    float sx, sy, sz, sw;
} UnityTrsX;

static Vec3 rotate_vec3_by_quat(float qx, float qy, float qz, float qw, Vec3 v) {
    float tx = 2.0f * (qy * v.z - qz * v.y);
    float ty = 2.0f * (qz * v.x - qx * v.z);
    float tz = 2.0f * (qx * v.y - qy * v.x);

    Vec3 out;
    out.x = v.x + qw * tx + (qy * tz - qz * ty);
    out.y = v.y + qw * ty + (qz * tx - qx * tz);
    out.z = v.z + qw * tz + (qx * ty - qy * tx);
    return out;
}

static bool read_native_transform_pos(const KernelContext *ctx, uint64_t tf_native, Vec3 *out_pos) {
    if (tf_native < 0x100000ULL || !out_pos) return false;

    uint64_t hierarchy = kmem_read_u64(ctx, tf_native + OFF_UNITY_TF_HIERARCHY);
    int32_t  index     = (int32_t)kmem_read_u32(ctx, tf_native + OFF_UNITY_TF_INDEX);
    if (hierarchy < 0x100000ULL || index < 0 || index > 65536) return false;

    uint64_t local_tfs = kmem_read_u64(ctx, hierarchy + OFF_UNITY_HIER_LOCAL_TFS);
    uint64_t parents   = kmem_read_u64(ctx, hierarchy + OFF_UNITY_HIER_PARENTS);
    if (local_tfs < 0x100000ULL || parents < 0x100000ULL) return false;

    UnityTrsX trs;
    if (!kmem_read(ctx, local_tfs + (uint64_t)index * UNITY_TRSX_STRIDE, &trs, sizeof(trs))) {
        return false;
    }

    Vec3 pos = { trs.tx, trs.ty, trs.tz };
    int32_t cur = index;
    for (int hop = 0; hop < 64; hop++) {
        int32_t parent = -1;
        if (!kmem_read(ctx, parents + (uint64_t)cur * sizeof(int32_t), &parent, sizeof(parent))) {
            break;
        }
        if (parent < 0 || parent > 65536 || parent == cur) {
            break;
        }
        UnityTrsX p_trs;
        if (!kmem_read(ctx, local_tfs + (uint64_t)parent * UNITY_TRSX_STRIDE, &p_trs, sizeof(p_trs))) {
            break;
        }
        pos.x *= p_trs.sx;
        pos.y *= p_trs.sy;
        pos.z *= p_trs.sz;
        pos = rotate_vec3_by_quat(p_trs.qx, p_trs.qy, p_trs.qz, p_trs.qw, pos);
        pos.x += p_trs.tx;
        pos.y += p_trs.ty;
        pos.z += p_trs.tz;
        cur = parent;
    }

    *out_pos = pos;
    return true;
}

static bool read_transform_pos(const KernelContext *ctx, uint64_t transform_obj, Vec3 *out_pos) {
    if (transform_obj < 0x100000ULL || !out_pos) return false;
    uint64_t tf_native = kmem_read_u64(ctx, transform_obj + OFF_UNITY_TF_INTERNAL_PTR);
    return read_native_transform_pos(ctx, tf_native, out_pos);
}

static bool read_transform_node_pos(const KernelContext *ctx, uint64_t node_ptr, Vec3 *out_pos) {
    if (node_ptr < 0x100000ULL || !out_pos) return false;
    uint64_t tf_obj = kmem_read_u64(ctx, node_ptr + OFF_TRANSFORM_NODE_TF);
    return read_transform_pos(ctx, tf_obj, out_pos);
}

static bool read_component_pos(const KernelContext *ctx, uint64_t comp_obj, Vec3 *out_pos) {
    if (comp_obj < 0x100000ULL || !out_pos) return false;
    uint64_t comp_native = kmem_read_u64(ctx, comp_obj + OFF_UNITY_OBJ_NATIVE_PTR);
    if (comp_native < 0x100000ULL) return false;
    uint64_t go = kmem_read_u64(ctx, comp_native + OFF_UNITY_COMP_GAMEOBJECT);
    if (go < 0x100000ULL) return false;
    uint64_t comp_arr = kmem_read_u64(ctx, go + OFF_UNITY_GO_COMPONENTS);
    if (comp_arr < 0x100000ULL) return false;
    // Component index 0 of a GameObject is always its native Transform*
    uint64_t tf_native = kmem_read_u64(ctx, comp_arr + 0x08);
    return read_native_transform_pos(ctx, tf_native, out_pos);
}

static uint64_t find_camera_on_gameobject(const KernelContext *ctx, uint64_t go, uint32_t cam_base_id, uint32_t cam_range) {
    if (go < 0x100000ULL || cam_range == 0) return 0;
    uint64_t comp_arr = kmem_read_u64(ctx, go + OFF_UNITY_GO_COMPONENTS);
    uint32_t comp_cnt = kmem_read_u32(ctx, go + OFF_UNITY_GO_COMPONENT_COUNT);
    if (comp_arr < 0x100000ULL || comp_cnt == 0 || comp_cnt > 64) return 0;

    for (uint32_t i = 0; i < comp_cnt; i++) {
        struct {
            int32_t  type_id;
            int32_t  pad;
            uint64_t comp_ptr;
        } entry;
        if (!kmem_read(ctx, comp_arr + (uint64_t)i * sizeof(entry), &entry, sizeof(entry))) break;
        if ((uint32_t)(entry.type_id - (int32_t)cam_base_id) < cam_range && entry.comp_ptr >= 0x100000ULL) {
            return entry.comp_ptr;
        }
    }
    return 0;
}

static uint64_t find_main_camera_from_gom(const KernelContext *ctx, uint32_t cam_base_id, uint32_t cam_range, Vec3 *out_cam_pos) {
    uint64_t gom = kmem_read_u64(ctx, ctx->unity_framework_base + RVA_GAME_OBJECT_MANAGER);
    if (gom < 0x100000ULL) return 0;

    uint64_t buckets = kmem_read_u64(ctx, gom);
    uint32_t mask    = kmem_read_u32(ctx, gom + 0x08);
    if (buckets < 0x100000ULL || mask == 0) return 0;

    // Exact Unity GOM dense_hash_map<int, ListNode> lookup (0x611788)
    uint32_t tag = 5;
    uint32_t h = tag + (tag << 12) + 0x7ED55D16U;
    h = (h ^ (h >> 19)) ^ 0xC761C23CU;
    h = h + (h << 5);
    h = (h + 0xE9F8CC1DU) ^ (0xACCF6200U + (h << 9));
    h = h + (h << 3) + 0xFD7046C5U;
    h = (h ^ (h >> 16)) ^ 0xB55A4F09U;

    uint32_t want_hash = h & 0xFFFFFFFCU;
    uint32_t probe = h & mask;
    uint64_t list_head = 0;
    for (uint32_t step = 0; step < 64; step++) {
        uint64_t entry_addr = buckets + (uint64_t)probe * 3ULL;
        uint32_t eh = kmem_read_u32(ctx, entry_addr + 0x00);
        if (eh == 0xFFFFFFFFU) break;
        if (eh == want_hash) {
            uint32_t etag = kmem_read_u32(ctx, entry_addr + 0x08);
            if (etag == tag) {
                list_head = kmem_read_u64(ctx, entry_addr + 0x10);
                break;
            }
        }
        probe = (probe + 8U) & mask;
    }
    if (list_head < 0x100000ULL) return 0;

    uint64_t node = kmem_read_u64(ctx, list_head + 0x08);
    for (int hop = 0; hop < 32 && node >= 0x100000ULL && node != list_head; hop++) {
        uint64_t go = kmem_read_u64(ctx, node + 0x10);
        uint64_t cam = find_camera_on_gameobject(ctx, go, cam_base_id, cam_range);
        if (cam >= 0x100000ULL) {
            if (out_cam_pos) {
                uint64_t comp_arr = kmem_read_u64(ctx, go + OFF_UNITY_GO_COMPONENTS);
                uint64_t tf_native = (comp_arr >= 0x100000ULL) ? kmem_read_u64(ctx, comp_arr + 0x08) : 0;
                read_native_transform_pos(ctx, tf_native, out_cam_pos);
            }
            return cam;
        }
        node = kmem_read_u64(ctx, node + 0x08);
    }
    return 0;
}

static uint64_t read_datapool_entry(const KernelContext *ctx, uint64_t player_ptr, uint32_t idx, bool *out_is_unsafe) {
    uint64_t pool = kmem_read_u64(ctx, player_ptr + OFF_PLAYER_DATA_POOL);
    if (pool < 0x100000ULL) return 0;
    // PRIDataPoolUnsafe stores m_Owner at +0x70; PRIDataPool stores m_Owner at +0x28
    if (out_is_unsafe) {
        uint64_t owner_unsafe = kmem_read_u64(ctx, pool + 0x70);
        uint64_t owner_safe   = kmem_read_u64(ctx, pool + 0x28);
        *out_is_unsafe = (owner_unsafe == player_ptr) || (owner_safe != player_ptr);
    }
    uint64_t datas = kmem_read_u64(ctx, pool + OFF_DATAPOOL_DATAS);
    if (datas < 0x100000ULL) return 0;
    uint32_t arr_len = kmem_read_u32(ctx, datas + OFF_ARRAY_LENGTH);
    if (idx >= arr_len || arr_len > 1024) return 0;
    uint64_t entry = kmem_read_u64(ctx, datas + OFF_ARRAY_DATA + (uint64_t)idx * 8ULL);
    return (entry >= 0x100000ULL) ? entry : 0;
}

static uint8_t read_datapool_u8(const KernelContext *ctx, uint64_t player_ptr, uint32_t idx) {
    bool is_unsafe = false;
    uint64_t entry = read_datapool_entry(ctx, player_ptr, idx, &is_unsafe);
    if (!entry) return 0;
    uint8_t b = 0;
    uint64_t raw = kmem_read_u64(ctx, entry + OFF_DATAPOOL_ENTRY_VALUE);
    if (is_unsafe || raw >= 0x100000000ULL) {
        if (raw >= 0x100000ULL) {
            kmem_read(ctx, raw, &b, 1);
        }
    } else {
        b = (uint8_t)(raw & 0xFFU);
    }
    return b;
}

static int32_t read_datapool_i32(const KernelContext *ctx, uint64_t player_ptr, uint32_t idx) {
    bool is_unsafe = false;
    uint64_t entry = read_datapool_entry(ctx, player_ptr, idx, &is_unsafe);
    if (!entry) return 0;
    uint64_t raw = kmem_read_u64(ctx, entry + OFF_DATAPOOL_ENTRY_VALUE);
    if (is_unsafe || raw >= 0x100000000ULL) {
        return (raw >= 0x100000ULL) ? (int32_t)kmem_read_u32(ctx, raw) : 0;
    }
    return (int32_t)(raw & 0xFFFFFFFFU);
}

bool entity_read_local_is_sighting(const KernelContext *ctx, uint64_t local_player_ptr) {
    if (!ctx || !ctx->attached || local_player_ptr < 0x100000ULL) return false;
    return (read_datapool_u8(ctx, local_player_ptr, DATAPOOL_IDX_IS_SIGHTING) != 0);
}

static bool read_player_visible(const KernelContext *ctx, uint64_t player_ptr) {
    uint64_t vis_obj = kmem_read_u64(ctx, player_ptr + OFF_PLAYER_VISIBILITY_OBJ);
    if (vis_obj < 0x100000ULL) return true;
    uint32_t mask = kmem_read_u32(ctx, vis_obj + 0x10);
    uint32_t mode = kmem_read_u32(ctx, vis_obj + 0x18);
    return (mode == 1U) ? (mask != 0U) : (mask == 0xFFFFFFFFU);
}

static void read_player_hp(const KernelContext *ctx, uint64_t player_ptr, int32_t *out_hp, int32_t *out_max_hp) {
    *out_hp     = read_datapool_i32(ctx, player_ptr, DATAPOOL_IDX_CUR_HP);
    *out_max_hp = read_datapool_i32(ctx, player_ptr, DATAPOOL_IDX_MAX_HP);
}

bool entity_resolve_frame_pointers(
    const KernelContext *ctx,
    uint64_t *out_local_player,
    uint64_t *out_native_cam,
    Vec3 *out_cam_pos,
    uint64_t *out_player_ptrs,
    uint32_t max_players,
    uint32_t *out_player_count
) {
    if (!ctx || !ctx->attached || !out_local_player || !out_native_cam || !out_cam_pos || !out_player_ptrs || !out_player_count) {
        return false;
    }
    *out_local_player = 0;
    *out_native_cam   = 0;
    *out_player_count = 0;

    uint64_t gf_klass = kmem_read_u64(ctx, ctx->unity_framework_base + RVA_GAMEFACADE_TYPEINFO);
    if (gf_klass < 0x100000ULL) return false;

    uint64_t gf_static = kmem_read_u64(ctx, gf_klass + OFF_IL2CPP_CLASS_STATIC_FIELDS);
    if (gf_static < 0x100000ULL) return false;

    uint64_t match_game = kmem_read_u64(ctx, gf_static + OFF_GAMEFACADE_CURRENT_MATCH);
    if (match_game < 0x100000ULL) {
        match_game = kmem_read_u64(ctx, gf_static + OFF_GAMEFACADE_CURRENT_GAME);
    }
    if (match_game < 0x100000ULL) return false;

    uint64_t match_obj = kmem_read_u64(ctx, match_game + OFF_MATCHGAME_MATCH);
    if (match_obj < 0x100000ULL) return false;

    uint64_t local_player = kmem_read_u64(ctx, match_obj + OFF_MATCH_LOCAL_PLAYER);
    if (local_player < 0x100000ULL) return false;
    *out_local_player = local_player;

    static uint32_t s_cam_base_id = 0;
    static uint32_t s_cam_range   = 0;
    if (s_cam_range == 0) {
        s_cam_base_id = kmem_read_u32(ctx, ctx->unity_framework_base + RVA_UNITY_CAMERA_TYPE + OFF_UNITY_TYPE_BASE_ID);
        s_cam_range   = kmem_read_u32(ctx, ctx->unity_framework_base + RVA_UNITY_CAMERA_TYPE + OFF_UNITY_TYPE_RANGE);
    }
    uint32_t cam_base_id = s_cam_base_id;
    uint32_t cam_range   = s_cam_range;

    // Resolve MainCamera native pointer from LocalPlayer.MainCameraTransform, with GOM tag=5 fallback
    uint64_t cam_tf = kmem_read_u64(ctx, local_player + OFF_PLAYER_MAIN_CAMERA_TF);
    if (cam_tf >= 0x100000ULL) {
        read_transform_pos(ctx, cam_tf, out_cam_pos);
        uint64_t tf_native = kmem_read_u64(ctx, cam_tf + OFF_UNITY_OBJ_NATIVE_PTR);
        uint64_t go = (tf_native >= 0x100000ULL) ? kmem_read_u64(ctx, tf_native + OFF_UNITY_COMP_GAMEOBJECT) : 0;
        *out_native_cam = find_camera_on_gameobject(ctx, go, cam_base_id, cam_range);
    }
    if (*out_native_cam < 0x100000ULL) {
        *out_native_cam = find_main_camera_from_gom(ctx, cam_base_id, cam_range, out_cam_pos);
    }

    // Read Match player dictionary (Dictionary<PlayerID, Player>)
    uint64_t dict = kmem_read_u64(ctx, match_obj + OFF_MATCH_PLAYER_DICT);
    if (dict < 0x100000ULL) return (*out_native_cam >= 0x100000ULL);

    uint64_t entries = kmem_read_u64(ctx, dict + OFF_DICT_ENTRIES);
    int32_t  dict_count = (int32_t)kmem_read_u32(ctx, dict + OFF_DICT_COUNT);
    if (entries < 0x100000ULL || dict_count <= 0) return (*out_native_cam >= 0x100000ULL);

    uint32_t arr_len = kmem_read_u32(ctx, entries + OFF_ARRAY_LENGTH);
    uint32_t scan_limit = (uint32_t)dict_count;
    if (arr_len < scan_limit) scan_limit = arr_len;
    if (scan_limit > 256) scan_limit = 256;

    uint32_t out_i = 0;
    for (uint32_t i = 0; i < scan_limit && out_i < max_players; i++) {
        uint64_t entry_addr = entries + OFF_ARRAY_DATA + (uint64_t)i * DICT_ENTRY_STRIDE;
        int32_t hash_code = (int32_t)kmem_read_u32(ctx, entry_addr + OFF_DICT_ENTRY_HASHCODE);
        if (hash_code < 0) continue;

        uint64_t player_ptr = kmem_read_u64(ctx, entry_addr + OFF_DICT_ENTRY_VALUE);
        if (player_ptr >= 0x100000ULL) {
            out_player_ptrs[out_i++] = player_ptr;
        }
    }
    *out_player_count = out_i;
    return (*out_local_player >= 0x100000ULL);
}

bool entity_read_native_camera_vp(const KernelContext *ctx, uint64_t native_cam, Matrix4x4 *out_vp) {
    if (native_cam < 0x100000ULL || !out_vp) return false;

    Matrix4x4 view_mat, proj_mat;
    if (!kmem_read(ctx, native_cam + OFF_UNITY_CAMERA_VIEW_MATRIX, &view_mat, sizeof(Matrix4x4))) return false;
    if (!kmem_read(ctx, native_cam + OFF_UNITY_CAMERA_PROJ_MATRIX, &proj_mat, sizeof(Matrix4x4))) return false;

    *out_vp = math_mul_mat4(&proj_mat, &view_mat);
    return true;
}

bool entity_read_camera_vp(const KernelContext *ctx, uint64_t camera_obj, Matrix4x4 *out_vp) {
    if (camera_obj < 0x100000ULL || !out_vp) return false;
    uint64_t native_cam = kmem_read_u64(ctx, camera_obj + OFF_UNITY_CAMERA_NATIVE_PTR);
    return entity_read_native_camera_vp(ctx, native_cam, out_vp);
}

static const char *cached_player_nickname(const KernelContext *ctx, uint64_t player_ptr, uint64_t local_player_ptr, bool is_bot) {
    typedef struct {
        uint64_t ptr;
        char     name[64];
    } NickCacheEntry;
    static NickCacheEntry s_cache[64];
    static uint64_t s_last_local = 0;

    if (local_player_ptr != s_last_local) {
        memset(s_cache, 0, sizeof(s_cache));
        s_last_local = local_player_ptr;
    }

    int free_idx = -1;
    for (int i = 0; i < 64; i++) {
        if (s_cache[i].ptr == player_ptr) {
            return s_cache[i].name;
        }
        if (free_idx < 0 && s_cache[i].ptr == 0) {
            free_idx = i;
        }
    }

    int slot = (free_idx >= 0) ? free_idx : (int)(player_ptr & 63U);
    s_cache[slot].ptr = player_ptr;
    s_cache[slot].name[0] = '\0';

    uint64_t nick_ptr = kmem_read_u64(ctx, player_ptr + OFF_PLAYER_ORIGINAL_NICKNAME);
    kmem_read_il2cpp_string(ctx, nick_ptr, s_cache[slot].name, sizeof(s_cache[slot].name));
    if (s_cache[slot].name[0] == '\0') {
        snprintf(s_cache[slot].name, sizeof(s_cache[slot].name), "%s", is_bot ? "BOT" : "PLAYER");
    }
    return s_cache[slot].name;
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
    bool full_bones,
    EntitySnapshot *out_list,
    uint32_t max_out
) {
    if (!ctx || !ctx->attached || !player_ptrs || !out_list) return 0;

    uint8_t local_team = 0;
    int32_t local_tidx = 0;
    if (local_player_ptr >= 0x100000ULL) {
        local_team = read_datapool_u8(ctx, local_player_ptr, DATAPOOL_IDX_TEAM_ID);
        local_tidx = (int32_t)kmem_read_u32(ctx, local_player_ptr + OFF_PLAYER_TEAM_INDEX);
    }

    uint32_t count = 0;
    for (uint32_t i = 0; i < ptr_count && count < max_out; i++) {
        uint64_t p = player_ptrs[i];
        if (p < 0x100000ULL || p == local_player_ptr) continue;

        EntitySnapshot snap;
        memset(&snap, 0, sizeof(snap));
        snap.player_ptr = p;
        uint8_t p_team = read_datapool_u8(ctx, p, DATAPOOL_IDX_TEAM_ID);
        int32_t p_tidx = (int32_t)kmem_read_u32(ctx, p + OFF_PLAYER_TEAM_INDEX);
        snap.team_id = (uint32_t)p_team;
        snap.is_teammate = (local_team >= 1 && p_team == local_team) ||
                           (local_team == 0 && local_tidx > 0 && p_tidx == local_tidx);
        if (snap.is_teammate) continue;

        uint8_t knocked = 0, die_para = 0, is_bot = 0;
        kmem_read(ctx, p + OFF_PLAYER_IS_KNOCKED_BLEED, &knocked, 1);
        kmem_read(ctx, p + OFF_PLAYER_IS_DIEING_PARACHUTE, &die_para, 1);
        kmem_read(ctx, p + OFF_PLAYER_IS_CLIENT_BOT, &is_bot, 1);

        snap.is_knocked = (knocked != 0);
        snap.is_dead    = (die_para != 0);
        snap.is_bot     = (is_bot != 0);
        snap.is_visible = full_bones ? read_player_visible(ctx, p) : true;
        if (snap.is_dead) continue;

        read_player_hp(ctx, p, &snap.hp, &snap.max_hp);
        if (snap.max_hp <= 0 || snap.hp <= 0) {
            snap.is_dead = true;
            continue;
        }

        if (!read_component_pos(ctx, p, &snap.root_pos)) {
            uint64_t tf_obj = kmem_read_u64(ctx, p + OFF_PLAYER_TRANSFORM_OBJ);
            if (!read_transform_pos(ctx, tf_obj, &snap.root_pos)) continue;
        }

        // Skeletal bone lookup: Head (0xA98 -> 0x720); only read Spine/Hips when Aim is active
        bool got_head = read_transform_node_pos(ctx, kmem_read_u64(ctx, p + OFF_PLAYER_HEAD_BONE), &snap.head_pos) ||
                        read_transform_node_pos(ctx, kmem_read_u64(ctx, p + OFF_PLAYER_HEAD_NODE), &snap.head_pos);
        if (!got_head) {
            snap.head_pos = snap.root_pos;
            snap.head_pos.y += snap.is_knocked ? 0.55f : 1.62f;
        }

        if (full_bones) {
            bool got_hip = read_transform_node_pos(ctx, kmem_read_u64(ctx, p + OFF_PLAYER_HIPS_BONE), &snap.hip_pos) ||
                           read_transform_node_pos(ctx, kmem_read_u64(ctx, p + OFF_PLAYER_HIP_NODE), &snap.hip_pos);
            if (!got_hip) {
                snap.hip_pos = snap.root_pos;
                snap.hip_pos.y += snap.is_knocked ? 0.30f : 0.95f;
            }

            bool got_spine = read_transform_node_pos(ctx, kmem_read_u64(ctx, p + OFF_PLAYER_SPINE_BONE), &snap.torso_pos);
            if (!got_spine) {
                snap.torso_pos.x = snap.hip_pos.x + 0.35f * (snap.head_pos.x - snap.hip_pos.x);
                snap.torso_pos.y = snap.hip_pos.y + 0.35f * (snap.head_pos.y - snap.hip_pos.y);
                snap.torso_pos.z = snap.hip_pos.z + 0.35f * (snap.head_pos.z - snap.hip_pos.z);
            }

            snap.neck_pos.x = snap.torso_pos.x + 0.65f * (snap.head_pos.x - snap.torso_pos.x);
            snap.neck_pos.y = snap.torso_pos.y + 0.65f * (snap.head_pos.y - snap.torso_pos.y);
            snap.neck_pos.z = snap.torso_pos.z + 0.65f * (snap.head_pos.z - snap.torso_pos.z);
        }

        snap.distance = math_vec3_dist(local_cam_pos, snap.head_pos);
        if (snap.distance < 0.5f || snap.distance > 450.0f) continue;

        const char *cached_nick = cached_player_nickname(ctx, p, local_player_ptr, snap.is_bot);
        snprintf(snap.nickname, sizeof(snap.nickname), "%s", cached_nick);

        bool ok_root = false, ok_head = false;
        if (vp) {
            ok_root = math_world_to_screen(vp, snap.root_pos, screen_w, screen_h, &snap.screen_root);
            ok_head = math_world_to_screen(vp, snap.head_pos, screen_w, screen_h, &snap.screen_head);
            if (ok_root && ok_head && full_bones) {
                bool ok_n = math_world_to_screen(vp, snap.neck_pos, screen_w, screen_h, &snap.screen_neck);
                bool ok_t = math_world_to_screen(vp, snap.torso_pos, screen_w, screen_h, &snap.screen_torso);
                bool ok_h = math_world_to_screen(vp, snap.hip_pos, screen_w, screen_h, &snap.screen_hips);
                Vec3 sh_pos = {0}, rl_pos = {0};
                if (!read_transform_node_pos(ctx, kmem_read_u64(ctx, p + OFF_PLAYER_SHOULDER_BONE), &sh_pos)) {
                    sh_pos = snap.neck_pos;
                    sh_pos.x += 0.22f;
                }
                if (!read_transform_node_pos(ctx, kmem_read_u64(ctx, p + OFF_PLAYER_RIGHTLEG_BONE), &rl_pos)) {
                    rl_pos = snap.root_pos;
                    rl_pos.x += 0.14f;
                }
                bool ok_s = math_world_to_screen(vp, sh_pos, screen_w, screen_h, &snap.screen_shoulder);
                bool ok_r = math_world_to_screen(vp, rl_pos, screen_w, screen_h, &snap.screen_rleg);
                snap.has_skeleton = (ok_n && ok_t && ok_h && ok_s && ok_r);
            }
        }
        snap.on_screen = (ok_root && ok_head);

        out_list[count++] = snap;
    }
    return count;
}
