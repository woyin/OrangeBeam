#!/bin/sh
set -eu
if [ "$#" -ne 1 ]; then
  echo "usage: install-audio-driver.sh SOURCE.driver" >&2
  exit 2
fi
source_driver=$1
hal_dir=${ORANGE_BEAM_HAL_DIR:-/Library/Audio/Plug-Ins/HAL}
driver_name="OrangeBeamAudio.driver"
destination="$hal_dir/$driver_name"
binary_name="OrangeBeamAudio"

if [ ! -d "$source_driver" ] || [ ! -f "$source_driver/Contents/Info.plist" ] || [ ! -x "$source_driver/Contents/MacOS/$binary_name" ]; then
  echo "驱动包不完整：$source_driver" >&2
  exit 2
fi

mkdir -p "$hal_dir"
stage=$(mktemp -d "${TMPDIR:-/tmp}/orangebeam-audio-installing.XXXXXX")
cleanup() {
  rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

/usr/bin/ditto --norsrc --noextattr --noqtn --noacl "$source_driver" "$stage/$driver_name"
staged="$stage/$driver_name"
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
  backup="$hal_dir/.$driver_name.backup.$$"
  rm -rf "$backup"
  /bin/mv "$destination" "$backup"
fi

if ! /bin/mv "$staged" "$destination"; then
  if [ -n "$backup" ] && [ -e "$backup" ]; then
    /bin/mv "$backup" "$destination" || true
  fi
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
