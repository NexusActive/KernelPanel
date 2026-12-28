// src/kernel_mem.h — XNU Mach-O kernel-level memory transport interface
#ifndef FFVN_KERNEL_MEM_H
#define FFVN_KERNEL_MEM_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>
#include <mach/mach.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    pid_t       pid;
    mach_port_t task_port;
    uint64_t    unity_framework_base;
    bool        attached;
} KernelContext;

bool     kmem_attach(KernelContext *ctx, const char *proc_name);
void     kmem_detach(KernelContext *ctx);
bool     kmem_read(const KernelContext *ctx, uint64_t addr, void *out_buf, size_t size);
bool     kmem_write(const KernelContext *ctx, uint64_t addr, const void *in_buf, size_t size);
uint64_t kmem_read_u64(const KernelContext *ctx, uint64_t addr);
uint32_t kmem_read_u32(const KernelContext *ctx, uint64_t addr);
float    kmem_read_f32(const KernelContext *ctx, uint64_t addr);
bool     kmem_read_il2cpp_string(const KernelContext *ctx, uint64_t str_obj, char *out_utf8, size_t max_len);

#ifdef __cplusplus
}
#endif

#endif // FFVN_KERNEL_MEM_H
