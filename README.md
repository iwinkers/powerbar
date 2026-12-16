# 小电表 PowerBar

macOS 菜单栏常驻的整机功耗与硬件监控工具：实时功率、充电功率、CPU / 内存 / 硬盘占用、网络速率、接口与外接设备一览，纯原生 Swift + SwiftUI 实现，无 Dock 图标。

- 当前版本：**1.40.10（build 77）**
- Bundle ID：`com.shaonian.powerbar`
- 安装路径：`/Applications/小电表.app`
- 系统要求：macOS 13 及以上（Apple Silicon / Intel）

## 功能一览

### 菜单栏
- 实时整机功耗（⚡ 闪电）与外接电源充电功率（🔌 插头），无电池机型显示「市电」
- CPU / RAM / SSD 三组胶囊量柱：名称竖排、外框随深浅色自动取色、按占用比例填充，分级配色随当前主题
- 上行 / 下行网络速率（MB/s，每 10 秒平均），数字槽位固定不跳变
- 刷新频率、显示精度、量柱顺序、主题色均可在右键菜单调整并记忆；支持开机自启

### 左键详情面板
- 实时功耗大数字 + 今日 / 本月累计用电，平均 / 高峰 / 最低
- 电源状态：充电功率与电量、外接电源 / 电池供电、市电
- CPU、内存两张等大卡片（百分比 + 进度条 + 明细）
- 每块硬盘一张卡片：读取 / 写入 / 温度 / 健康度、通电时长 / 循环次数、历史读写、异常关机与严重警告；外置盘读不到的指标直接不显示占位行
- 接口与设备：雷雳 / USB-C 口状态与链路速率、USB 外接设备、显示器、网络打印机、有线网口与对端路由器、外置存储，每天扫描一次

### 其他
- 内置更新检查：启动后静默比对远端版本，有新版弹窗（立即更新 / 稍后 / 跳过此版本），可一键下载覆盖安装
- 浅色／深色双主题图标，随系统外观自动切换
- 左键详情面板采用圆角胶囊风格：胶囊进度条、圆形图标徽章、网络胶囊标签；内置薄荷绿 / 薰衣草紫 / 蜜桃粉 / 婴儿蓝 / 暖阳黄五套主题预设，也可打开系统调色盘自定义取色，选择自动记忆
- 接口设备去重（同一台打印机不在 USB 与网络列表重复出现，USB 实体行优先），USB 外设显示链路速率（10 Gbps / 5 Gbps / 480 Mbps 等）
- 功耗优化：数值未变不重绘、空闲不轮询、休眠时暂停所有定时器、唤醒后补采一次
- 功耗读数来自 Apple SMC 的 PSTR 键，无需 root 权限；硬盘 SMART 来自 IOKit，网络流量来自网卡计数器

## 下载安装

前往 [Releases](https://github.com/iwinkers/powerbar/releases) 下载最新的 `PowerBar-<版本>.dmg`，打开后把「小电表」拖入 Applications 文件夹。

> 本 App 为本地自签名、未做公证。首次打开若提示「无法验证开发者」，在 **系统设置 › 隐私与安全性** 中点「仍要打开」即可。

## 从源码构建

```bash
# 1. 编译探针 C 文件
clang -O2 -c Sources/MediaProbe.c -o /tmp/MediaProbe.o

# 2. 编译主程序
swiftc -O -target arm64-apple-macos13.0 \
  -import-objc-header Sources/MediaProbe.h \
  /tmp/MediaProbe.o -o PowerBar.bin Sources/PowerBar.swift
```

产物按 `PowerBar.app/Contents/MacOS/PowerBar` 放入应用包，Info.plist 中 `CFBundleShortVersionString` / `CFBundleVersion` 分别对应短版本号与 build 号。

## 目录结构

```
powerbar-github/
├── Sources/
│   ├── PowerBar.swift    # 主程序（菜单栏、面板、更新检查与安装器）
│   ├── MediaProbe.c      # 硬盘 SMART / 容量探针
│   └── MediaProbe.h
├── docs/
│   └── 使用说明.md
├── releases/             # 发版安装包（不入库）
├── latest.json           # 远端更新清单
└── README.md
```

## 许可

[MIT License](LICENSE)
