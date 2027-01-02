#include "CrashMarker.h"

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <unistd.h>

static atomic_int markerDescriptor = -1;
static _Atomic(bool) isInstalled = false;
// Lets the handler run after a stack overflow on the main thread.
static char alternateStack[65536];

static void markCrash(int signalNumber) {
    int savedError = errno;
    int descriptor = atomic_exchange(&markerDescriptor, -1);
    if (descriptor >= 0) {
        (void)write(descriptor, "C", 1);
    }
    // The faulting instruction runs again after the return and now ends the process.
    signal(signalNumber, SIG_DFL);
    errno = savedError;
}

void SAHSetCrashMarker(int fileDescriptor) {
    atomic_store(&markerDescriptor, fileDescriptor);
    if (fileDescriptor < 0 || atomic_exchange(&isInstalled, true)) {
        return;
    }

    stack_t stack = { .ss_sp = alternateStack, .ss_size = sizeof(alternateStack), .ss_flags = 0 };
    sigaltstack(&stack, NULL);

    struct sigaction action = { 0 };
    action.sa_handler = markCrash;
    action.sa_flags = SA_ONSTACK;
    sigemptyset(&action.sa_mask);
    const int signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP, SIGABRT };
    for (size_t index = 0; index < sizeof(signals) / sizeof(signals[0]); index++) {
        sigaction(signals[index], &action, NULL);
    }
}
