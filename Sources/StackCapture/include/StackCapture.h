#ifndef STACK_CAPTURE_H
#define STACK_CAPTURE_H

#include <mach/mach.h>
#include <stdint.h>

/// When the main thread began the piece of work it is in (uptime ns); 0 while it waits for events.
/// Written by the main thread's run loop observers, read by the freeze recorder.
void kite_set_busy_since(uint64_t time);
uint64_t kite_busy_since(void);

typedef struct {
    int run_state;           // TH_STATE_*: 1 running or runnable, 3 waiting, 4 uninterruptible (disk)
    int base_priority;       // 4: macOS throttles the app (App Nap)
    uint64_t cpu_ns;         // the thread's CPU time so far
} kite_thread_state;

/// The state of one of this process's threads. Returns 0 if it can't be read.
int kite_get_thread_state(thread_act_t thread, kite_thread_state *state);

/// The return addresses on another thread's stack, innermost first (at most `max`; returns how many).
/// The thread stands still for a fraction of a millisecond meanwhile, wherever it is: it may hold any
/// lock (malloc, Objective-C, dyld), so nothing here allocates or takes one until it runs again.
int kite_capture_stack(thread_act_t thread, uint64_t *addresses, int max);

/// Self-tests (debug builds only): blocks this thread for `seconds`, with malloc's locks held or not.
void kite_test_stuck(unsigned seconds, int holding_malloc);

#endif
