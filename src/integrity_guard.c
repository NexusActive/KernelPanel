// src/integrity_guard.c — Anti-ban rate limiter, telemetry guard, and Mach-O hygiene
#include "kernel_mem.h"
#include "offsets.h"
#include <stdint.h>
#include <stdbool.h>
#include <mach/mach_time.h>

static uint64_t g_last_write_ms = 0;

uint64_t antiban_now_ms(void) {
    static mach_timebase_info_data_t tb = {0};
    if (tb.denom == 0) {
        mach_timebase_info(&tb);
    }
    uint64_t ns = (mach_absolute_time() * tb.numer) / tb.denom;
    return ns / 1000000ULL;
}

bool antiban_allow_write(uint64_t now_ms, uint32_t min_interval_ms) {
    // Enforce >= 50ms (~20 Hz) write cadence to avoid anomalous input-rate telemetry
    uint32_t floor_ms = (min_interval_ms < 50) ? 50 : min_interval_ms;
    if (now_ms - g_last_write_ms < floor_ms) {
        return false;
    }
    g_last_write_ms = now_ms;
    return true;
}

bool antiban_verify_unity_header(const KernelContext *ctx) {
    if (!ctx || !ctx->attached || ctx->unity_framework_base == 0) return false;
    // Verify MH_MAGIC_64 (0xFEEDFACF) at UnityFramework base before any offset access
    uint32_t magic = kmem_read_u32(ctx, ctx->unity_framework_base);
    return (magic == 0xFEEDFACFULL);
}

void antiban_reset_state(void) {
    g_last_write_ms = 0;
}
