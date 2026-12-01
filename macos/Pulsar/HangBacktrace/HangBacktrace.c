#include "HangBacktrace.h"
#include <execinfo.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static pthread_t main_thread;
static void *frames[128];
static _Atomic int frame_count;
static _Atomic int installed;
static _Atomic int requested;
// The handler runs on the main thread, even when its dispatch queue is stalled.
// Prewarm backtrace at install time to avoid lazy loader work in the handler.
static void capture(int signal) {
    (void)signal;
    if (atomic_exchange(&requested, 0)) {
        int count = backtrace(frames, 128);
        atomic_store_explicit(&frame_count, count, memory_order_release);
    }
}
void pulsar_watch_main_thread(void) {
    if (atomic_load(&installed)) return;
    struct sigaction previous;
    sigaction(SIGUSR2, NULL, &previous);
    // Never take over a signal owned by another component.
    if (previous.sa_handler != SIG_DFL && previous.sa_handler != SIG_IGN) return;
    main_thread = pthread_self();
    void *warm[8]; backtrace(warm, 8);
    struct sigaction action = {0};
    action.sa_handler = capture;
    sigemptyset(&action.sa_mask);
    action.sa_flags = SA_RESTART;
    if (sigaction(SIGUSR2, &action, NULL) == 0) atomic_store(&installed, 1);
}
int pulsar_capture_main_stack(char *buffer, size_t size) {
    if (!atomic_load(&installed) || size == 0) return 0;
    atomic_store(&frame_count, 0);
    atomic_store(&requested, 1);
    if (pthread_kill(main_thread, SIGUSR2) != 0) { atomic_store(&requested, 0); return 0; }
    for (int i = 0; i < 100 && atomic_load_explicit(&frame_count, memory_order_acquire) == 0; i++) usleep(1000);
    int count = atomic_load_explicit(&frame_count, memory_order_acquire);
    if (count <= 0) { atomic_store(&requested, 0); return 0; }
    char **symbols = backtrace_symbols(frames, count);
    if (!symbols) return 0;
    size_t used = 0;
    for (int i = 0; i < count && used + 1 < size; i++) {
        int n = snprintf(buffer + used, size - used, "%s\n", symbols[i]);
        if (n < 0) break;
        if ((size_t)n >= size - used) { used = size - 1; break; }
        used += (size_t)n;
    }
    free(symbols);
    return count;
}
