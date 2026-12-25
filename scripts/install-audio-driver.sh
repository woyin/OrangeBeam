#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
if [ "$(/usr/bin/id -u)" = 0 ]; then
  if [ -n "${ORANGE_BEAM_HAL_DIR:-}${ORANGE_BEAM_SKIP_AUDIO_RESTART:-}" ]; then
    echo '管理员模式不接受测试环境覆盖' >&2
    exit 2
  fi
  unset TMPDIR
elif [ -z "${ORANGE_BEAM_HAL_DIR:-}" ] || [ "${ORANGE_BEAM_SKIP_AUDIO_RESTART:-}" != 1 ]; then
  echo '非管理员运行必须指定隔离目录并跳过音频重启' >&2
  exit 2
fi
if [ "$#" -ne 1 ] && [ "$#" -ne 2 ]; then
  echo "usage: install-audio-driver.sh SOURCE.driver" >&2
  exit 2
fi
source_driver=$1
hal_dir=${ORANGE_BEAM_HAL_DIR:-/Library/Audio/Plug-Ins/HAL}
driver_name="OrangeBeamAudio.driver"
destination="$hal_dir/$driver_name"
binary_name="OrangeBeamAudio"

verify_driver() {
  bundle=$1
  plist="$bundle/Contents/Info.plist"
  binary="$bundle/Contents/MacOS/$binary_name"
  [ -d "$bundle" ] && [ ! -L "$bundle" ] && [ -f "$plist" ] && [ -f "$binary" ] && [ -x "$binary" ] || return 1
  links=$(/usr/bin/find "$bundle" ! -type f ! -type d -print) || return 1
  [ -z "$links" ] || return 1
  [ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$plist")" = io.github.woyin.orangebeam.audio ] || return 1
  [ "$(/usr/bin/plutil -extract CFBundleExecutable raw -o - "$plist")" = "$binary_name" ] || return 1
  /usr/bin/codesign --verify --deep --strict -R='identifier "io.github.woyin.orangebeam.audio"' "$bundle" || return 1
  if [ -n "$expected" ]; then
    digest=$(/usr/bin/shasum -a 256 < "$binary") || return 1
    [ "${digest%% *}" = "$expected" ] || return 1
  fi
}
expected=${2:-}
if [ "${source_driver##*/}" != "$driver_name" ] || ! verify_driver "$source_driver"; then
  echo "驱动包不完整：$source_driver" >&2
  exit 2
fi

mkdir -p "$hal_dir"
stage=$(mktemp -d "$hal_dir/.orangebeam-audio.XXXXXX")
cleanup() {
  if [ -e "$stage/previous.driver" ] || [ -L "$stage/previous.driver" ]; then
    if [ ! -e "$destination" ] && [ ! -L "$destination" ]; then
      /bin/mv "$stage/previous.driver" "$destination" || return 1
    fi
  fi
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

/usr/bin/ditto --norsrc --noextattr --noqtn --noacl "$source_driver" "$stage/$driver_name"
staged="$stage/$driver_name"
verify_driver "$staged"
if [ "$(id -u)" = "0" ]; then
  /usr/sbin/chown -R root:wheel "$staged"
fi
/usr/bin/find "$staged" -type d -exec /bin/chmod 755 {} \;
/usr/bin/find "$staged" -type f -exec /bin/chmod 644 {} \;
/bin/chmod 755 "$staged/Contents/MacOS/$binary_name"
/usr/bin/plutil -lint "$staged/Contents/Info.plist" >/dev/null
/usr/bin/codesign --verify --deep --strict "$staged" >/dev/null

backup=""
if [ -e "$destination" ] || [ -L "$destination" ]; then
  backup="$stage/previous.driver"
  /bin/mv "$destination" "$backup"
fi

if ! /bin/mv "$staged" "$destination"; then
  echo "安装橙现音频驱动失败" >&2
  exit 1
fi
if [ -n "$backup" ]; then
  rm -rf "$backup"
fi

restart_audio_service() {
  if [ "${ORANGE_BEAM_SKIP_AUDIO_RESTART:-}" = "1" ]; then
    echo "已跳过系统音频服务重启（测试模式）"
    return 0
  fi
  if /usr/bin/pgrep -qx coreaudiod; then
    if /usr/bin/killall coreaudiod; then
      echo "已重启系统音频服务"
    else
      echo "驱动已就绪，但重启系统音频服务失败；请重启 Mac 后生效。" >&2
    fi
  else
    echo "系统音频服务未运行，无需重启。"
  fi
}
restart_audio_service
echo "已安装 OrangeBeam 2ch 虚拟音频驱动"
