// gbOS86 open charge-control HAL:
// com.android.desktop.power.IDesktopPowerChargeControl/default (AIDL version 1), NDK backend.
//
// Stands in for Google's CrosEC charge-control HAL so Android 17 Desktop's native
// Settings -> Battery -> Charging optimization (Limit to 80%) toggle works directly against
// Linux /sys/class/power_supply/*/charge_control_*_threshold (asus-wmi, dell-laptop, thinkpad_acpi...).
#define LOG_TAG "gbos-charge-control-hal"

#include <aidl/com/android/desktop/power/BnDesktopPowerChargeControl.h>
#include <android/log.h>

#include <mutex>
#include <string>
#include <string_view>

#include "binder_platform.h"
#include "google_battery_hal.h"
#include "sysfs_charge.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace aidl::com::android::desktop::power {
namespace {

namespace cc = gbos_charge_control;

// Compile-time checks against the frozen V1 wire contract observed in vendor_a.
static_assert(static_cast<int32_t>(ChargingStrategy::Tag::sustainParams) == 0);
static_assert(static_cast<int32_t>(ChargingStrategy::Tag::reducedRateMilliamps) == 1);
static_assert(IDesktopPowerChargeControl::version == 1);
constexpr std::string_view kExpectedHash = "aba939fd9c5f7bbfe96770e7ff3bc7c9859a5725";

class ChargeControlHal : public BnDesktopPowerChargeControl {
  public:
    explicit ChargeControlHal(std::string root) : root_(std::move(root)) {}

    ndk::ScopedAStatus setChargingStrategy(const ChargingStrategy& strategy) override {
        std::lock_guard<std::mutex> lock(mu_);
        switch (strategy.getTag()) {
            case ChargingStrategy::Tag::reducedRateMilliamps: {
                const int32_t ma = strategy.get<ChargingStrategy::Tag::reducedRateMilliamps>();
                LOGW("ReducedRateMilliamps=%d mA not implemented", ma);
                return ndk::ScopedAStatus::fromServiceSpecificErrorWithMessage(
                        -1, "REDUCED_RATE mode not implemented");
            }
            case ChargingStrategy::Tag::sustainParams: {
                const auto& sp = strategy.get<ChargingStrategy::Tag::sustainParams>();
                LOGI("setChargingStrategy: sustain lower=%d upper=%d", sp.lower, sp.upper);
                cc::ApplyResult res;
                if (sp.lower == -1 || sp.upper == -1 || sp.lower == 255 || sp.upper == 255 ||
                    (sp.lower == 100 && sp.upper == 100)) {
                    res = cc::ApplyNormal(root_);
                } else if (sp.lower < 0 || sp.lower > 100 || sp.upper < 0 || sp.upper > 100 ||
                           sp.lower > sp.upper) {
                    LOGE("invalid SustainParams: lower=%d upper=%d", sp.lower, sp.upper);
                    return ndk::ScopedAStatus::fromExceptionCodeWithMessage(
                            EX_ILLEGAL_ARGUMENT, "Invalid sustain values");
                } else {
                    res = cc::ApplySustain(root_, sp.lower, sp.upper);
                }

                if (res.applied > 0) {
                    LOGI("applied: %s", res.detail.c_str());
                    return ndk::ScopedAStatus::ok();
                }
                LOGE("failed to apply (%s)", res.detail.c_str());
                return ndk::ScopedAStatus::fromServiceSpecificErrorWithMessage(
                        -1, res.detail.empty() ? "No controllable battery" : res.detail.c_str());
            }
            default:
                return ndk::ScopedAStatus::fromExceptionCodeWithMessage(
                        EX_ILLEGAL_ARGUMENT, "Unknown ChargingStrategy tag");
        }
    }

  private:
    const std::string root_;
    std::mutex mu_;
};

}  // namespace
}  // namespace aidl::com::android::desktop::power

int main(int argc, char** argv) {
    const std::string root = argc > 1 ? argv[1] : "/sys/class/power_supply";

    if (aidl::com::android::desktop::power::IDesktopPowerChargeControl::hash !=
        aidl::com::android::desktop::power::kExpectedHash) {
        LOGE("unexpected interface hash: %s",
             aidl::com::android::desktop::power::IDesktopPowerChargeControl::hash.c_str());
        return 1;
    }

    if (!AServiceManager_addService || !ABinderProcess_setThreadPoolMaxThreadCount ||
        !ABinderProcess_joinThreadPool) {
        LOGE("this system's libbinder_ndk has no service-manager API");
        return 1;
    }

    ABinderProcess_setThreadPoolMaxThreadCount(1);
    auto svc = ndk::SharedRefBase::make<aidl::com::android::desktop::power::ChargeControlHal>(root);
    auto binder = svc->asBinder();
    if (AIBinder_markVintfStability) {
        AIBinder_markVintfStability(binder.get());
    } else {
        LOGW("AIBinder_markVintfStability unavailable in libbinder_ndk");
    }

    const std::string instance =
            std::string(aidl::com::android::desktop::power::IDesktopPowerChargeControl::descriptor) +
            "/default";
    const binder_exception_t added = AServiceManager_addService(binder.get(), instance.c_str());
    if (added != STATUS_OK) {
        LOGE("cannot register %s (%d)", instance.c_str(), added);
        return 1;
    }
    LOGI("registered %s (root=%s)", instance.c_str(), root.c_str());

    if (!gbos_google_battery::RegisterGoogleBatteryService()) {
        LOGW("continuing without %s", gbos_google_battery::kServiceInstance);
    }

    ABinderProcess_joinThreadPool();
    return 1;
}
