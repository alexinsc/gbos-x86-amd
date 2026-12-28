#!/bin/sh
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/cctest.XXXXXX")
trap 'rm -rf "$T"' EXIT
g++ -std=c++20 -O2 -Wall -Wextra -Werror -I"$HERE" \
  "$HERE/sysfs_charge.cpp" "$HERE/test_sysfs_charge.cpp" -o "$T/test_sysfs_charge"
"$T/test_sysfs_charge"
