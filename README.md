# 小电表 PowerBar

macOS 菜单栏常驻的整机功耗与硬件监控工具：实时功率、充电功率、CPU / 内存 / 硬盘占用、网络速率、接口与外接设备一览，纯原生 Swift + SwiftUI 实现，无 Dock 图标。

- 当前版本：**1.40.154（build 221）**
- Bundle ID：`com.shaonian.powerbar`
- 安装路径：`/Applications/小电表.app`
- 系统要求：macOS 14 及以上（Apple Silicon / Intel）

## 功能一览

### 菜单栏
- 实时整机功耗（⚡ 闪电）与外接电源充电功率（🔌 插头），无电池机型显示「市电」
- 处理器 / 内存 / 硬盘 三组胶囊量柱：名称竖排、外框随深浅色自动取色、按占用比例填充，分级配色随当前主题
- 上行 / 下行网络速率（MB/s，每 10 秒平均），数字槽位固定不跳变
- 支持开机自启；量柱顺序、显示精度、主题色与玻璃效果固定为默认值
- 右键「端口占用」打开独立面板：本机全部 TCP 监听端口按应用聚合，附 App 图标、端口与 PID，打开时刷新（5 分钟内不重复采集），无需 root；第三方应用可在面板内点停用按钮退出并释放端口（二次确认），包内 helper 引擎/插件归属宿主主 App 一并退出，系统守护进程与自家进程不提供停用
- 右键「功耗最高前 10」打开独立面板：按应用聚合 CPU 占用排行，附 App 图标与 CPU%，采集与图标解析口径同端口占用
- 右键「网速测试」打开独立面板：依次测量延迟、下载与上传带宽（Mbps），支持开始 / 取消与再次测速，结果保留在本次会话内
- 右键「应用音量」打开独立面板：基于 Core Audio 进程增益，单独调节各已发声应用的播放音量（0–100%，含静音），仅对当前默认输出设备生效；需 macOS 14.2 及以上

### 左键详情面板
- 实时功耗大数字 + 今日 / 本月累计用电，平均 / 高峰 / 最低
- 电源状态：充电功率与电量、外接电源 / 电池供电、市电
- CPU、内存两张等大卡片（百分比 + 进度条 + 明细）
- 每块硬盘一张卡片：读取 / 写入 / 温度 / 健康度、通电时长 / 循环次数、历史读写、异常关机与严重警告；外置盘读不到的指标直接不显示占位行
- 接口与设备：雷雳 / USB-C 口状态与链路速率、USB 外接设备、显示器、网络打印机、有线网口与对端路由器、外置存储，每天扫描一次
- 设备电量：iPhone / iPad / Apple Watch、HID 键鼠、本机电池与局域网推送的另一台 Mac，每行显示名称、传输方式、充电态与电量百分比；离线设备保留为 --

### 桌面小组件
- 中号（systemMedium）桌面小组件：四列八个电量圆环，按类型优先级或电量高低排序，显示设备图标、电量百分比与充电闪电；快照随主 App 采集更新，900 秒兜底轮询
- 右键菜单「小组件设备」：切换设备排序方案、单独隐藏 / 显示某台设备；「刷新小组件」立即重采电量并刷新时间线

### 其他
- 内置更新检查：启动后静默比对远端版本，有新版弹窗（立即更新 / 稍后 / 跳过此版本），可一键下载覆盖安装
- 浅色／深色双主题图标，随系统外观自动切换
- 左键详情面板采用圆角胶囊风格：胶囊进度条、圆形图标徽章、网络胶囊标签；主题色固定为婴儿蓝预设
- 接口设备去重（同一台打印机不在 USB 与网络列表重复出现，USB 实体行优先），USB 外设显示链路速率（10 Gbps / 5 Gbps / 480 Mbps 等）
- 功耗优化：数值未变不重绘、空闲不轮询、休眠时暂停所有定时器、唤醒后补采一次
- 功耗读数来自 Apple SMC 的 PSTR 键，无需 root 权限；硬盘 SMART 来自 IOKit，网络流量来自网卡计数器

## 下载安装

前往 [Releases](https://github.com/iwinkers/powerbar/releases) 下载最新的 `PowerBar-<版本>.dmg`，打开后把「小电表」拖入 Applications 文件夹。

> 本 App 为本地自签名、未做公证。首次打开若提示「无法验证开发者」，在 **系统设置 › 隐私与安全性** 中点「仍要打开」即可。

## 从源码构建

工程由 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 生成，主 App 目标 + 内嵌 WidgetKit 中号电量小组件扩展：

```bash
# 1. 生成 Xcode 工程
xcodegen generate

# 2. Release 构建（编译并签名主 App）
xcodebuild -project PowerBar.xcodeproj -scheme PowerBar -configuration Release \
  -derivedDataPath build/dd-rel -destination 'platform=macOS' build
```

产物位于 `build/dd-rel/Build/Products/Release/PowerBar.app`；`install.sh` 负责复制到 `/Applications`、捆绑 libimobiledevice 工具链、重签并注册 LaunchServices。

**签名与装机规范（升级不得重置系统授权）**：

- 构建配置必须保持 `CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO`。否则 Xcode 用本地开发证书签名时会自动注入调试标志 `com.apple.security.get-task-allow`，系统会把重打包后的应用当成新应用，通知等授权随之失效、每次升级重新弹窗。
- `install.sh` 重签时显式传 `--entitlements Entitlements/App.entitlements`，不要用 `--preserve-metadata=entitlements` 继承构建产物；脚本收尾会校验装机包不得残留 `get-task-allow`。
- 装机必须**原地合并覆盖**（`rsync -a --delete`），绝不 `rm -rf` 删除整个 app 再拷新的——删包会让系统把该应用的通知 / TCC 授权条目当孤儿清理。
- 通知授权只在 `authorizationStatus == .notDetermined` 时申请；启动日志会记录当前授权状态（0 未决定 / 1 拒绝 / 2 允许），升级后可直接对照是否被重置。
- 读麦克风（分贝仪）必须保留 `Entitlements/App.entitlements` 里的 `com.apple.security.device.audio-input`。开启 hardened runtime 后缺这条 entitlement，tccd 会直接拒绝 `kTCCServiceMicrophone` 且**不弹授权框**，日志只会出现 `requires entitlement com.apple.security.device.audio-input but it is missing`；Info.plist 里同时要有 `NSMicrophoneUsageDescription`。
- 更新提示：后台静默检查发现新版本走**系统通知**（同一版本只提醒一次，点通知即下载安装）；用户主动点「检查更新」仍用确认框，自动更新开启时直接静默安装。

**小组件（appex）注册规范**：

- 覆盖安装换掉 appex 的 `CFBundleVersion` 后，LaunchServices 不会自动重新扫描扩展。chronod 校验时会对不上版本，日志报 `WidgetKit.WidgetArchiver.ValidationError.bundleStubNotSupported ... "Bundle version did not match; LaunchServices DB may need to be rebuilt"` 与 `CHSErrorDomain 1050 timelineReloadFailed`，桌面小组件停在灰环占位。
- 正确顺序：注销旧副本（构建产物 / 挂载的 DMG 卷内副本）→ 重注册宿主 → **重注册 `Contents/PlugIns/PowerBarWidget.appex`** → 最后才 `kill -9` appex 进程与 `chronod`。顺序反了（先杀后注册）等于白杀，chronod 会带着旧元数据重启。
- 只 `killall chronod` 不重注册通常无效；两件事都做才能让时间线重新生成（容器 `Data/SystemData/com.apple.chrono/timelines` 下的 `.chrono-timeline` 会刷新出新的 mtime 与体积）。
- 跨机装机（另一台 Mac 用 DMG 覆盖）不要只 `rsync`，统一跑 `scripts/install-from-dmg.sh <dmg 路径>`，脚本已包含退出旧进程、原地合并覆盖、注销卷内副本、重注册宿主与 appex、重启 appex/chronod、签名校验。

Info.plist 中 `CFBundleShortVersionString` / `CFBundleVersion` 分别对应短版本号与 build 号。

### 发版与下载链路

- 内置更新以清单应用存储（国内边缘，匿名直链）为主下载源：DMG 上传到清单应用存储后，把返回的 `download_url` 填入 `latest.json` 的 `dmg`；GitHub Release 仅作镜像，地址记入 `github` 字段。
- GitHub Release 下载在国内常被限速到约 10 KB/s，**不要**把 `dmg` 指向 GitHub 直链；Release 页面挂 DMG 仅供手动下载。
- 每次发版同步更新 `latest.json`（仓库内与清单应用目录各一份），重新部署清单应用并匿名核验版本与直链可达。

## 目录结构

```
powerbar-github/
├── Sources/
│   ├── PowerBar/        # 主 App：菜单栏、面板、更新检查与安装器、C 探针、应用音量增益引擎（AudioMixer.swift）
│   ├── App/             # 设备电量采集（HID 外设、libimobiledevice 接入的 Apple 设备）
│   ├── Widget/          # 中号桌面电量小组件（WidgetKit appex）
│   └── Shared/          # 设备电量模型、共享容器快照与偏好备份
├── Resources/           # 图标、双主题 Assets.car、libimobiledevice 工具链
├── scripts/             # 局域网 MacBook 电量接收 / 推送脚本与 launchd 配置
├── docs/
│   └── 使用说明.md
├── project.yml          # XcodeGen 工程定义
├── install.sh           # 本机构建后的部署 / 签名 / LaunchServices 注册 / 小组件重启脚本
├── scripts/install-from-dmg.sh  # 跨机用 DMG 覆盖安装（含 appex 注册与 chronod 重启）
├── releases/            # 发版安装包（不入库）
├── latest.json          # 远端更新清单
└── README.md
```

## 许可

[MIT License](LICENSE)
