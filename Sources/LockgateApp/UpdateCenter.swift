import AppKit
import Combine
import Sparkle

/// 检查更新：每天自动查一次，也可以手动查；下载、校验签名、替换应用和重启由 Sparkle 完成，界面由 `UpdateCard` 显示。
/// 发现新版本只提示，不会自己下载或安装：重启会让保护回到观察模式，必须由用户决定时机。
/// 不依赖保护模型，需要的信息由 `isProtecting` 和 `record` 传入。
@MainActor
final class UpdateCenter: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case current
        case available
        case downloading
        case extracting
        /// 已下载并校验，等待用户点「安装并重启」。
        case ready
        /// 用户选择稍后：Sparkle 会在应用退出后完成安装。
        case waitingForQuit
        case installing
        case failed(String)
    }

    static let releasesPage = URL(string: "https://github.com/luozhiyun993/lockgate/releases")!

    @Published private(set) var phase: Phase = .idle
    /// 下载或解压进度（0–1）；大小未知时为 nil。
    @Published private(set) var progress: Double?
    @Published private(set) var newVersion: String?
    @Published private(set) var releaseNotes: String?
    @Published private(set) var canCheck = false
    @Published private(set) var automatic = true
    @Published private(set) var lastCheck: Date?
    /// 上次没能取到更新信息。Sparkle 不管成败都会记下检查时间，再等一整天；所以另外记住失败，稍后重试，重开应用后也继续。
    @Published private(set) var lastCheckFailed = UserDefaults.standard.bool(forKey: UpdateCenter.lastCheckFailedKey)
    /// 应用推迟或拒绝了退出（例如保护没能正常停止），可以再试一次。
    @Published private(set) var canRetryRestart = false

    /// 保护是否正在运行。运行时下载完成后停在 `ready`，由用户再确认一次才重启。
    var isProtecting: () -> Bool = { false }
    /// 写入事件记录。
    var record: (String) -> Void = { _ in }
    /// 检查失败后的重试间隔；刚启动时短一些，开机启动后代理通常过一会儿就绪。
    var retryDelay: TimeInterval = 30 * 60
    var retryDelayAfterLaunch: TimeInterval = 60

    /// 直接用 `swift run` 运行时没有应用包，无法更新。
    let isAvailable = Bundle.main.bundleURL.pathExtension == "app"

    private var updater: SPUUpdater?
    private var reply: ((SPUUserUpdateChoice) -> Void)?
    private var cancellation: (() -> Void)?
    private var retryTermination: (() -> Void)?
    /// 更新准备好之后怎么做，由用户点击时的情况决定。
    private var whenReady = WhenReady.wait
    private enum WhenReady {
        /// 停在 `ready` 等用户点「安装并重启」。
        case wait
        /// 用户在没有保护时点了「更新并重启」：直接安装，除非这期间启用了保护。
        case installUnlessProtecting
        /// 用户已经看到重启的影响并确认安装。
        case install
    }
    private static let lastCheckFailedKey = "updateCheckFailed"
    private var retryTask: Task<Void, Never>?
    /// 本次检查已经取到更新信息；之后的失败属于下载或安装，不算检查失败。
    private var foundUpdate = false
    private var expectedLength: UInt64 = 0
    private var receivedLength: UInt64 = 0

    static var currentVersion: String {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String else { return "开发版" }
        return "\(version)（build \(info?["CFBundleVersion"] as? String ?? "?")）"
    }

    /// 有新版本等待处理（包括正在下载）。
    var hasUpdate: Bool {
        switch phase {
        case .available, .downloading, .extracting, .ready, .waitingForQuit: return true
        case .idle, .checking, .current, .installing, .failed: return false
        }
    }

    func start() {
        guard isAvailable, updater == nil else { return }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do {
            try updater.start()
        } catch {
            phase = .failed(Self.message(for: error))
            return
        }
        self.updater = updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
        updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastCheck)
        if lastCheckFailed { scheduleRetry(after: retryDelayAfterLaunch) }
    }

    func setAutomatic(_ value: Bool) {
        updater?.automaticallyChecksForUpdates = value
        if value, lastCheckFailed { scheduleRetry(after: retryDelayAfterLaunch) }
    }

    private func setLastCheckFailed(_ failed: Bool) {
        guard failed != lastCheckFailed else { return }
        lastCheckFailed = failed
        UserDefaults.standard.set(failed, forKey: Self.lastCheckFailedKey)
    }

    private func scheduleRetry(after delay: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            // 正在检查或更新时不打断；那一次结束后会按结果决定是否再重试。
            guard !Task.isCancelled, let self, let updater = self.updater,
                  updater.automaticallyChecksForUpdates, !updater.sessionInProgress else { return }
            updater.checkForUpdatesInBackground()
        }
    }

    /// 手动检查。已经发现新版本或正在处理时不重复检查。
    func check() {
        switch phase {
        case .idle, .current, .failed: break
        default: return
        }
        guard let updater, updater.canCheckForUpdates else { return }
        updater.checkForUpdates()
    }

    /// 发现新版本时开始下载；已准备好时安装并重启。
    func install() {
        switch phase {
        case .available:
            whenReady = isProtecting() ? .wait : .installUnlessProtecting
            answer(.install)
        case .ready:
            beginInstalling()
        case .waitingForQuit:
            // 让 Sparkle 取回之前搁置的安装，随后会带着「正在安装」的状态回到 showUpdateFound。
            guard let updater, updater.canCheckForUpdates else { return }
            whenReady = .install
            updater.checkForUpdates()
        default:
            break
        }
    }

    /// 「稍后」或「取消」。已准备好的更新会在退出应用后安装，其余情况等下次检查再提示。
    func postpone() {
        switch phase {
        case .available:
            answer(.dismiss)
        case .ready:
            // Sparkle 随后调用 dismissUpdateInstallation，那时保留这个状态。
            phase = .waitingForQuit
            answer(.dismiss)
        case .checking, .downloading:
            let cancel = cancellation
            reset()
            cancel?()
        default:
            break
        }
    }

    func retryRestart() {
        retryTermination?()
    }

    private func beginInstalling() {
        whenReady = .wait
        phase = .installing
        record("开始安装 Lockgate \(newVersion ?? "新版本")：应用将重启，重启后为观察模式。")
        answer(.install)
    }

    private func answer(_ choice: SPUUserUpdateChoice) {
        let reply = self.reply
        self.reply = nil
        reply?(choice)
    }

    private func reset(to phase: Phase = .idle) {
        reply = nil
        cancellation = nil
        retryTermination = nil
        canRetryRestart = false
        whenReady = .wait
        progress = nil
        newVersion = nil
        releaseNotes = nil
        self.phase = phase
    }

    private func becomeReady(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        self.reply = reply
        cancellation = nil
        progress = nil
        phase = .ready
        if whenReady == .install || (whenReady == .installUnlessProtecting && !isProtecting()) { beginInstalling() }
        whenReady = .wait
    }

    /// Sparkle 自带的错误文字跟随应用的本地化，这里只有英文；常见的几类换成中文并说明该怎么办。
    /// `checking` 表示出错时还在获取更新信息：那一步的网络错误和下载安装包用的是同一个错误码。
    private static func message(for error: Error, checking: Bool = false) -> String {
        let error = error as NSError
        guard error.domain == SUSparkleErrorDomain, let code = SUError(rawValue: OSStatus(error.code)) else {
            return error.localizedDescription
        }
        if isSignatureFailure(error) {
            return checking ? "更新信息的签名校验未通过，已忽略。请稍后重试，或到版本记录页查看新版本。"
                : "更新的签名校验未通过，已停止安装，当前版本没有改变。请稍后重试，或到版本记录页核对后手动下载。"
        }
        switch code {
        case .appcastError, .resumeAppcastError:
            return "无法从 GitHub 获取更新信息，请检查网络后重试。"
        case .appcastParseError:
            return "更新信息的内容无效，已忽略。请稍后重试，或到版本记录页查看新版本。"
        case .downloadError, .temporaryDirectoryError:
            return checking ? "无法从 GitHub 获取更新信息，请检查网络后重试。" : "更新下载失败，请检查网络后重试。"
        case .runningFromDiskImageError, .runningTranslocated:
            return "请先把 Lockgate 移到「应用程序」文件夹，再从那里打开并更新。"
        case .authenticationFailure, .installationWriteNoPermissionError, .fileCopyFailure:
            return "没有权限替换当前的 Lockgate，请到版本记录页手动下载安装。"
        case .installationCanceledError, .installationAuthorizeLaterError:
            return "安装已取消，当前版本没有改变。"
        default:
            return error.localizedDescription
        }
    }

    /// 签名错误常被包在「安装失败」「获取失败」里，需要逐层往里找。
    private static func isSignatureFailure(_ error: NSError) -> Bool {
        var current: NSError? = error
        while let error = current {
            if error.domain == SUSparkleErrorDomain, let code = SUError(rawValue: OSStatus(error.code)),
               [.signatureError, .validationError, .insufficientSigningError].contains(code) { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

extension UpdateCenter: SPUUserDriver {
    /// Info.plist 已写明默认自动检查，正常不会走到这里；不附带任何系统信息。
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        // 取回搁置的安装时界面保持「已下载」，不闪回「正在检查」。
        if phase != .waitingForQuit { phase = .checking }
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancellation = nil
        foundUpdate = true
        setLastCheckFailed(false)
        newVersion = item.displayVersionString
        let notes = item.itemDescription?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 发布脚本只写纯文本；其他格式不在界面里直接显示源码，用户可以打开版本记录页。
        releaseNotes = item.itemDescriptionFormat == "plain-text" && !notes.isEmpty ? notes : nil
        if state.stage == .installing {
            becomeReady(reply)
        } else {
            self.reply = reply
            phase = .available
            record("发现新版本 Lockgate \(item.displayVersionString)。")
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let raw = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber
        switch raw.flatMap({ SPUNoUpdateFoundReason(rawValue: $0.int32Value) }) {
        case .systemIsTooOld:
            reset(to: .failed("有新版本，但它需要更高版本的 macOS。"))
        case .systemIsTooNew, .hardwareDoesNotSupportARM64:
            reset(to: .failed("有新版本，但它不支持这台 Mac。"))
        default:
            reset(to: .current)
        }
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let message = Self.message(for: error, checking: phase == .checking)
        reset(to: .failed(message))
        record("更新未完成：\(message)")
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        expectedLength = 0
        receivedLength = 0
        progress = nil
        phase = .downloading
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedLength = expectedContentLength
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedLength += length
        guard expectedLength > 0 else { return }
        let value = min(1, Double(receivedLength) / Double(expectedLength))
        // 数据块很碎，按 1% 刷新界面就够了。
        if value - (progress ?? 0) >= 0.01 || value == 1 { progress = value }
    }

    func showDownloadDidStartExtractingUpdate() {
        cancellation = nil
        progress = nil
        phase = .extracting
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        self.progress = progress
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        becomeReady(reply)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        phase = .installing
        retryTermination = applicationTerminated ? nil : retryTerminatingApplication
        canRetryRestart = !applicationTerminated
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        reset()
        acknowledgement()
    }

    /// Sparkle 每次结束或中止都会调用。结果（已是最新、失败、等退出时安装）要留在界面上。
    func dismissUpdateInstallation() {
        switch phase {
        case .current, .failed: break
        case .waitingForQuit:
            reply = nil
            cancellation = nil
        default: reset()
        }
    }

    func showUpdateInFocus() {}
}

extension UpdateCenter: SPUUpdaterDelegate {
    /// 每次检查（包括后台检查）结束时调用。后台检查失败不会经过上面的界面回调，只有这里能知道。
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        let noUpdate = (error as NSError?).map {
            $0.domain == SUSparkleErrorDomain && $0.code == Int(SUError.noUpdateError.rawValue)
        } ?? true
        let failed = !noUpdate && !foundUpdate
        let upToDate = noUpdate && !foundUpdate
        foundUpdate = false
        setLastCheckFailed(failed)
        if failed {
            // 「已是最新版本」是更早那次检查的结论，不再适用。
            if phase == .current { phase = .idle }
            scheduleRetry(after: retryDelay)
        } else {
            retryTask?.cancel()
            // 手动检查失败后，后台重试成功且没有新版本：不再显示旧的失败原因。
            if upToDate, case .failed = phase, updateCheck == .updatesInBackground { phase = .current }
        }
    }
}
