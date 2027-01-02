import Cocoa
import SwiftUI
import Combine
import ServiceManagement
import IOKit
import WidgetKit
import UserNotifications


// MARK: - 内置更新检查

/// 远端清单固定地址（公开匿名访问；每次发版重新部署覆盖同一文件）
private let manifestURLString = "https://4kqhmdv8xdwku.doubao.link/app/app_17kzgqj9j7k/latest.json"


struct RemoteRelease: Codable {
    let version: String
    let build: Int?
    let dmg: String
    let notes: String?
    let releasedAt: String?
}


func versionParts(_ s: String) -> [Int] {
    s.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
}


func versionNewer(_ remote: String, than local: String) -> Bool {
    let a = versionParts(remote)
    let b = versionParts(local)
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x != y { return x > y }
    }
    return false
}


final class UpdateChecker {
    static let shared = UpdateChecker()
    private var task: URLSessionDataTask?
    /// 请求代次：被新检查取消的旧请求回调直接丢弃，避免过期结果覆盖最新结果
    private var requestToken = 0

    enum UpdateError: Error { case invalidURL, badResponse }

    func check(completion: @escaping (Result<RemoteRelease, Error>) -> Void) {
        guard let url = URL(string: manifestURLString) else {
            completion(.failure(UpdateError.invalidURL)); return
        }
        // 重复触发检查时先取消上一个未完成的请求，避免叠加多个后台 dataTask
        task?.cancel()
        requestToken += 1
        let token = requestToken
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15
        task = URLSession.shared.dataTask(with: req) { data, _, error in
            DispatchQueue.main.async {
                guard token == self.requestToken else { return }
                if let error = error {
                    AppLogger.shared.error("检查更新失败：\(error.localizedDescription)")
                    completion(.failure(error)); return
                }
                guard let data = data,
                      let release = try? JSONDecoder().decode(RemoteRelease.self, from: data),
                      URL(string: release.dmg) != nil else {
                    AppLogger.shared.error("检查更新：清单解析失败")
                    completion(.failure(UpdateError.badResponse)); return
                }
                AppLogger.shared.update("检查更新成功：最新 v\(release.version)")
                completion(.success(release))
            }
        }
        task?.resume()
    }
}

// MARK: - 一键下载覆盖


// MARK: - 一键下载覆盖

final class UpdateInstaller: NSObject, URLSessionDownloadDelegate {
    static let shared = UpdateInstaller()

    private static let appPath = "/Applications/小电表.app"
    private static let binaryName = "PowerBar"
    /// 旧版备份目录（用户态），替换失败时据此回滚
    private static let backupAppPath = NSHomeDirectory() + "/Library/Application Support/PowerBar/backup/小电表.app"

    private var session: URLSession?
    private var release: RemoteRelease?
    private var loadingWindow: NSWindow?
    private var loadingLabel: NSTextField?
    private var bar: NSProgressIndicator?
    private var cancelButton: NSButton?
    private var running = false
    private var cancelled = false
    private var resumeData: Data?
    private var retryCount = 0
    private let maxRetries = 3

    var isRunning: Bool { running }

    func begin(_ rel: RemoteRelease) {
        if running { return }
        running = true
        cancelled = false
        release = rel
        retryCount = 0
        resumeData = nil
        AppLogger.shared.update("开始下载 v\(rel.version)")
        showLoading("正在下载 v\(rel.version)…")
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
        session = s
        startDownload()
    }

    /// 首次下载或续传：有断点数据用 resumeData 续传，否则从头下载
    private func startDownload() {
        guard let rel = release, let url = URL(string: rel.dmg) else {
            fail("下载地址无效"); return
        }
        let task: URLSessionDownloadTask
        if let rd = resumeData {
            task = session!.downloadTask(withResumeData: rd)
        } else {
            task = session!.downloadTask(with: url)
        }
        task.resume()
    }

    // MARK: 进度窗

    private func showLoading(_ text: String) {
        if loadingWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 132),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = true
            w.level = .modalPanel
            w.isReleasedWhenClosed = false

            let effect = NSVisualEffectView(frame: w.contentView?.bounds ?? .zero)
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 16
            effect.layer?.masksToBounds = true
            effect.autoresizingMask = [.width, .height]

            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = .labelColor
            label.frame = NSRect(x: 22, y: 84, width: 276, height: 20)
            label.autoresizingMask = [.width]

            let b = NSProgressIndicator(frame: NSRect(x: 22, y: 56, width: 276, height: 8))
            b.style = .bar
            b.isIndeterminate = false
            b.minValue = 0
            b.maxValue = 1
            b.doubleValue = 0
            b.controlSize = .small

            let cancel = NSButton(frame: NSRect(x: 214, y: 18, width: 84, height: 26))
            cancel.title = "取消"
            cancel.bezelStyle = .rounded
            cancel.controlSize = .small
            cancel.target = self
            cancel.action = #selector(cancelInstall)
            cancel.autoresizingMask = [.minXMargin]

            effect.addSubview(label)
            effect.addSubview(b)
            effect.addSubview(cancel)
            w.contentView = effect
            w.center()
            loadingWindow = w
            loadingLabel = label
            bar = b
            cancelButton = cancel
        }
        loadingLabel?.stringValue = text
        cancelButton?.isEnabled = true
        loadingWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeLoading() {
        loadingWindow?.orderOut(nil)
        loadingWindow = nil
        loadingLabel = nil
        bar = nil
        cancelButton = nil
    }

    /// 取消下载：中止会话、关闭进度框，不弹失败提示
    @objc private func cancelInstall() {
        cancelled = true
        running = false
        session?.invalidateAndCancel()
        session = nil
        try? FileManager.default.removeItem(atPath: NSTemporaryDirectory() + "powerbar-update.dmg")
        closeLoading()
    }

    private func setProgress(_ v: Double) {
        bar?.doubleValue = max(0, min(1, v))
    }

    private func fail(_ message: String) {
        AppLogger.shared.error("更新失败：\(message)")
        running = false
        cancelled = false
        session = nil
        closeLoading()
        let a = NSAlert()
        a.messageText = "更新失败"
        a.informativeText = message
        a.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        setProgress(p)
        if let rel = release {
            loadingLabel?.stringValue = "正在下载 v\(rel.version)…  \(Int(p * 100))%"
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        resumeData = nil
        retryCount = 0
        let dmgPath = NSTemporaryDirectory() + "powerbar-update.dmg"
        try? FileManager.default.removeItem(atPath: dmgPath)
        do {
            try FileManager.default.moveItem(at: location, to: URL(fileURLWithPath: dmgPath))
        } catch {
            AppLogger.shared.error("安装包保存失败：\(error.localizedDescription)")
            fail("保存安装包失败：\(error.localizedDescription)")
            return
        }
        AppLogger.shared.update("安装包下载完成，开始校验安装")
        loadingLabel?.stringValue = "正在校验安装包…"
        setProgress(1)
        install(dmgPath: dmgPath)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard running, !cancelled else { return }
        guard let error = error else { return }
        // 取回断点续传数据（服务端不支持 Range 时退化为从头下载）
        if let rd = (error as NSError).userInfo["NSURLSessionDownloadTaskResumeData"] as? Data {
            resumeData = rd
        }
        guard retryCount < maxRetries else {
            AppLogger.shared.error("更新下载失败（已重试 \(maxRetries) 次）：\(error.localizedDescription)")
            fail("下载中断（已重试 \(maxRetries) 次）：\(error.localizedDescription)")
            return
        }
        retryCount += 1
        let backoff = [1, 2, 4][min(retryCount, 3) - 1]
        AppLogger.shared.update("下载中断，第 \(retryCount)/\(maxRetries) 次重试（\(backoff)s 后）：\(error.localizedDescription)")
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(backoff)) { [weak self] in
            guard let self, self.running, !self.cancelled else { return }
            self.startDownload()
        }
    }

    // MARK: 覆盖安装

    @discardableResult
    private func runTool(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let errPipe = Pipe()
        p.standardError = errPipe
        // stderr 独立并发读取，避免错误输出塞满管道缓冲区导致等待退出死锁
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        do { try p.run() } catch { return -1 }
        // 20 秒超时兜底：工具挂住时强制终止，避免安装后台队列被永久卡住
        let deadline = DispatchTime.now() + .seconds(20)
        while p.isRunning {
            if DispatchTime.now() > deadline { p.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func install(dmgPath: String) {
        guard let rel = release else { return }
        let mountPoint = NSTemporaryDirectory() + "powerbar-update-mount"
        let stage = NSTemporaryDirectory() + "powerbar-update-app"

        try? FileManager.default.removeItem(atPath: mountPoint)
        try? FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: stage)
        try? FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: true)

        // 进入解压/替换阶段后禁止取消，避免中途覆盖安装包
        cancelButton?.isEnabled = false
        loadingLabel?.stringValue = "正在解压安装包…"

        // 挂载 / 解压 / 签名校验 / 版本比对均派到后台队列，避免 hdiutil/ditto/codesign 阻塞主线程
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }

            let st = self.runTool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-quiet", "-mountpoint", mountPoint, dmgPath])
            guard st == 0 else {
                DispatchQueue.main.async { self.fail("无法挂载安装包（hdiutil \(st)）") }
                return
            }

            let items = (try? FileManager.default.contentsOfDirectory(atPath: mountPoint)) ?? []
            guard let appName = items.first(where: { $0.hasSuffix(".app") }) else {
                self.runTool("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
                DispatchQueue.main.async { self.fail("安装包里没有找到 App") }
                return
            }

            let srcApp = mountPoint + "/" + appName
            let stagedApp = stage + "/" + appName
            let copyStatus = self.runTool("/usr/bin/ditto", [srcApp, stagedApp])
            self.runTool("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
            guard copyStatus == 0 else {
                DispatchQueue.main.async { self.fail("复制安装包内容失败") }
                return
            }
            let signStatus = self.runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp])
            guard signStatus == 0 else {
                AppLogger.shared.error("安装包签名校验失败 codesign \(signStatus)")
                DispatchQueue.main.async { self.fail("安装包签名校验未通过（codesign \(signStatus)）") }
                return
            }

            // 校验解出来的版本号确实不低于当前版本
            let plistPath = stagedApp + "/Contents/Info.plist"
            let stagedVersion = (NSDictionary(contentsOfFile: plistPath)?["CFBundleShortVersionString"] as? String) ?? ""
            let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            guard !stagedVersion.isEmpty, !versionNewer(currentVersion, than: stagedVersion) else {
                DispatchQueue.main.async { self.fail("安装包版本校验未通过（包内 v\(stagedVersion.isEmpty ? "未知" : stagedVersion)）") }
                return
            }

            DispatchQueue.main.async {
                self.finishInstall(rel: rel, stagedApp: stagedApp, stage: stage, dmgPath: dmgPath)
            }
        }
    }

    /// 脚本写入与进程重启在主线程收尾：后台校验通过后由 install 回调进入
    private func finishInstall(rel: RemoteRelease, stagedApp: String, stage: String, dmgPath: String) {
        loadingLabel?.stringValue = "正在替换并重启…"
        let scriptPath = NSTemporaryDirectory() + "powerbar-update.sh"
        let script = """
        #!/bin/sh
        exec >>/tmp/powerbar-update.log 2>&1
        echo "=== 更新 $(date) v\(rel.version) ==="
        APP="\(Self.appPath)"
        NEW="$APP.new"
        BACKUP="$HOME/Library/Application Support/PowerBar/backup/小电表.app"
        i=0
        while [ $i -lt 80 ]; do
          pgrep -f "\(Self.appPath)/Contents/MacOS/\(Self.binaryName)" >/dev/null || break
          sleep 0.25
          i=$((i+1))
        done
        # 1) 备份当前旧版，供替换失败后回滚
        rm -rf "$BACKUP"
        mkdir -p "$(dirname "$BACKUP")"
        if /usr/bin/ditto "$APP" "$BACKUP"; then
          echo "旧版已备份"
        else
          echo "备份旧版失败，继续安装"
        fi
        # 2) 新包解包到 .new
        rm -rf "$NEW"
        if ! /usr/bin/ditto "\(stagedApp)" "$NEW"; then
          echo "复制新包到 .new 失败"
          exit 1
        fi
        # 3) 二次签名校验；失败则保留旧版不动
        if ! /usr/bin/codesign --verify --deep --strict "$NEW" 2>/dev/null; then
          echo "新包签名校验失败，保留旧版"
          rm -rf "$NEW"
          exit 2
        fi
        # 4) 替换：删旧 → 移新；失败用备份回滚
        rm -rf "$APP"
        if ! mv "$NEW" "$APP"; then
          echo "替换失败，回滚到备份"
          rm -rf "$APP"
          [ -d "$BACKUP" ] && /usr/bin/ditto "$BACKUP" "$APP"
          exit 3
        fi
        /usr/bin/xattr -dr com.apple.quarantine "\(Self.appPath)" 2>/dev/null
        # 重新注册新包，避免 LaunchServices 仍指向被替换前的旧镜像
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R -trusted "\(Self.appPath)" 2>/dev/null || true
        # 清掉旧小组件归档/快照缓存，强制 chronod 从新包重建时间线，不沿用旧归档层
        rm -rf "$HOME/Library/Containers/com.shaonian.powerbar.widget/Data/SystemData/com.apple.chrono" 2>/dev/null || true
        # 退出旧版小组件扩展与 chronod：覆盖安装后旧镜像驻留会把组件回退灰环占位，
        # 杀掉后 chronod 由 launchd 自动拉起，并从新包重建扩展会话与时间线。
        for pid in $(pgrep -f "PowerBarWidget.appex/Contents/MacOS" 2>/dev/null); do
          [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null
        done
        for pid in $(pgrep -f "ChronoCore.framework/Support/chronod" 2>/dev/null); do
          [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null
        done
        /usr/bin/open -a "\(Self.appPath)"
        rm -rf "\(stage)" "\(dmgPath)" "$0"
        exit 0
        """
        do {
            try script.write(to: URL(fileURLWithPath: scriptPath), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        } catch {
            fail("写入更新脚本失败：\(error.localizedDescription)")
            return
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptPath]
        do {
            try p.run()
        } catch {
            fail("启动更新脚本失败：\(error.localizedDescription)")
            return
        }

        // 只记录“正在装哪个版本”，不再写成“已跳过”：脚本可能失败（exit 1/2/3）停在旧版，
        // 一旦写成 skippedUpdateVersion，后台静默检查会把新版本永久拉黑。
        // 启动时 resolvePendingInstall() 按实际版本号核对：升上去了清标记，没升上去清跳过记录并提示重试。
        UserDefaults.standard.set(rel.version, forKey: "pendingInstallVersion")
        UserDefaults.standard.removeObject(forKey: "skippedUpdateVersion")
        // 让脚本接手：退出当前进程
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApp.terminate(nil)
        }
    }
}

/// CPU / 内存小卡片：标题 + 大号百分比 + 细进度条 + 明细
