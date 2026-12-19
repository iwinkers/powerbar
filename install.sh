#!/bin/bash
# 构建后部署：把 Release 产物安装到 /Applications，捆绑 libimobiledevice 工具链并签名。
set -e
cd "$(dirname "$0")"

APP_NAME="小电表.app"
SRC="build/dd-rel/Build/Products/Release/PowerBar.app"
DST="/Applications/$APP_NAME"
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
DEV_ID="Apple Development: iwinkers@icloud.com (6UDYWU594S)"

# 终止旧进程（osascript 退出菜单栏 App；pkill 兜底，命令行受限时可能无效）
osascript -e 'tell application "小电表" to quit' 2>/dev/null || true
pkill -9 -f "PowerBar.app/Contents/MacOS/PowerBar" 2>/dev/null || true
sleep 1

rm -rf "$DST"
cp -R "$SRC" "$DST"

RES="$DST/Contents/Resources"

# libimobiledevice 可执行权限 + 动态库 ad-hoc 签名（与 AirBattery 一致）
chmod +x "$RES/libimobiledevice/bin/"*
codesign --sign - --force "$RES/libimobiledevice/lib/"*.dylib 2>/dev/null || true

# 主包重签：纳入新加入的资源，保留 appex 原签名与授权
codesign --force --sign "$DEV_ID" --preserve-metadata=entitlements,identifier,flags "$DST"

codesign --verify --deep --strict "$DST"

# 退出旧版小组件扩展与 chronod：覆盖安装后旧 appex/chronod 仍驻留被替换前的旧镜像，
# 会把组件时间线回退到灰环占位。杀掉后 chronod 由 launchd 自动拉起，并从新包重建扩展会话。
for pid in $(pgrep -f "PowerBarWidget.appex/Contents/MacOS" 2>/dev/null); do
  [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null || true
done
for pid in $(pgrep -f "ChronoCore.framework/Support/chronod" 2>/dev/null); do
  [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null || true
done

# 注销 xcodebuild 自动注册的 build 产物副本，避免桌面组件在 /Applications 与构建副本之间
# 重复绑定（重复注册会导致覆盖升级后小组件绑定到旧镜像、回退黑卡/灰环占位）。
"$LSR" -u "$SRC" 2>/dev/null || true
"$LSR" -u "$SRC/Contents/PlugIns/PowerBarWidget.appex" 2>/dev/null || true
"$LSR" -f -R -trusted "$DST"

# 部署局域网电量接收服务（mini 端常驻，接收另一台 Mac 推送的电量）
REMOTE_DIR="$HOME/Library/Application Support/PowerBar"
mkdir -p "$REMOTE_DIR"
cp scripts/remote_battery_server.py "$REMOTE_DIR/"
chmod +x "$REMOTE_DIR/remote_battery_server.py"
mkdir -p "$HOME/Library/LaunchAgents"
# 卸载旧外设电量服务与旧 plist
launchctl unload "$HOME/Library/LaunchAgents/com.iwinkers.devicebattery.remote.plist" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.iwinkers.devicebattery.remote.plist"
cp scripts/com.shaonian.powerbar.remote.plist "$HOME/Library/LaunchAgents/"
launchctl unload "$HOME/Library/LaunchAgents/com.shaonian.powerbar.remote.plist" 2>/dev/null || true
launchctl load "$HOME/Library/LaunchAgents/com.shaonian.powerbar.remote.plist" 2>/dev/null || true

echo "已安装: $DST"
defaults read "$DST/Contents/Info.plist" CFBundleShortVersionString
defaults read "$DST/Contents/Info.plist" CFBundleVersion
