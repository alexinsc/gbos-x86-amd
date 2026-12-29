#define LOG_TAG "gbos-charge-control-hal"

#include "google_battery_hal.h"

#ifdef __ANDROID__
#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <android/log.h>

#include "binder_platform.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#endif

namespace gbos_google_battery {
namespace {

int32_t WriteNoException(ReplyWriter& writer) {
    return writer.WriteInt32(kExNone);
}

int32_t WriteInt32Reply(ReplyWriter& writer, int32_t value) {
    const int32_t st = WriteNoException(writer);
    if (st != kStatusOk) {
        return st;
    }
    return writer.WriteInt32(value);
}

int32_t WriteEmptyStringReply(ReplyWriter& writer) {
    const int32_t st = WriteNoException(writer);
    if (st != kStatusOk) {
        return st;
    }
    return writer.WriteString("", 0);
}

}  // namespace

int32_t DispatchTransaction(uint32_t code, ReplyWriter& writer) {
    switch (code) {
        case kTxSetChargingDeadline:  // setChargingDeadline(int) -> void
            return WriteNoException(writer);
        case kTxGetChargingStageAndDeadline:  // getChargingStageAndDeadline() -> null ChargingStage
            return WriteInt32Reply(writer, 0);
        case kTxGetHealthCapacityIndex:  // getHealthCapacityIndex() -> -1
            return WriteInt32Reply(writer, -1);
        case kTxGetHealthImpedanceIndex:  // getHealthImpedanceIndex() -> -1
            return WriteInt32Reply(writer, -1);
        case kTxGetHealthIndex:  // getHealthIndex() -> -1
            return WriteInt32Reply(writer, -1);
        case kTxGetHealthStatus:  // getHealthStatus() -> UNKNOWN (0)
            return WriteInt32Reply(writer, 0);
        case kTxGetDockDefendStatus:  // getDockDefendStatus() -> DOCK_DEFEND_INACTIVE (0)
            return WriteInt32Reply(writer, 0);
        case kTxGetHealthStats:  // getHealthStats(int) -> null BatteryHealthStats
            return WriteInt32Reply(writer, 0);
        case kTxSetChargingPolicy:  // setChargingPolicy(int) -> no-op
            return WriteNoException(writer);
        case kTxGetStringProperty:  // getStringProperty(int, int) -> non-null ""
            return WriteEmptyStringReply(writer);
        case kTxGetTimeToTargetSoc:  // getTimeToTargetSoc(int) -> -1
            return WriteInt32Reply(writer, -1);
        case kTxGetInterfaceVersion:  // getInterfaceVersion() -> 1
            return WriteInt32Reply(writer, kInterfaceVersion);
        case kTxGetInterfaceHash:  // getInterfaceHash() -> non-null ""
            return WriteEmptyStringReply(writer);
        default:
            return kStatusUnknownTransaction;
    }
}

#ifdef __ANDROID__
namespace {

static_assert(kStatusOk == STATUS_OK);
static_assert(kStatusUnknownTransaction == STATUS_UNKNOWN_TRANSACTION);

class ParcelReplyWriter final : public ReplyWriter {
  public:
    explicit ParcelReplyWriter(AParcel* parcel) : parcel_(parcel) {}

    int32_t WriteInt32(int32_t value) override {
        return AParcel_writeInt32(parcel_, value);
    }

    int32_t WriteString(const char* str, int32_t length) override {
        return AParcel_writeString(parcel_, str, length);
    }

  private:
    AParcel* parcel_;
};

uint8_t g_instance_tag = 0;
AIBinder_Class* g_class = nullptr;
AIBinder* g_binder = nullptr;

void* OnCreate(void* args) {
    return args;
}

void OnDestroy(void* /*userData*/) {}

binder_status_t OnTransact(AIBinder* /*binder*/, transaction_code_t code, const AParcel* /*in*/,
                           AParcel* out) {
    if (out == nullptr) {
        return STATUS_UNEXPECTED_NULL;
    }
    ParcelReplyWriter writer(out);
    return DispatchTransaction(code, writer);
}

}  // namespace

bool RegisterGoogleBatteryService() {
    if (g_binder != nullptr) {
        return true;
    }
    if (!AServiceManager_addService) {
        LOGW("AServiceManager_addService unavailable; skipping %s", kServiceInstance);
        return false;
    }

    if (g_class == nullptr) {
        g_class = AIBinder_Class_define(kInterfaceDescriptor, OnCreate, OnDestroy, OnTransact);
        if (g_class == nullptr) {
            LOGW("AIBinder_Class_define failed for %s", kInterfaceDescriptor);
            return false;
        }
    }

    AIBinder* binder = AIBinder_new(g_class, &g_instance_tag);
    if (binder == nullptr) {
        LOGW("AIBinder_new failed for %s", kInterfaceDescriptor);
        return false;
    }

    if (AIBinder_markVintfStability) {
        AIBinder_markVintfStability(binder);
    } else {
        LOGW("AIBinder_markVintfStability unavailable in libbinder_ndk for %s", kServiceInstance);
    }

    const binder_exception_t added = AServiceManager_addService(binder, kServiceInstance);
    if (added != STATUS_OK) {
        LOGW("cannot register %s (%d); continuing without it", kServiceInstance, added);
        AIBinder_decStrong(binder);
        return false;
    }

    // Hold strong reference for the lifetime of the process so the service remains alive.
    g_binder = binder;
    LOGI("registered %s (stub responder)", kServiceInstance);
    return true;
}
#endif

}  // namespace gbos_google_battery
