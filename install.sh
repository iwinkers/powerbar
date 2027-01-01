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

# 原地合并覆盖：不要删掉整个 app 目录再拷新的。删包会让系统把该应用的通知/TCC 授权条目
# 当成孤儿清理，表现为每次升级都要重新授权。rsync --delete 只清理已移除的文件，目录 inode 不变。
if [ -d "$DST" ]; then
  rsync -a --delete "$SRC/" "$DST/"
  chown -R "$(id -u):$(id -g)" "$DST"
else
  cp -R "$SRC" "$DST"
fi

RES="$DST/Contents/Resources"

# libimobiledevice 可执行权限 + 动态库 ad-hoc 签名（与 AirBattery 一致）
chmod +x "$RES/libimobiledevice/bin/"*
codesign --sign - --force "$RES/libimobiledevice/lib/"*.dylib 2>/dev/null || true

# 主包重签：显式指定 entitlements，绝不继承构建产物里的 com.apple.security.get-task-allow。
# 该调试标志会让系统把重打包的应用视为“新应用”，通知授权随之失效、每次升级重新弹窗。
codesign --force --sign "$DEV_ID" --entitlements Entitlements/App.entitlements \
  --preserve-metadata=identifier,flags,requirements "$DST"

codesign --verify --deep --strict "$DST"

if codesign -d --entitlements - "$DST" 2>/dev/null | grep -q "get-task-allow"; then
  echo "错误：装机包仍带 com.apple.security.get-task-allow，通知授权会被重置" >&2
  exit 1
fi

# 注销 xcodebuild 自动注册的 build 产物副本，避免在 /Applications 与构建副本之间重复绑定
"$LSR" -u "$SRC" 2>/dev/null || true
"$LSR" -u "$SRC/Contents/PlugIns/PowerBarWidget.appex" 2>/dev/null || true

# 宿主与小组件扩展都要重新注册。只注册宿主时，LaunchServices 里 appex 的版本记录仍是旧值，
# chronod 会报 WidgetArchiver.ValidationError.bundleStubNotSupported
# （"Bundle version did not match; LaunchServices DB may need to be rebuilt"），
# 表现为小组件一直停在灰环占位。
"$LSR" -f -R -trusted "$DST"
"$LSR" -f -R -trusted "$DST/Contents/PlugIns/PowerBarWidget.appex" 2>/dev/null || true

# 退出旧版小组件扩展与 chronod：这两者缓存的是重注册之前读到的旧 appex 元数据/旧镜像。
# 必须放在 lsregister 之后重启，chronod 重启后才会按新注册信息重建扩展会话；
# 顺序反了等于白杀（本机 1.40.158 排查时踩过：先杀后注册，日志仍报 bundle version did not match）。
for pid in $(pgrep -f "PowerBarWidget.appex/Contents/MacOS" 2>/dev/null); do
  [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null || true
done
for pid in $(pgrep -f "ChronoCore.framework/Support/chronod" 2>/dev/null); do
  [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null || true
done
sleep 2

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
