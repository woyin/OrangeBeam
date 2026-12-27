#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
destination=${1:-"$project_dir/dist"}
: "${SWIFT:=swift}"
# Prefer the local self-signed code-signing identity so TCC grants survive
# rebuilds. CODESIGN_IDENTITY still overrides it for release signing.
identity=${CODESIGN_IDENTITY:-}
if [ -z "$identity" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q '"Orange Beam Local Signing"'; then
  identity="Orange Beam Local Signing"
fi
if [ "$(uname -s)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
  echo "Build on an Apple Silicon Mac." >&2
  exit 1
fi
"$SWIFT" build -c release --package-path "$project_dir" --product orange-beam
bin_dir=$("$SWIFT" build -c release --package-path "$project_dir" --product orange-beam --show-bin-path)
mkdir -p "$destination"
stage=$(mktemp -d "$destination/.orangebeam.XXXXXX")
app_dir="$stage/Orange Beam.app"
final="$destination/Orange Beam.app"
cleanup() {
  if [ -d "$stage/previous.app" ] && [ ! -e "$final" ]; then
    mv "$stage/previous.app" "$final" || return 1
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$app_dir/Contents/MacOS"
mkdir -p "$app_dir/Contents/Resources/Licenses"
cp "$bin_dir/orange-beam" "$app_dir/Contents/MacOS/orange-beam"
for resource_bundle in "$bin_dir"/*.bundle; do
  [ -d "$resource_bundle" ] || continue
  cp -R "$resource_bundle" "$app_dir/Contents/Resources/"
done
# Older SwiftPM toolchains can emit flat resource bundles without
# Contents/Info.plist. Normalize to the standard macOS bundle layout; the app
# loader still accepts both layouts at runtime.
for resource_bundle in "$app_dir/Contents/Resources"/*.bundle; do
  [ -d "$resource_bundle" ] || continue
  mkdir -p "$resource_bundle/Contents/Resources"
  for item in "$resource_bundle"/*; do
    [ -e "$item" ] || continue
    item_name=$(basename "$item")
    if [ "$item_name" = "Contents" ]; then
      continue
    fi
    mv "$item" "$resource_bundle/Contents/Resources/"
  done
  if [ ! -f "$resource_bundle/Contents/Info.plist" ]; then
    bundle_name=$(basename "$resource_bundle" .bundle)
    cat > "$resource_bundle/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleIdentifier</key>
	<string>orangebeam.$bundle_name.resources</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$bundle_name</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
</dict>
</plist>
EOF
  fi
done
resource_root="$app_dir/Contents/Resources/OrangeBeam_OrangeBeamAppKit.bundle/Contents/Resources"
for resource_png in RC001-remote-photo.png RC003-remote-photo.png Spotlight-remote-photo.png; do
  if [ ! -f "$resource_root/$resource_png" ]; then
    echo "Missing bundled resource: $resource_png" >&2
    exit 1
  fi
done
# Localized Finder/Launchpad name: 橙现 on Chinese systems, Orange Beam elsewhere.
for lproj in en.lproj zh-Hans.lproj; do
  mkdir -p "$app_dir/Contents/Resources/$lproj"
  cp "$project_dir/assets/$lproj/InfoPlist.strings" "$app_dir/Contents/Resources/$lproj/"
done
cp "$project_dir/assets/Info.plist" "$app_dir/Contents/Info.plist"
cp "$project_dir/assets/AppIcon.icns" "$app_dir/Contents/Resources/AppIcon.icns"
cp "$project_dir/LICENSE" "$project_dir/NOTICE" "$app_dir/Contents/Resources/Licenses/"
# Bundle the open-source OrangeBeam 2ch HAL driver and its install scripts.
mkdir -p "$app_dir/Contents/Resources/AudioDriver"
driver_build=$(mktemp -d "$stage/audio-driver.XXXXXX")
CODESIGN_IDENTITY="$identity" sh "$project_dir/scripts/build-audio-driver.sh" "$driver_build" >/dev/null
cp -R "$driver_build/OrangeBeamAudio.driver" "$app_dir/Contents/Resources/AudioDriver/OrangeBeamAudio.driver"
cp "$project_dir/scripts/install-audio-driver.sh" "$project_dir/scripts/uninstall-audio-driver.sh" "$app_dir/Contents/Resources/AudioDriver/"
cp "$project_dir/driver/README.md" "$app_dir/Contents/Resources/AudioDriver/README.md"
chmod 755 "$app_dir/Contents/Resources/AudioDriver/install-audio-driver.sh" "$app_dir/Contents/Resources/AudioDriver/uninstall-audio-driver.sh"
rm -rf "$driver_build"
if [ -n "$identity" ] && [ "$identity" != "-" ]; then
  codesign --force --sign "$identity" --identifier io.github.woyin.orangebeam \
    --requirements '=designated => identifier "io.github.woyin.orangebeam"' "$app_dir"
else
  # 固定 designated requirement，避免每次重建 cdhash 变化导致 TCC 权限全部重置。
  codesign --force --sign - --identifier io.github.woyin.orangebeam \
    --requirements '=designated => identifier "io.github.woyin.orangebeam"' "$app_dir"
fi
codesign --verify --deep --strict "$app_dir"
plutil -lint "$app_dir/Contents/Info.plist"
if [ -e "$final" ]; then
  identifier=$(plutil -extract CFBundleIdentifier raw "$final/Contents/Info.plist")
  [ "$identifier" = io.github.woyin.orangebeam ] || exit 1
  mv "$final" "$stage/previous.app"
fi
mv "$app_dir" "$final"
echo "$final"
