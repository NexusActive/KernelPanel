// src/integrity_guard.c — Anti-ban rate limiter, target-switch delay, humanization PRNG, and Mach-O hygiene
#include "kernel_mem.h"
#include "offsets.h"
#include <stdint.h>
#include <stdbool.h>
#include <mach/mach_time.h>

static uint64_t g_last_write_ms   = 0;
static uint64_t g_last_target_ptr = 0;
static uint64_t g_switch_until_ms = 0;
static uint32_t g_prng_state      = 0x6D2B79F5U;

static uint32_t next_rand_u32(void) {
    uint32_t x = g_prng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    g_prng_state = x;
    return x;
}

uint64_t antiban_now_ms(void) {
    static mach_timebase_info_data_t tb = {0};
    if (tb.denom == 0) {
        mach_timebase_info(&tb);
    }
    uint64_t ns = (mach_absolute_time() * tb.numer) / tb.denom;
    return ns / 1000000ULL;
}

bool antiban_allow_write(uint64_t now_ms, uint32_t min_interval_ms) {
    uint32_t base_ms = (min_interval_ms < 16) ? 16 : min_interval_ms;
    // Add 0..8ms non-periodic jitter so memory writes do not occur on a fixed timer
    uint32_t jitter_ms = next_rand_u32() % 9U;
    if (now_ms - g_last_write_ms < (uint64_t)(base_ms + jitter_ms)) {
        return false;
    }
    g_last_write_ms = now_ms;
    return true;
}

bool antiban_allow_target_switch(uint64_t target_ptr, uint64_t now_ms) {
    if (target_ptr != g_last_target_ptr) {
        if (g_last_target_ptr != 0) {
            // 150-210ms human reaction pause before locking onto a new target
            g_switch_until_ms = now_ms + 150ULL + (next_rand_u32() % 61U);
        }
        g_last_target_ptr = target_ptr;
    }
    return (now_ms >= g_switch_until_ms);
}

float antiban_next_jitter(float scale) {
    int32_t r = (int32_t)(next_rand_u32() & 0xFFFFU) - 32768;
    return ((float)r / 32768.0f) * scale;
}

bool antiban_verify_unity_header(const KernelContext *ctx) {
    if (!ctx || !ctx->attached || ctx->unity_framework_base == 0) return false;
    // Verify MH_MAGIC_64 (0xFEEDFACF) at UnityFramework base before any offset access
    uint32_t magic = kmem_read_u32(ctx, ctx->unity_framework_base);
    return (magic == 0xFEEDFACFULL);
}

void antiban_reset_state(void) {
    g_last_write_ms   = 0;
    g_last_target_ptr = 0;
    g_switch_until_ms = 0;
    g_prng_state      = (uint32_t)(mach_absolute_time() ^ 0x6D2B79F5ULL) | 1U;
}
