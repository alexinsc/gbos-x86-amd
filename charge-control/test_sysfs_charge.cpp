#include "sysfs_charge.h"

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>

namespace {

namespace fs = std::filesystem;
namespace cc = gbos_charge_control;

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

void WriteFile(const fs::path& p, const std::string& v) {
    std::ofstream out(p);
    out << v << "\n";
}

std::string ReadTrim(const fs::path& p) {
    std::ifstream in(p);
    if (!in.is_open()) return "";
    std::ostringstream ss;
    ss << in.rdbuf();
    std::string s = ss.str();
    while (!s.empty() && (s.back() == '\n' || s.back() == '\r' || s.back() == ' ')) s.pop_back();
    return s;
}

void Reset(const fs::path& ps) {
    std::error_code ec;
    fs::remove_all(ps, ec);
    fs::create_directories(ps / "AC");
    WriteFile(ps / "AC/type", "Mains");
}

void MakeBattery(const fs::path& ps, const std::string& name, const std::string& start,
                 const std::string& end, const std::string& modes) {
    fs::path b = ps / name;
    fs::create_directories(b);
    WriteFile(b / "type", "Battery");
    if (!start.empty()) WriteFile(b / "charge_control_start_threshold", start);
    if (!end.empty()) WriteFile(b / "charge_control_end_threshold", end);
    if (!modes.empty()) WriteFile(b / "charge_types", modes);
}

}  // namespace

int main() {
    char tmpl[] = "/tmp/cc_test_XXXXXX";
    char* dir = mkdtemp(tmpl);
    if (!dir) {
        std::cerr << "mkdtemp failed\n";
        return 1;
    }
    const fs::path ps(dir);

    // 1. ASUS end-only battery
    Reset(ps);
    MakeBattery(ps, "BAT0", "", "100", "");
    auto r = cc::ApplySustain(ps.string(), 80, 80);
    Check(r.applied == 1 && r.failed == 0, "ASUS (80,80): applied");
    Check(ReadTrim(ps / "BAT0/charge_control_end_threshold") == "80", "ASUS (80,80): end=80");
    Check(!fs::exists(ps / "BAT0/charge_control_start_threshold"), "ASUS: no start created");
    Check(!fs::exists(ps / "BAT0/charge_types"), "ASUS: no charge_types created");
    Check(!fs::exists(ps / "AC/charge_control_end_threshold"), "AC untouched");

    r = cc::ApplySustain(ps.string(), 75, 80);
    Check(r.applied == 1 && ReadTrim(ps / "BAT0/charge_control_end_threshold") == "80",
          "ASUS (75,80): end=80");

    r = cc::ApplySustain(ps.string(), -1, -1);
    Check(r.applied == 1 && ReadTrim(ps / "BAT0/charge_control_end_threshold") == "100",
          "ASUS (-1,-1): end=100");

    (void)cc::ApplySustain(ps.string(), 80, 80);
    r = cc::ApplySustain(ps.string(), 255, 255);
    Check(r.applied == 1 && ReadTrim(ps / "BAT0/charge_control_end_threshold") == "100",
          "ASUS (255,255): end=100");

    (void)cc::ApplySustain(ps.string(), 80, 80);
    r = cc::ApplySustain(ps.string(), 100, 100);
    Check(r.applied == 1 && ReadTrim(ps / "BAT0/charge_control_end_threshold") == "100",
          "ASUS (100,100): end=100");

    // 2. Dell battery (start, end, charge_types)
    Reset(ps);
    MakeBattery(ps, "BAT0", "50", "100", "[Standard] Adaptive Custom");
    r = cc::ApplySustain(ps.string(), 80, 80);
    Check(r.applied == 1, "Dell (80,80): applied");
    Check(ReadTrim(ps / "BAT0/charge_control_start_threshold") == "75", "Dell (80,80): start=75");
    Check(ReadTrim(ps / "BAT0/charge_control_end_threshold") == "80", "Dell (80,80): end=80");
    Check(ReadTrim(ps / "BAT0/charge_types") == "Custom", "Dell (80,80): mode=Custom");

    r = cc::ApplySustain(ps.string(), 70, 80);
    Check(r.applied == 1 && ReadTrim(ps / "BAT0/charge_control_start_threshold") == "70" &&
              ReadTrim(ps / "BAT0/charge_control_end_threshold") == "80",
          "Dell (70,80): start=70 end=80");

    // Real Linux sysfs keeps all supported tokens in charge_types and brackets the active one.
    WriteFile(ps / "BAT0/charge_types", "Standard Adaptive [Custom]");
    r = cc::ApplySustain(ps.string(), -1, -1);
    Check(r.applied == 1, "Dell (-1,-1): applied");
    Check(ReadTrim(ps / "BAT0/charge_types") == "Standard", "Dell (-1,-1): mode=Standard");
    Check(ReadTrim(ps / "BAT0/charge_control_end_threshold") == "100", "Dell (-1,-1): end=100");

    // 3. ThinkPad battery (start, end, no charge_types)
    Reset(ps);
    MakeBattery(ps, "BAT0", "0", "100", "");
    r = cc::ApplySustain(ps.string(), 75, 80);
    Check(r.applied == 1, "ThinkPad (75,80): applied");
    Check(ReadTrim(ps / "BAT0/charge_control_start_threshold") == "75", "ThinkPad: start=75");
    Check(ReadTrim(ps / "BAT0/charge_control_end_threshold") == "80", "ThinkPad: end=80");
    Check(!fs::exists(ps / "BAT0/charge_types"), "ThinkPad: no charge_types created");

    // 4. Invalid ranges leave sysfs untouched
    Reset(ps);
    MakeBattery(ps, "BAT0", "50", "100", "[Standard] Adaptive Custom");
    for (auto [lo, hi] : {std::pair{90, 80}, std::pair{-2, 80}, std::pair{0, 101}}) {
        r = cc::ApplySustain(ps.string(), lo, hi);
        std::string label = "invalid (" + std::to_string(lo) + "," + std::to_string(hi) + ")";
        Check(r.applied == 0 && r.failed > 0, label + ": rejected");
        Check(ReadTrim(ps / "BAT0/charge_control_end_threshold") == "100",
              label + ": end unchanged");
    }

    // 5. No controllable battery
    Reset(ps);
    fs::create_directories(ps / "BAT0");
    WriteFile(ps / "BAT0/type", "Battery");
    r = cc::ApplySustain(ps.string(), 80, 80);
    Check(r.applied == 0, "no driver: applied=0");
    Check(!fs::exists(ps / "BAT0/charge_control_end_threshold"), "no driver: no file created");

    std::error_code ec;
    fs::remove_all(ps, ec);

    std::cout << g_checks << " checks, " << g_fails << " failed\n";
    if (g_fails == 0) {
        std::cout << "CHARGE_CONTROL_SYSFS_TEST_PASS\n";
        return 0;
    }
    return 1;
}
