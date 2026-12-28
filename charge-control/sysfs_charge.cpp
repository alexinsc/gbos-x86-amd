#include "sysfs_charge.h"

#include <fcntl.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <vector>

namespace gbos_charge_control {
namespace {

namespace fs = std::filesystem;

std::string Trim(std::string s) {
    auto is_ws = [](unsigned char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; };
    while (!s.empty() && is_ws(static_cast<unsigned char>(s.front()))) s.erase(s.begin());
    while (!s.empty() && is_ws(static_cast<unsigned char>(s.back()))) s.pop_back();
    return s;
}

bool ReadFile(const fs::path& path, std::string* out) {
    std::ifstream in(path);
    if (!in.is_open()) return false;
    std::ostringstream ss;
    ss << in.rdbuf();
    *out = Trim(ss.str());
    return true;
}

// Write without O_CREAT so we never accidentally create files in sysfs or fake test trees.
bool WriteExistingFile(const fs::path& path, const std::string& value) {
    int fd = ::open(path.c_str(), O_WRONLY | O_TRUNC);
    if (fd < 0) return false;
    const char* p = value.data();
    size_t left = value.size();
    bool ok = true;
    while (left > 0) {
        ssize_t n = ::write(fd, p, left);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        p += n;
        left -= static_cast<size_t>(n);
    }
    if (::close(fd) != 0) ok = false;
    return ok;
}

bool HasChargeTypeToken(const fs::path& charge_types_path, const std::string& target) {
    std::string content;
    if (!ReadFile(charge_types_path, &content)) return false;
    std::istringstream iss(content);
    std::string tok;
    while (iss >> tok) {
        if (tok.size() >= 2 && tok.front() == '[' && tok.back() == ']') {
            tok = tok.substr(1, tok.size() - 2);
        }
        if (tok == target) return true;
    }
    return false;
}

std::vector<fs::path> ListBatteries(const std::string& ps_root) {
    std::vector<fs::path> out;
    std::error_code ec;
    fs::directory_iterator it(ps_root, ec);
    if (ec) return out;
    for (const auto& entry : it) {
        std::string type;
        if (!ReadFile(entry.path() / "type", &type) || type != "Battery") continue;
        std::error_code exists_ec;
        if (!fs::exists(entry.path() / "charge_control_end_threshold", exists_ec) || exists_ec) {
            continue;
        }
        out.push_back(entry.path());
    }
    std::sort(out.begin(), out.end());
    return out;
}

void AppendBatterySummary(std::string* detail, const fs::path& bat) {
    std::string end_val, start_val, mode_val;
    if (!ReadFile(bat / "charge_control_end_threshold", &end_val)) end_val = "?";
    if (!ReadFile(bat / "charge_control_start_threshold", &start_val)) start_val = "-";
    if (!ReadFile(bat / "charge_types", &mode_val)) mode_val = "-";
    if (!detail->empty()) *detail += "; ";
    *detail += bat.filename().string() + ": end=" + end_val + "%, start=" + start_val +
               "%, mode=" + mode_val;
}

}  // namespace

ApplyResult ApplyNormal(const std::string& ps_root) {
    ApplyResult res;
    for (const auto& bat : ListBatteries(ps_root)) {
        const fs::path charge_types = bat / "charge_types";
        if (HasChargeTypeToken(charge_types, "Standard")) {
            (void)WriteExistingFile(charge_types, "Standard\n");
        }
        if (!WriteExistingFile(bat / "charge_control_end_threshold", "100\n")) {
            res.failed++;
            if (!res.detail.empty()) res.detail += "; ";
            res.detail += bat.filename().string() + ": write 100 failed";
            continue;
        }
        res.applied++;
        AppendBatterySummary(&res.detail, bat);
    }
    return res;
}

ApplyResult ApplySustain(const std::string& ps_root, int lower, int upper) {
    if (lower == -1 || upper == -1 || lower == 255 || upper == 255 ||
        (lower == 100 && upper == 100)) {
        return ApplyNormal(ps_root);
    }
    if (lower < 0 || lower > 100 || upper < 0 || upper > 100 || lower > upper) {
        return {0, 1, "invalid sustain range"};
    }

    const int end = (upper < 1) ? 1 : upper;
    const int start = (lower < end) ? lower : (end > 5 ? end - 5 : 0);
    const std::string end_str = std::to_string(end) + "\n";
    const std::string start_str = std::to_string(start) + "\n";

    ApplyResult res;
    for (const auto& bat : ListBatteries(ps_root)) {
        const fs::path start_path = bat / "charge_control_start_threshold";
        const fs::path end_path = bat / "charge_control_end_threshold";
        const fs::path charge_types = bat / "charge_types";

        std::error_code ec;
        const bool has_start = fs::exists(start_path, ec) && !ec;
        if (has_start) (void)WriteExistingFile(start_path, start_str);
        if (!WriteExistingFile(end_path, end_str)) {
            res.failed++;
            if (!res.detail.empty()) res.detail += "; ";
            res.detail += bat.filename().string() + ": write " + std::to_string(end) + " failed";
            continue;
        }
        if (has_start) (void)WriteExistingFile(start_path, start_str);
        if (HasChargeTypeToken(charge_types, "Custom")) {
            (void)WriteExistingFile(charge_types, "Custom\n");
        }
        res.applied++;
        AppendBatterySummary(&res.detail, bat);
    }
    return res;
}

}  // namespace gbos_charge_control
