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
hal_dir=${ORANGE_BEAM_HAL_DIR:-/Library/Audio/Plug-Ins/HAL}
destination="$hal_dir/OrangeBeamAudio.driver"

removed=0
if [ -e "$destination" ] || [ -L "$destination" ]; then
  if [ -L "$destination" ] || [ -L "$destination/Contents" ] || [ -L "$destination/Contents/Info.plist" ] ||
     [ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$destination/Contents/Info.plist")" != io.github.woyin.orangebeam.audio ] ||
     [ "$(/usr/bin/plutil -extract CFBundleExecutable raw -o - "$destination/Contents/Info.plist")" != OrangeBeamAudio ] ||
     ! /usr/bin/codesign --verify --deep --strict -R='identifier "io.github.woyin.orangebeam.audio"' "$destination"; then
    echo '拒绝移除身份不符的驱动' >&2
    exit 2
  fi
  stage=$(mktemp -d "$hal_dir/.orangebeam-audio.XXXXXX")
  if /bin/mv "$destination" "$stage/OrangeBeamAudio.driver"; then
    rm -rf "$stage"
    removed=1
  else
    rm -rf "$stage"
    echo "移除橙现音频驱动失败" >&2
    exit 1
  fi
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
      echo "驱动已移除，但重启系统音频服务失败；请重启 Mac 后生效。" >&2
    fi
  else
    echo "系统音频服务未运行，无需重启。"
  fi
}
if [ "$removed" = "1" ]; then
  restart_audio_service
  echo "已卸载 OrangeBeam 2ch 虚拟音频驱动"
else
  echo "未安装橙现音频驱动，无需卸载"
fi
