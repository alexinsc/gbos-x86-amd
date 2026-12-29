// Minimal AIDL responder for vendor.google.google_battery.IGoogleBattery/default.
//
// Silences recurring servicemanager misses polled every 60s by SystemUITitan while
// leaving hardware 80% charge-limit ownership exclusively with
// com.android.desktop.power.IDesktopPowerChargeControl/default.
#pragma once

#include <cerrno>
#include <cstdint>

namespace gbos_google_battery {

inline constexpr const char* kInterfaceDescriptor = "vendor.google.google_battery.IGoogleBattery";
inline constexpr const char* kServiceInstance =
        "vendor.google.google_battery.IGoogleBattery/default";

inline constexpr int32_t kExNone = 0;
inline constexpr int32_t kStatusOk = 0;
inline constexpr int32_t kStatusUnknownTransaction = -EBADMSG;

inline constexpr int32_t kInterfaceVersion = 1;
inline constexpr const char* kInterfaceHash = "";

// Wire transaction codes decoded from SystemUITitan.apk (classes3.dex, build 17068098).
enum TransactionCode : uint32_t {
    kTxSetChargingDeadline = 2,
    kTxGetChargingStageAndDeadline = 3,
    kTxGetHealthCapacityIndex = 13,
    kTxGetHealthImpedanceIndex = 14,
    kTxGetHealthIndex = 15,
    kTxGetHealthStatus = 16,
    kTxGetDockDefendStatus = 17,
    kTxGetHealthStats = 18,
    kTxSetChargingPolicy = 23,
    kTxGetStringProperty = 24,
    kTxGetTimeToTargetSoc = 27,
    kTxGetInterfaceHash = 16777214,
    kTxGetInterfaceVersion = 16777215,
};

// Minimal parcel-write abstraction so transaction dispatch can be unit-tested on host
// without linking Android libbinder_ndk.
class ReplyWriter {
  public:
    virtual ~ReplyWriter() = default;
    virtual int32_t WriteInt32(int32_t value) = 0;
    // Writes a non-null UTF-8 string of exact length `length` (use ("", 0) for empty string).
    virtual int32_t WriteString(const char* str, int32_t length) = 0;
};

// Writes the AIDL reply for `code` into `writer`.
// Returns kStatusOk on handled transactions, kStatusUnknownTransaction for unknown codes,
// or the first non-zero status returned by `writer`.
int32_t DispatchTransaction(uint32_t code, ReplyWriter& writer);

#ifdef __ANDROID__
// Registers vendor.google.google_battery.IGoogleBattery/default with servicemanager.
// Non-fatal: logs warnings and returns false if unavailable or registration fails.
bool RegisterGoogleBatteryService();
#endif

}  // namespace gbos_google_battery
