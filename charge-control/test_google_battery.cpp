#include "google_battery_hal.h"

#include <cerrno>
#include <cstdint>
#include <iostream>
#include <string>
#include <vector>

namespace {

namespace gb = gbos_google_battery;

int g_checks = 0;
int g_fails = 0;

void Check(bool cond, const std::string& label, const std::string& detail = "") {
    g_checks++;
    if (cond) {
        std::cout << "ok   " << label << "\n";
    } else {
        g_fails++;
        std::cout << "FAIL " << label;
        if (!detail.empty()) std::cout << " (" << detail << ")";
        std::cout << "\n";
    }
}

struct Field {
    enum class Kind { Int32, String } kind;
    int32_t int_val = 0;
    bool str_non_null = false;
    int32_t str_len = -1;
    std::string str_val;
};

class RecordingWriter final : public gb::ReplyWriter {
  public:
    int32_t fail_on_call = -1;
    int32_t fail_status = -EIO;
    int32_t calls = 0;
    std::vector<Field> fields;

    int32_t WriteInt32(int32_t value) override {
        if (calls++ == fail_on_call) {
            return fail_status;
        }
        Field f;
        f.kind = Field::Kind::Int32;
        f.int_val = value;
        fields.push_back(f);
        return gb::kStatusOk;
    }

    int32_t WriteString(const char* str, int32_t length) override {
        if (calls++ == fail_on_call) {
            return fail_status;
        }
        Field f;
        f.kind = Field::Kind::String;
        f.str_non_null = (str != nullptr);
        f.str_len = length;
        if (str != nullptr && length >= 0) {
            f.str_val.assign(str, static_cast<size_t>(length));
        }
        fields.push_back(f);
        return gb::kStatusOk;
    }
};

void ExpectVoid(uint32_t code, const std::string& name) {
    RecordingWriter w;
    const int32_t st = gb::DispatchTransaction(code, w);
    Check(st == gb::kStatusOk && w.fields.size() == 1 && w.fields[0].kind == Field::Kind::Int32 &&
                  w.fields[0].int_val == 0,
          name + " (code " + std::to_string(code) + "): status=OK, [int32(0)]");
}

void ExpectInt32(uint32_t code, const std::string& name, int32_t expected) {
    RecordingWriter w;
    const int32_t st = gb::DispatchTransaction(code, w);
    Check(st == gb::kStatusOk && w.fields.size() == 2 && w.fields[0].kind == Field::Kind::Int32 &&
                  w.fields[0].int_val == 0 && w.fields[1].kind == Field::Kind::Int32 &&
                  w.fields[1].int_val == expected,
          name + " (code " + std::to_string(code) + "): status=OK, [int32(0), int32(" +
                  std::to_string(expected) + ")]");
}

void ExpectNonNullEmptyString(uint32_t code, const std::string& name) {
    RecordingWriter w;
    const int32_t st = gb::DispatchTransaction(code, w);
    Check(st == gb::kStatusOk && w.fields.size() == 2 && w.fields[0].kind == Field::Kind::Int32 &&
                  w.fields[0].int_val == 0 && w.fields[1].kind == Field::Kind::String &&
                  w.fields[1].str_non_null && w.fields[1].str_len == 0 &&
                  w.fields[1].str_val.empty(),
          name + " (code " + std::to_string(code) + "): status=OK, [int32(0), non-null \"\"]");
}

}  // namespace

int main() {
    Check(std::string(gb::kInterfaceDescriptor) == "vendor.google.google_battery.IGoogleBattery",
          "interface descriptor matches wire contract");
    Check(std::string(gb::kServiceInstance) ==
                  "vendor.google.google_battery.IGoogleBattery/default",
          "service instance name matches wire contract");
    Check(gb::kStatusUnknownTransaction == -EBADMSG, "STATUS_UNKNOWN_TRANSACTION == -EBADMSG");

    // All 13 handled transactions
    ExpectVoid(2, "setChargingDeadline");
    ExpectInt32(3, "getChargingStageAndDeadline", 0);
    ExpectInt32(13, "getHealthCapacityIndex", -1);
    ExpectInt32(14, "getHealthImpedanceIndex", -1);
    ExpectInt32(15, "getHealthIndex", -1);
    ExpectInt32(16, "getHealthStatus", 0);
    ExpectInt32(17, "getDockDefendStatus", 0);
    ExpectInt32(18, "getHealthStats", 0);
    ExpectVoid(23, "setChargingPolicy");
    ExpectNonNullEmptyString(24, "getStringProperty");
    ExpectInt32(27, "getTimeToTargetSoc", -1);
    ExpectInt32(16777215, "getInterfaceVersion", 1);
    ExpectNonNullEmptyString(16777214, "getInterfaceHash");

    // Unknown transaction codes must return STATUS_UNKNOWN_TRANSACTION and write nothing.
    for (uint32_t unknown : {0u, 1u, 4u, 12u, 19u, 22u, 25u, 26u, 28u, 999u, 16777213u, 16777216u,
                             0xFFFFFFFFu}) {
        RecordingWriter w;
        const int32_t st = gb::DispatchTransaction(unknown, w);
        Check(st == gb::kStatusUnknownTransaction && w.fields.empty(),
              "unknown code " + std::to_string(unknown) + ": STATUS_UNKNOWN_TRANSACTION, no writes");
    }

    // Parcel write errors must propagate immediately.
    {
        RecordingWriter w;
        w.fail_on_call = 0;
        w.fail_status = -ENOMEM;
        Check(gb::DispatchTransaction(13, w) == -ENOMEM && w.calls == 1,
              "error on exception prefix propagates immediately");
    }
    {
        RecordingWriter w;
        w.fail_on_call = 1;
        w.fail_status = -ENOSPC;
        Check(gb::DispatchTransaction(24, w) == -ENOSPC && w.calls == 2,
              "error on string payload propagates immediately");
    }
    {
        RecordingWriter w;
        w.fail_on_call = 1;
        w.fail_status = -EIO;
        Check(gb::DispatchTransaction(16777215, w) == -EIO && w.calls == 2,
              "error on int32 payload propagates immediately");
    }

    std::cout << g_checks << " checks, " << g_fails << " failed\n";
    if (g_fails == 0) {
        std::cout << "GOOGLE_BATTERY_HAL_TEST_PASS\n";
        return 0;
    }
    return 1;
}
