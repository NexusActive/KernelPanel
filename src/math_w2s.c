// src/math_w2s.c — World-to-Screen projection and 3D aim quaternion math
#include "types.h"
#include <math.h>

#define RAD2DEG 57.29577951308232f
#define DEG2RAD 0.017453292519943295f

bool math_world_to_screen(
    const Matrix4x4 *vp,
    Vec3 world_pos,
    float screen_w,
    float screen_h,
    Vec2 *out_screen
) {
    if (!vp || !out_screen) return false;

    // Unity column-major clip space transform: clip = VP * [x, y, z, 1]
    float clip_x = vp->m[0] * world_pos.x + vp->m[4] * world_pos.y + vp->m[8]  * world_pos.z + vp->m[12];
    float clip_y = vp->m[1] * world_pos.x + vp->m[5] * world_pos.y + vp->m[9]  * world_pos.z + vp->m[13];
    float clip_w = vp->m[3] * world_pos.x + vp->m[7] * world_pos.y + vp->m[11] * world_pos.z + vp->m[15];

    if (clip_w < 0.01f) {
        return false;
    }

    float inv_w = 1.0f / clip_w;
    float ndc_x = clip_x * inv_w;
    float ndc_y = clip_y * inv_w;

    out_screen->x = (screen_w * 0.5f) * (1.0f + ndc_x);
    out_screen->y = (screen_h * 0.5f) * (1.0f - ndc_y);
    return true;
}

float math_vec3_dist(Vec3 a, Vec3 b) {
    float dx = a.x - b.x;
    float dy = a.y - b.y;
    float dz = a.z - b.z;
    return sqrtf(dx * dx + dy * dy + dz * dz);
}

Quat math_look_rotation(Vec3 from, Vec3 to) {
    Vec3 dir = { to.x - from.x, to.y - from.y, to.z - from.z };
    float len = sqrtf(dir.x * dir.x + dir.y * dir.y + dir.z * dir.z);
    if (len < 1e-5f) {
        Quat id = { 0.0f, 0.0f, 0.0f, 1.0f };
        return id;
    }
    dir.x /= len;
    dir.y /= len;
    dir.z /= len;

    float yaw   = atan2f(dir.x, dir.z);
    float pitch = -asinf(fmaxf(-1.0f, fminf(1.0f, dir.y)));

    float cy = cosf(yaw * 0.5f);
    float sy = sinf(yaw * 0.5f);
    float cp = cosf(pitch * 0.5f);
    float sp = sinf(pitch * 0.5f);

    Quat q;
    q.w = cy * cp;
    q.x = cy * sp;
    q.y = sy * cp;
    q.z = -sy * sp;
    return q;
}

Quat math_nlerp_clamped(Quat cur, Quat target, float t, float max_step_deg) {
    float dot = cur.x * target.x + cur.y * target.y + cur.z * target.z + cur.w * target.w;
    if (dot < 0.0f) {
        target.x = -target.x;
        target.y = -target.y;
        target.z = -target.z;
        target.w = -target.w;
        dot = -dot;
    }
    dot = fmaxf(-1.0f, fminf(1.0f, dot));
    float angle_deg = 2.0f * acosf(dot) * RAD2DEG;
    if (angle_deg > max_step_deg && angle_deg > 1e-4f) {
        float max_t = max_step_deg / angle_deg;
        if (t > max_t) t = max_t;
    }

    Quat r;
    r.x = cur.x + t * (target.x - cur.x);
    r.y = cur.y + t * (target.y - cur.y);
    r.z = cur.z + t * (target.z - cur.z);
    r.w = cur.w + t * (target.w - cur.w);
    float n = sqrtf(r.x * r.x + r.y * r.y + r.z * r.z + r.w * r.w);
    if (n > 1e-6f) {
        r.x /= n; r.y /= n; r.z /= n; r.w /= n;
    }
    return r;
}

Matrix4x4 math_mul_mat4(const Matrix4x4 *a, const Matrix4x4 *b) {
    Matrix4x4 out = {0};
    for (int col = 0; col < 4; col++) {
        for (int row = 0; row < 4; row++) {
            out.m[col * 4 + row] =
                a->m[0 * 4 + row] * b->m[col * 4 + 0] +
                a->m[1 * 4 + row] * b->m[col * 4 + 1] +
                a->m[2 * 4 + row] * b->m[col * 4 + 2] +
                a->m[3 * 4 + row] * b->m[col * 4 + 3];
        }
    }
    return out;
}
