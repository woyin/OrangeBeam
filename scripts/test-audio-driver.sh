#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
build_root=${TMPDIR:-/tmp}/orangebeam-audio-driver-test
rm -rf "$build_root"
mkdir -p "$build_root"
driver=$(sh "$project_dir/scripts/build-audio-driver.sh" "$build_root/driver")
clang -Wall -Wextra -Werror -mmacosx-version-min=13.0 \
  -framework CoreAudio -framework CoreFoundation \
  "$project_dir/driver/tests/driver_test.c" -o "$build_root/driver_test"
"$build_root/driver_test"
clang -Wall -Wextra -Werror -mmacosx-version-min=13.0 \
  -framework CoreAudio -framework CoreFoundation \
  "$project_dir/driver/tests/plugin_load_test.c" -o "$build_root/plugin_load_test"
"$build_root/plugin_load_test" "$driver"
file "$driver/Contents/MacOS/OrangeBeamAudio"
codesign --verify --deep --strict "$driver"
