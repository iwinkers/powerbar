#!/bin/bash
# 跨机装机（另一台 Mac 用 DMG 覆盖安装）：rsync 装包 + LaunchServices 重注册 + 重启小组件宿主。
#
# 为什么不能只 rsync：
#   1. 挂载 DMG 后系统会把卷内的「小电表.app」和 appex 注册进 LaunchServices，卸载卷后这些记录
#      变成指向已消失路径的 stub，chronod 记住它们就会报 bundleStubNotSupported 把小组件挂掉；
#   2. 覆盖安装换了 appex 的 CFBundleVersion，但 LaunchServices 没重新扫描，chronod 校验时会报
#      "Bundle version did not match; LaunchServices DB may need to be rebuilt"。
#   所以顺序固定为：装包 → 注销卷内副本 → 重注册 /Applications 宿主与 appex → 重启 appex/chronod。
set -e

APP_NAME="小电表.app"
DST="/Applications/$APP_NAME"
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
DMG="${1:-}"

if [ -z "$DMG" ] || [ ! -f "$DMG" ]; then
  echo "用法: $0 /path/to/PowerBar-<版本>.dmg" >&2
  exit 2
fi

MOUNT=/tmp/pbinstall-mnt
mkdir -p "$MOUNT"
hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MOUNT" >/dev/null

# 先退出正在运行的旧版本，避免覆盖正在执行的二进制
osascript -e 'tell application "小电表" to quit' 2>/dev/null || true
pkill -9 -f "PowerBar.app/Contents/MacOS/PowerBar" 2>/dev/null || true
sleep 1

# 原地合并覆盖：不要删整个目录，删包会让通知/TCC 授权条目变孤儿，每次升级都要重新授权
rsync -a --delete "$MOUNT/$APP_NAME/" "$DST/"

# 注销卷内副本（否则 chronod 可能继续指向 /Volumes 下的 stub）
"$LSR" -u "$MOUNT/$APP_NAME" 2>/dev/null || true
"$LSR" -u "$MOUNT/$APP_NAME/Contents/PlugIns/PowerBarWidget.appex" 2>/dev/null || true
hdiutil detach "$MOUNT" >/dev/null 2>&1 || true

# 宿主与 appex 都重注册（只注册宿主会留下旧的 appex 版本记录）
"$LSR" -f -R -trusted "$DST"
"$LSR" -f -R -trusted "$DST/Contents/PlugIns/PowerBarWidget.appex" 2>/dev/null || true

# 重注册之后再重启，chronod 才会按新记录重建小组件扩展会话
for pid in $(pgrep -f "PowerBarWidget.appex/Contents/MacOS" 2>/dev/null); do
  [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null || true
done
for pid in $(pgrep -f "ChronoCore.framework/Support/chronod" 2>/dev/null); do
  [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null || true
done
sleep 2

open -a "$DST"
sleep 2

codesign --verify --deep --strict "$DST"
echo "已安装: $DST  $(defaults read "$DST/Contents/Info.plist" CFBundleShortVersionString) ($(defaults read "$DST/Contents/Info.plist" CFBundleVersion))"
