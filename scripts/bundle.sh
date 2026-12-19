#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
destination=${1:-"$project_dir/dist"}
: "${SWIFT:=swift}"
if [ "$(uname -s)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
  echo "Build on an Apple Silicon Mac." >&2
  exit 1
fi
"$SWIFT" build -c release --package-path "$project_dir" --product orange-beam
bin_dir=$("$SWIFT" build -c release --package-path "$project_dir" --product orange-beam --show-bin-path)
app_dir="$destination/Orange Beam.app"
rm -rf "$app_dir"
mkdir -p "$app_dir/Contents/MacOS"
mkdir -p "$app_dir/Contents/Resources/Licenses"
cp "$bin_dir/orange-beam" "$app_dir/Contents/MacOS/orange-beam"
# Localized Finder/Launchpad name: 橙现 on Chinese systems, Orange Beam elsewhere.
for lproj in en.lproj zh-Hans.lproj; do
  mkdir -p "$app_dir/Contents/Resources/$lproj"
  cp "$project_dir/assets/$lproj/InfoPlist.strings" "$app_dir/Contents/Resources/$lproj/"
done
cp "$project_dir/assets/Info.plist" "$app_dir/Contents/Info.plist"
cp "$project_dir/assets/AppIcon.icns" "$app_dir/Contents/Resources/AppIcon.icns"
cp "$project_dir/LICENSE" "$project_dir/NOTICE" "$app_dir/Contents/Resources/Licenses/"
codesign --force --sign - --identifier io.github.woyin.orangebeam "$app_dir"
echo "$app_dir"
