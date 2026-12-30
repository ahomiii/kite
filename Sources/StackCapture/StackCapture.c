#include "StackCapture.h"
#include <mach/mach_vm.h>
#include <pthread.h>
#include <stdatomic.h>

static _Atomic uint64_t busy_since;

void kite_set_busy_since(uint64_t time) { atomic_store_explicit(&busy_since, time, memory_order_relaxed); }
uint64_t kite_busy_since(void) { return atomic_load_explicit(&busy_since, memory_order_relaxed); }

int kite_get_thread_state(thread_act_t thread, kite_thread_state *state) {
    struct thread_basic_info basic;
    struct thread_extended_info extended;
    mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
    if (thread_info(thread, THREAD_BASIC_INFO, (thread_info_t)&basic, &count) != KERN_SUCCESS) return 0;
    count = THREAD_EXTENDED_INFO_COUNT;
    if (thread_info(thread, THREAD_EXTENDED_INFO, (thread_info_t)&extended, &count) != KERN_SUCCESS) return 0;
    state->run_state = basic.run_state;
    state->base_priority = extended.pth_priority;
    state->cpu_ns = extended.pth_user_time + extended.pth_system_time;
    return 1;
}

static int read_registers(thread_act_t thread, uint64_t *pc, uint64_t *lr, uint64_t *fp) {
#if defined(__arm64__)
    arm_thread_state64_t state;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count) != KERN_SUCCESS) return 0;
    *pc = (uint64_t)arm_thread_state64_get_pc(state);
    *lr = (uint64_t)arm_thread_state64_get_lr(state);
    *fp = (uint64_t)arm_thread_state64_get_fp(state);
#else
    x86_thread_state64_t state;
    mach_msg_type_number_t count = x86_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, x86_THREAD_STATE64, (thread_state_t)&state, &count) != KERN_SUCCESS) return 0;
    *pc = state.__rip;
    *lr = 0;
    *fp = state.__rbp;
#endif
    return 1;
}

/// Through the kernel: a bad frame pointer is an error, not a crash.
static int read_frame(uint64_t address, uint64_t frame[2]) {
    mach_vm_size_t size = 0;
    return mach_vm_read_overwrite(mach_task_self(), address, 16, (mach_vm_address_t)frame, &size) == KERN_SUCCESS && size == 16;
}

#if defined(__arm64__)
#define STRIPPED(address) ((address) & 0x00007FFFFFFFFFFFull)   // pointer authentication bits
#else
#define STRIPPED(address) (address)
#endif

int kite_capture_stack(thread_act_t thread, uint64_t *addresses, int max) {
    uint64_t pc = 0, lr = 0, fp = 0, frame[2] = { 0, 0 };
    // Every call used below once first, so that none is set up while the thread stands still.
    if (max < 2 || thread == pthread_mach_thread_np(pthread_self()) || !read_registers(thread, &pc, &lr, &fp)) return 0;
    read_frame((uint64_t)frame, frame);
    if (thread_suspend(thread) != KERN_SUCCESS) return 0;
    int count = 0;
    if (read_registers(thread, &pc, &lr, &fp)) {
        addresses[count++] = STRIPPED(pc);
        uint64_t last = 0;
        while (count < max && fp > last && (fp & 7) == 0 && read_frame(fp, frame)) {
            uint64_t caller = STRIPPED(frame[1]);
            if (caller < 4096) break;
            // A leaf function keeps its caller in the link register only.
            if (count == 1 && lr && STRIPPED(lr) != caller) {
                addresses[count++] = STRIPPED(lr);
                if (count == max) break;
            }
            addresses[count++] = caller;
            last = fp;
            fp = STRIPPED(frame[0]);
        }
    }
    thread_resume(thread);
    return count;
}

#ifdef DEBUG
#include <malloc/malloc.h>
#include <unistd.h>

__attribute__((noinline)) void kite_test_stuck(unsigned seconds, int holding_malloc) {
    malloc_zone_t *zone = malloc_default_zone();
    if (holding_malloc) zone->introspect->force_lock(zone);
    sleep(seconds);
    if (holding_malloc) zone->introspect->force_unlock(zone);
}
#endif
