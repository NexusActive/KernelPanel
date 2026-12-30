// src/kernel_mem.c — XNU Mach-O task_for_pid / mach_vm_read_overwrite / dyld image resolver
#include "kernel_mem.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <mach-o/dyld_images.h>

extern kern_return_t mach_vm_read_overwrite(
    vm_map_t target_task,
    mach_vm_address_t address,
    mach_vm_size_t size,
    mach_vm_address_t data,
    mach_vm_size_t *outsize);

extern kern_return_t mach_vm_write(
    vm_map_t target_task,
    mach_vm_address_t address,
    vm_offset_t data,
    mach_msg_type_number_t dataCnt);

static pid_t find_pid_by_name(const char *proc_name) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) != 0 || len == 0) {
        return -1;
    }
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(len);
    if (!procs) return -1;

    pid_t found = -1;
    if (sysctl(mib, 4, procs, &len, NULL, 0) == 0) {
        size_t count = len / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < count; i++) {
            if (strncmp(procs[i].kp_proc.p_comm, proc_name, MAXCOMLEN) == 0) {
                found = procs[i].kp_proc.p_pid;
                break;
            }
        }
    }
    free(procs);
    return found;
}

static uint64_t resolve_module_base(const KernelContext *ctx, const char *image_suffix) {
    task_dyld_info_data_t dyld_info;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    kern_return_t kr = task_info(ctx->task_port, TASK_DYLD_INFO, (task_info_t)&dyld_info, &count);
    if (kr != KERN_SUCCESS || dyld_info.all_image_info_addr == 0) {
        return 0;
    }

    struct dyld_all_image_infos infos;
    if (!kmem_read(ctx, dyld_info.all_image_info_addr, &infos, sizeof(infos))) {
        return 0;
    }
    if (infos.infoArrayCount == 0 || infos.infoArrayCount > 4096 || !infos.infoArray) {
        return 0;
    }

    size_t arr_size = infos.infoArrayCount * sizeof(struct dyld_image_info);
    struct dyld_image_info *arr = (struct dyld_image_info *)malloc(arr_size);
    if (!arr) return 0;

    uint64_t base = 0;
    if (kmem_read(ctx, (uint64_t)infos.infoArray, arr, arr_size)) {
        char path_buf[512];
        size_t suffix_len = strlen(image_suffix);
        for (uint32_t i = 0; i < infos.infoArrayCount; i++) {
            if (!arr[i].imageFilePath) continue;
            memset(path_buf, 0, sizeof(path_buf));
            if (kmem_read(ctx, (uint64_t)arr[i].imageFilePath, path_buf, sizeof(path_buf) - 1)) {
                size_t plen = strlen(path_buf);
                if (plen >= suffix_len && strcmp(path_buf + plen - suffix_len, image_suffix) == 0) {
                    base = (uint64_t)arr[i].imageLoadAddress;
                    break;
                }
            }
        }
    }
    free(arr);
    return base;
}

bool kmem_attach(KernelContext *ctx, const char *proc_name) {
    if (!ctx || !proc_name) return false;
    memset(ctx, 0, sizeof(*ctx));

    ctx->pid = find_pid_by_name(proc_name);
    if (ctx->pid <= 0) {
        return false;
    }

    kern_return_t kr = task_for_pid(mach_task_self(), ctx->pid, &ctx->task_port);
    if (kr != KERN_SUCCESS || ctx->task_port == MACH_PORT_NULL) {
        return false;
    }

    ctx->unity_framework_base = resolve_module_base(ctx, "UnityFramework.framework/UnityFramework");
    if (ctx->unity_framework_base == 0) {
        mach_port_deallocate(mach_task_self(), ctx->task_port);
        ctx->task_port = MACH_PORT_NULL;
        return false;
    }

    ctx->attached = true;
    return true;
}

void kmem_detach(KernelContext *ctx) {
    if (!ctx) return;
    if (ctx->task_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), ctx->task_port);
        ctx->task_port = MACH_PORT_NULL;
    }
    ctx->attached = false;
    ctx->pid = 0;
    ctx->unity_framework_base = 0;
}

bool kmem_read(const KernelContext *ctx, uint64_t addr, void *out_buf, size_t size) {
    if (!ctx || ctx->task_port == MACH_PORT_NULL || addr < 0x100000ULL || !out_buf || size == 0) {
        return false;
    }
    mach_vm_size_t out_size = 0;
    kern_return_t kr = mach_vm_read_overwrite(
        ctx->task_port,
        (mach_vm_address_t)addr,
        (mach_vm_size_t)size,
        (mach_vm_address_t)out_buf,
        &out_size
    );
    return (kr == KERN_SUCCESS && out_size == size);
}

bool kmem_write(const KernelContext *ctx, uint64_t addr, const void *in_buf, size_t size) {
    if (!ctx || ctx->task_port == MACH_PORT_NULL || addr < 0x100000ULL || !in_buf || size == 0) {
        return false;
    }
    kern_return_t kr = mach_vm_write(
        ctx->task_port,
        (mach_vm_address_t)addr,
        (vm_offset_t)in_buf,
        (mach_msg_type_number_t)size
    );
    return (kr == KERN_SUCCESS);
}

uint64_t kmem_read_u64(const KernelContext *ctx, uint64_t addr) {
    uint64_t v = 0;
    kmem_read(ctx, addr, &v, sizeof(v));
    return v;
}

uint32_t kmem_read_u32(const KernelContext *ctx, uint64_t addr) {
    uint32_t v = 0;
    kmem_read(ctx, addr, &v, sizeof(v));
    return v;
}

float kmem_read_f32(const KernelContext *ctx, uint64_t addr) {
    float v = 0.0f;
    kmem_read(ctx, addr, &v, sizeof(v));
    return v;
}

bool kmem_read_il2cpp_string(const KernelContext *ctx, uint64_t str_obj, char *out_utf8, size_t max_len) {
    if (!out_utf8 || max_len == 0) return false;
    out_utf8[0] = '\0';
    if (str_obj < 0x100000ULL) return false;

    // Il2CppString: +0x10 = int32 length, +0x14 = UTF-16 chars
    int32_t len = (int32_t)kmem_read_u32(ctx, str_obj + 0x10);
    if (len <= 0 || len > 128) return false;

    uint16_t utf16[128];
    if (!kmem_read(ctx, str_obj + 0x14, utf16, (size_t)len * sizeof(uint16_t))) {
        return false;
    }

    size_t out_i = 0;
    for (int32_t i = 0; i < len && out_i + 1 < max_len; i++) {
        uint16_t ch = utf16[i];
        out_utf8[out_i++] = (ch < 0x80) ? (char)ch : '?';
    }
    out_utf8[out_i] = '\0';
    return true;
}
