#pragma once

#include <string>

namespace gbos_charge_control {

struct ApplyResult {
    int applied = 0;
    int failed = 0;
    std::string detail;
};

ApplyResult ApplyNormal(const std::string& ps_root);
ApplyResult ApplySustain(const std::string& ps_root, int lower, int upper);

}  // namespace gbos_charge_control
