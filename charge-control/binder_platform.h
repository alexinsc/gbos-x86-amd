// Platform libbinder_ndk symbols not shipped in public NDK headers/link stubs.
// Declared weak so linking with -Wl,--no-undefined against NDK's libbinder_ndk.so
// succeeds, while Android's runtime /system/lib64/libbinder_ndk.so provides them.
#pragma once

#include <android/binder_ibinder.h>
#include <android/binder_status.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
binder_exception_t AServiceManager_addService(AIBinder* binder, const char* instance) __attribute__((weak));
bool ABinderProcess_setThreadPoolMaxThreadCount(uint32_t numThreads) __attribute__((weak));
void ABinderProcess_joinThreadPool(void) __attribute__((weak));
void AIBinder_markVintfStability(AIBinder* binder) __attribute__((weak));
#ifdef __cplusplus
}
#endif
