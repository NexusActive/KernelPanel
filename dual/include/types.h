// include/types.h — Core math, entity, and configuration types (ARM64)
#ifndef FFVN_TYPES_H
#define FFVN_TYPES_H

#include <stdint.h>
#include <stdbool.h>

typedef struct {
    float x;
    float y;
} Vec2;

typedef struct {
    float x;
    float y;
    float z;
} Vec3;

typedef struct {
    float x;
    float y;
    float z;
    float w;
} Vec4;

typedef struct {
    float x;
    float y;
    float z;
    float w;
} Quat;

typedef struct {
    float m[16]; // Column-major 4x4 matrix (UnityEngine.Matrix4x4)
} Matrix4x4;

typedef enum {
    BONE_HEAD  = 0,
    BONE_NECK  = 1,
    BONE_TORSO = 2
} TargetBone;

typedef enum {
    TARGET_CROSSHAIR = 0,
    TARGET_LOW_HP    = 1,
    TARGET_CLOSEST   = 2
} TargetMode;

typedef struct {
    uint64_t player_ptr;
    uint32_t team_id;
    int32_t  hp;
    int32_t  max_hp;
    bool     is_local;
    bool     is_teammate;
    bool     is_dead;
    bool     is_knocked;
    bool     is_bot;
    bool     is_sighting;
    bool     is_visible;
    Vec3     root_pos;
    Vec3     head_pos;
    Vec3     neck_pos;
    Vec3     torso_pos;
    Vec3     hip_pos;
    Vec2     screen_root;
    Vec2     screen_head;
    Vec2     screen_neck;
    Vec2     screen_torso;
    Vec2     screen_hips;
    Vec2     screen_l_shoulder;
    Vec2     screen_l_elbow;
    Vec2     screen_l_hand;
    Vec2     screen_r_shoulder;
    Vec2     screen_r_elbow;
    Vec2     screen_r_hand;
    Vec2     screen_l_knee;
    Vec2     screen_l_foot;
    Vec2     screen_r_knee;
    Vec2     screen_r_foot;
    bool     has_skeleton;
    bool     on_screen;
    float    offscreen_angle;
    float    distance;
    char     nickname[64];
} EntitySnapshot;

#define MAX_ENTITIES 64

typedef struct {
    bool       esp_enabled;
    bool       esp_boxes;
    bool       esp_lines;
    bool       esp_health;
    bool       esp_distance;
    bool       esp_names;
    bool       esp_skeleton;
    bool       esp_count;
    bool       esp_fov_circle;
    bool       esp_alert360;
    bool       esp_corner_box;
    bool       esp_crosshair;
    bool       esp_target_line;
    float      esp_max_dist;
    bool       aim_enabled;
    bool       aim_client;
    bool       aim_silent;
    bool       aim_rage;
    bool       kill_game_aa;
    bool       antiban_max;
    TargetBone aim_bone;
    TargetMode aim_target_mode;
    float      aim_fov_deg;
    float      aim_smooth;
    float      aim_max_dist;
    float      headshot_pct;
    float      max_aim_step_deg;
    float      recoil_delay;
    bool       skip_knocked;
    bool       skip_bots;
    bool       visible_only;
    bool       antiban_clamping;
    bool       aim_ads_only;
    bool       hide_screenshot;
    uint32_t   write_interval_ms;
    uint64_t   locked_target_ptr;
} AppConfig;

#endif // FFVN_TYPES_H
