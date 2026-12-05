import Foundation
import Combine
import SwiftUI
import Network
// UserNotifications 的 UNUserNotificationCenter / UNNotificationRequest 至今未做 Sendable 审计，
// 把它们传进 requestAuthorization 的回调是官方用法。@preconcurrency 是 Apple 对这类
// 尚未标注的 SDK 模块给出的标准做法，而不是掩盖我们自己的并发问题。
@preconcurrency import UserNotifications

/// 一轮刷新的触发来源，只用于日志定位（"到底是定时器没响，还是每轮都失败"）
public enum RefreshTrigger: String {
    case initial   // App 启动首刷
    case timer     // 周期定时器
    case manual    // 菜单项 / 弹窗刷新按钮
    case wake      // 系统或显示器唤醒补刷
    case settings  // 设置变更后立即刷新
    case geminiRetry // Gemini 冷却到期补刷，复用全局闸门，仅刷新该厂商
}

/// 一轮刷新的结果，用于让"刷新了但全失败"这个状态对用户可见
public enum RefreshRoundOutcome: Equatable {
    case none                    // 还没跑过
    case success                 // 至少一个厂商拿到了新数据
    case allFailed(count: Int)   // 参与的厂商全部没拿到新数据
}

/// 定时器是否需要重建。抽成纯函数是为了能单测：这条判断是「设置改了却没生效」的最后一道防线。
///
/// 除了「定时器已失效」，还要比对**当前生效的间隔与设置里的间隔**。曾经只判前者，于是任何
/// 漏掉 `saveSettings()` 的路径（例如设置页把保存挂在 SwiftUI 的 `.onChange` 副作用里而它没触发）
/// 都会让新间隔永远不生效，界面上毫无痕迹。加上后者之后，最迟一个旧周期就会自愈。
public enum RefreshTimerHealth {
    public static func needsRebuild(
        timerIsValid: Bool,
        activeIntervalMinutes: Int?,
        desiredIntervalMinutes: Int
    ) -> Bool {
        if !timerIsValid { return true }
        return activeIntervalMinutes != desiredIntervalMinutes
    }
}

/// 简单厂商刷新里「本轮结果 → ProviderQuota」的纯映射，供 `RefreshManager.runSimpleRefresh` 使用。
/// 抽成静态纯函数（对齐 `RefreshTimerHealth`）是为了能单测：这几处的字段集合一旦漂移，表现是
/// 「刷新失败却显示未配置」「拿到数据后卡片还在转圈」这类看不出来源的状态。
enum SimpleQuotaTransition {
    /// 入口：置加载中，清掉上一轮的错误文案
    static func beginLoading(_ quota: ProviderQuota) -> ProviderQuota {
        var updated = quota
        updated.isLoading = true
        updated.errorMessage = nil
        return updated
    }

    /// Key 为空：未配置态（区别于「刷新失败」，不碰 hadRefreshError）。文案由调用方选定后传入
    static func missingKey(_ quota: ProviderQuota, message: String) -> ProviderQuota {
        var updated = quota
        updated.isAuthorized = false
        updated.errorMessage = message
        return updated
    }

    /// 拿到数据：整体覆盖两个窗口 + 账号串（nil 也覆盖，与各 Service 语义一致），清错误态并
    /// 推进 lastUpdated —— refreshAll 靠它判断本轮是否真的有收获
    static func success(
        _ quota: ProviderQuota,
        fiveHour: TokenWindow?,
        weekly: TokenWindow?,
        account: String?,
        now: Date
    ) -> ProviderQuota {
        var updated = quota
        updated.fiveHourWindow = fiveHour
        updated.weeklyWindow = weekly
        updated.accountInfo = account
        updated.isAuthorized = true
        updated.hadRefreshError = false
        updated.lastUpdated = now
        return updated
    }

    /// 请求失败：只置「刷新失败」+ 文案，**不动** isAuthorized / lastUpdated / 旧窗口，
    /// 卡片才能显示「重试」而不是「去配置」，网络恢复后旧数据仍在
    static func failure(_ quota: ProviderQuota, message: String) -> ProviderQuota {
        var updated = quota
        updated.hadRefreshError = true
        updated.errorMessage = message
        return updated
    }

    /// 收尾：无论成败都要把卡片从转圈里放出来
    static func finishLoading(_ quota: ProviderQuota) -> ProviderQuota {
        var updated = quota
        updated.isLoading = false
        return updated
    }
}

/// 「简单厂商」的刷新差异描述符。GLM / OpenAI / DeepSeek / Volcengine / Kimi / OpenRouter 六个
/// refreshXxx 曾各占 36-51 行，逐段对比后差异只剩：ProviderType、settings 字段、空 Key 文案、
/// service 调用签名与返回槽位名（`(fiveHour,weekly,account)` vs `(primary,secondary,account)`）、
/// 余额后处理挂在哪个槽位。差异装进描述符后，公共流程只在执行器里写一遍。
///
/// Claude / Gemini / Aliyun / Custom **不进这张表**：双通道回退、本地凭证合并、钥匙串预取、
/// refresh_token 回写、余额独立通道都是实质分支，塞进描述符只是把 if 换成闭包，反而更难读。
struct ProviderRefreshDescriptor {
    /// 余额后处理写回哪个槽位：DeepSeek/Kimi 并入周窗口，OpenRouter 并入主窗口
    enum BalanceSlot { case fiveHour, weekly }

    struct Balance {
        let slot: BalanceSlot
        /// 余额历史 / 差值 / 低余额通知去重的持久键；改动会让既有历史失联，故与 logName 分开声明
        let providerKey: String
        let threshold: (AppSettings) -> Double
    }

    let type: ProviderType
    /// 日志里的固定厂商标识（不含凭证），与 refreshAll 中 runProvider 的注册名一致
    let logName: String
    /// 内存里缺 Key 时，用它区分「钥匙串读不到」与「真的未配置」
    let secretKey: SecretKey
    let missingKeyMessage: I18nKey
    let apiKey: (AppSettings) -> String
    /// 调 service，并把各家返回的槽位名归一到 (fiveHour, weekly, account)
    let fetch: (AppSettings) async throws -> (fiveHour: TokenWindow?, weekly: TokenWindow?, account: String?)
    /// nil 表示该厂商没有余额窗口
    let balance: Balance?
}

extension ProviderRefreshDescriptor {
    static let glm = ProviderRefreshDescriptor(
        type: .glm, logName: "glm",
        secretKey: .glmApiKey, missingKeyMessage: .errMissingGLMKey,
        apiKey: { $0.glmApiKey },
        fetch: { settings in
            let res = try await GLMService.shared.fetchQuota(
                apiKey: settings.glmApiKey, endpoint: settings.glmEndpoint)
            return (res.fiveHour, res.weekly, res.account)
        },
        balance: nil
    )

    static let openAI = ProviderRefreshDescriptor(
        type: .openAI, logName: "openai",
        secretKey: .openAIApiKey, missingKeyMessage: .errMissingOpenAIKey,
        apiKey: { $0.openAIApiKey },
        fetch: { settings in
            if settings.openAIUseCodexSubscription {
                return try await CodexService.shared.fetchQuota(executablePath: settings.codexExecutablePath)
            }
            let res = try await OpenAIService.shared.fetchQuota(
                apiKey: settings.openAIApiKey, endpoint: settings.openAIEndpoint,
                organizationId: settings.openAIOrgId)
            return (res.primary, res.secondary, res.account)
        },
        balance: nil
    )

    static let deepseek = ProviderRefreshDescriptor(
        type: .deepseek, logName: "deepseek",
        secretKey: .deepseekApiKey, missingKeyMessage: .errMissingDeepSeekKey,
        apiKey: { $0.deepseekApiKey },
        fetch: { settings in
            let res = try await DeepSeekService.shared.fetchQuota(
                apiKey: settings.deepseekApiKey, endpoint: settings.deepseekEndpoint,
                model: settings.deepseekModel,
                balanceAlertThreshold: settings.deepseekBalanceAlertThreshold)
            return (res.fiveHour, res.weekly, res.account)
        },
        balance: Balance(slot: .weekly, providerKey: "deepseek",
                         threshold: { $0.deepseekBalanceAlertThreshold })
    )

    static let volcengine = ProviderRefreshDescriptor(
        type: .volcengine, logName: "volcengine",
        secretKey: .volcengineApiKey, missingKeyMessage: .errMissingVolcengineKey,
        apiKey: { $0.volcengineApiKey },
        fetch: { settings in
            let res = try await VolcengineService.shared.fetchQuota(
                apiKey: settings.volcengineApiKey, endpoint: settings.volcengineEndpoint,
                model: settings.volcengineModel)
            return (res.fiveHour, res.weekly, res.account)
        },
        balance: nil
    )

    static let kimi = ProviderRefreshDescriptor(
        type: .kimi, logName: "kimi",
        secretKey: .kimiApiKey, missingKeyMessage: .errMissingKimiKey,
        apiKey: { $0.kimiApiKey },
        fetch: { settings in
            let res = try await KimiService.shared.fetchQuota(
                apiKey: settings.kimiApiKey, endpoint: settings.kimiEndpoint,
                model: settings.kimiModel,
                balanceAlertThreshold: settings.kimiBalanceAlertThreshold)
            return (res.fiveHour, res.weekly, res.account)
        },
        balance: Balance(slot: .weekly, providerKey: "kimi",
                         threshold: { $0.kimiBalanceAlertThreshold })
    )

    static let openRouter = ProviderRefreshDescriptor(
        type: .openRouter, logName: "openrouter",
        secretKey: .openRouterApiKey, missingKeyMessage: .errMissingOpenRouterKey,
        apiKey: { $0.openRouterApiKey },
        fetch: { settings in
            let res = try await OpenRouterService.shared.fetchQuota(
                apiKey: settings.openRouterApiKey, endpoint: settings.openRouterEndpoint,
                balanceAlertThreshold: settings.openRouterBalanceAlertThreshold)
            return (res.primary, res.secondary, res.account)
        },
        balance: Balance(slot: .fiveHour, providerKey: "openrouter",
                         threshold: { $0.openRouterBalanceAlertThreshold })
    )
}

@MainActor
public final class RefreshManager: ObservableObject {
    public static let shared = RefreshManager()

    @Published public var settings: AppSettings
    @Published public var quotas: [ProviderType: ProviderQuota] = [:]
    @Published public var customQuotas: [UUID: CustomProviderQuota] = [:]
    @Published public var isRefreshing: Bool = false
    /// 最近一次"真的拿到了新数据"的时刻。全失败的轮次不会推进它。
    @Published public var lastRefreshDate: Date? = nil
    /// 最近一次"发起过刷新"的时刻，无论成败都推进。
    /// 有了它，界面才能区分"没在刷新"和"刷新了但全失败"。
    @Published public var lastAttemptDate: Date? = nil
    /// 最近一轮的结果
    @Published public var lastRoundOutcome: RefreshRoundOutcome = .none
    /// 凭证写入 / 删除钥匙串失败时的提示（设置页横幅）；nil 表示一切正常
    @Published public var secretStoreError: String? = nil

    /// 上次与钥匙串对齐后的凭证快照：保存时据此算出哪些条目要写、哪些要删
    private var persistedSecrets: [SecretKey: String] = [:]
    /// 启动加载时读不到的键：保存时对它们的「空输入」只保留不删除（三态语义，见 SecretStore）
    private var unreadableSecretKeys: Set<SecretKey> = []
    /// 启动时的钥匙串加载是否已完成；未完成前 saveSettings 不会碰钥匙串
    private var secretsLoaded = false

    private var refreshTimer: Timer?
    private let geminiRetry = GeminiRetryScheduler()
    private struct GeminiRetryCredentials: Equatable {
        let token: String
        let refreshToken: String
        let ownAccount: String
        let apiKey: String
        let endpoint: String
        init(_ settings: AppSettings) {
            token = settings.geminiToken
            refreshToken = settings.geminiRefreshToken
            ownAccount = settings.geminiOwnAccount
            apiKey = settings.geminiApiKey
            endpoint = settings.geminiEndpoint
        }
    }
    private var geminiRetryCredentials: GeminiRetryCredentials?
    private var geminiRefreshInProgress = false
    /// 当前定时器生效的间隔，用于判断设置变更是否真的需要重建定时器
    private var activeIntervalMinutes: Int?
    private let userDefaultsKey = "TokenBar_AppSettings"

    /// 本轮刷新的开始时刻。闸门卡死时用它判断是否该强制抢占。
    private var refreshStartedAt: Date?
    /// 轮次代数。被抢占的旧轮次结束时不能把新轮次的闸门误清掉。
    private var refreshGeneration: UInt64 = 0
    /// 上一次定时器 fire 的时刻，用于在日志里暴露真实间隔（App Nap / 睡眠会拉长它）
    private var lastTimerFire: Date?

    /// 连续「全失败轮次」（本轮无任何厂商拿到新数据）的计数。任一轮拿到新数据即清零。
    /// 只被定时器 tick 消费：连续失败时按 ×min(2^n, 8) 拉长有效间隔（见 failureBackoff），
    /// 手动刷新 / 唤醒补刷 / 设置变更刷新不受影响。
    private var consecutiveAllFailedRounds = 0

    /// 闸门抢占阈值。有了单厂商超时隔离后 refreshAll 最多约 35s 返回，
    /// 这里 90s 纯粹是兜底：防住 Process.waitUntilExit 这类不响应 Task 取消的路径。
    private static let gateStaleThreshold: TimeInterval = 90

    /// 启动钥匙串读取失败后的重试延迟。登录风暴时 securityd 往往要几秒才缓过来，
    /// 取 15s 避开第一轮刷新与启动高峰。
    private static let keychainRetryDelaySeconds: TimeInterval = 15

    /// 首刷全轮失败后的退避重试间隔（秒）。开机登录时网络常未就绪，只等定时器要一个完整
    /// 间隔（默认 5 分钟）；两次短退避把「过一阵才恢复」缩短到半分钟内。
    private static let initialRetryDelaysSeconds: [Int] = [15, 45]

    /// 稳态失败退避判定（#20）：**只对定时器触发的轮次生效**，抽成纯函数便于单测。
    ///
    /// 与 Windows 端约定同一语义：连续 n 轮全失败（n > 0，本轮无任何厂商拿到新数据）后，
    /// 定时器 tick 到点时若距上次尝试不足 baseInterval × min(2^n, 8)，跳过本轮；
    /// 任一轮拿到新数据即 n 归零。手动刷新 / 唤醒补刷 / 设置变更刷新不走这个判定。
    /// - Returns: true 表示应跳过本次定时器轮次（退避中）
    nonisolated static func failureBackoff(
        consecutiveFailures: Int,
        baseInterval: TimeInterval,
        elapsedSinceLastAttempt: TimeInterval
    ) -> Bool {
        guard consecutiveFailures > 0 else { return false }
        // min(2^n, 8)：封顶 8 倍（= 1 << 3），移位前先钳住 n 防溢出
        let multiplier = TimeInterval(1 << min(consecutiveFailures, 3))
        return elapsedSinceLastAttempt < baseInterval * multiplier
    }

    /// 网络恢复补刷：登录后 Wi-Fi 未就绪导致首刷全败，网络一通立即补刷，不等退避重试或定时器。
    /// refreshIfStale 自带 60 秒去抖、refreshAll 自带闸门，重复事件无害。
    private var pathMonitor: NWPathMonitor?
    /// 上一次网络路径是否不可用；只在「断 → 通」的边沿触发补刷，网络一直正常时不打扰
    private var networkWasUnsatisfied = false

    // 余额窗口的展示辅助状态（较上次差值 + 低余额提醒状态机），进程内有效
    private var lastBalanceValues: [String: Double] = [:]
    private var balanceAlertedKeys: Set<String> = []
    /// 通知授权缓存（#21）：只缓存「已授权」这一种结果。未授权/被拒时不缓存，
    /// 每次仍走 requestAuthorization —— 系统对已决状态会立即回调（无重复弹窗），
    /// 这样用户在系统设置里重新打开通知后，下一条低余额提醒能立刻恢复投递。
    private var notificationAuthorized = false

    public init() {
        if let savedData = UserDefaults.standard.data(forKey: userDefaultsKey) {
            do {
                self.settings = try JSONDecoder().decode(AppSettings.self, from: savedData)
            } catch {
                // 回退默认值会静默关掉菜单栏摘要等用户开关（表现为"图标文字突然消失"），
                // 必须留下能事后 log show 回溯的痕迹；错误详情可能含设置字段值，保持 private
                Log.lifecycle.error("AppSettings 解码失败，回退默认设置：\(error.localizedDescription)")
                self.settings = AppSettings.defaultSettings
            }
        } else {
            self.settings = AppSettings.defaultSettings
        }
        LocalizationManager.shared.setLanguage(self.settings.appLanguage)

        // Initialize empty quotas
        for type in ProviderType.allCases {
            quotas[type] = ProviderQuota(provider: type, isEnabled: true)
        }

        // Initialize custom provider quotas
        for config in settings.customProviders {
            customQuotas[config.id] = CustomProviderQuota(
                configId: config.id,
                name: config.name,
                apiProtocol: config.apiProtocol,
                isEnabled: config.isEnabled
            )
        }

        // 定时器必须先于首刷创建。以前是 `await setupInitialData()` 之后才建，
        // 首刷一旦挂起（某个厂商的请求没有超时），定时器根本不存在，
        // 整个进程生命周期里都不会有自动刷新。
        startPeriodicTimer()
        hookNetworkRecovery()

        Task { @MainActor [weak self] in
            // 凭证必须先于首刷从钥匙串读进内存，否则首轮全部厂商都会被判成未配置
            await self?.loadSecretsFromKeychain()
            await self?.setupInitialData()
            await self?.retryUnreadableSecretsOnce()
        }
    }

    // MARK: - 凭证与钥匙串

    /// 启动时把全部凭证从钥匙串读进 `settings`，并把 plist 里的旧明文一次性迁进钥匙串。
    ///
    /// 三态处理（`AppSecrets.loadAction`）：
    /// - found：以钥匙串为准；
    /// - absent + 旧明文非空：迁移（写入钥匙串）；
    /// - unavailable：保留内存里的旧明文，什么都不写不删，`secretsInKeychain` 保持 false，
    ///   这样接下来任何一次 saveSettings 仍会把明文写回 plist —— 在安全存储可用之前
    ///   绝不丢用户凭证。全部键都可信且迁移都成功后才置 true 并重写 plist 把明文清掉。
    public func loadSecretsFromKeychain() async {
        let keys = AppSecrets.keys(for: settings)
        let lookups = await KeychainSecretStore.shared.lookupAll(keys)
        let legacy = AppSecrets.extract(from: settings)

        var loaded: [SecretKey: String] = [:]
        var toMigrate: [SecretKey: String] = [:]
        var unreadable: Set<SecretKey> = []
        for key in keys {
            switch AppSecrets.loadAction(lookup: lookups[key] ?? .unavailable, legacy: legacy[key] ?? "") {
            case .useStored(let v): loaded[key] = v
            case .migrate(let v): toMigrate[key] = v
            case .none: break
            case .keepLegacy: unreadable.insert(key)
            }
        }

        var migrationFailed = false
        for (key, value) in toMigrate {
            if await KeychainSecretStore.shared.setAsync(value, for: key) {
                loaded[key] = value
            } else {
                migrationFailed = true
                Log.lifecycle.error("凭证迁移写入钥匙串失败 account=\(key.account, privacy: .public)")
            }
        }

        AppSecrets.apply(loaded, to: &settings)
        persistedSecrets = loaded
        unreadableSecretKeys = unreadable
        secretsLoaded = true

        let allTrustworthy = unreadable.isEmpty && !migrationFailed
        if allTrustworthy != settings.secretsInKeychain || !toMigrate.isEmpty {
            settings.secretsInKeychain = allTrustworthy
            // 迁移成功后重写一次 plist，把明文清掉；失败则保持明文落盘，下次启动重试
            persistSettingsToDefaults()
        }
        Log.lifecycle.notice("凭证加载完成：loaded=\(loaded.count) migrated=\(toMigrate.count) unreadable=\(unreadable.count) secretsInKeychain=\(allTrustworthy)")
        // 读不到与写不进是两种故障，横幅文案不同：读不到时凭证仍以旧明文运行，
        // 写不进时是迁移没能落地。两者同时出现时以「读不到」为准（更根本）。
        // 全部可信时清掉横幅 —— 重试加载成功后靠这条路径撤下告警。
        if !unreadable.isEmpty {
            secretStoreError = I18n(.warnSecretStoreUnavailable)
        } else if migrationFailed {
            secretStoreError = I18n(.warnSecretStoreWriteFailed)
        } else {
            secretStoreError = nil
        }
    }

    /// 启动加载读不到的键，延迟重试一次。
    ///
    /// securityd 偶发繁忙、钥匙串瞬时不可用通常几秒内自愈；签名不符导致的 ACL 拒绝
    /// 不会自愈 —— 那种情况卡片会显示「钥匙串读取失败」，保持到用户重启或重新授权。
    /// 放在首刷之后串行执行：重试成功后的补刷要过刷新闸门，与首刷并发会被闸门丢弃。
    private func retryUnreadableSecretsOnce() async {
        guard !unreadableSecretKeys.isEmpty else { return }
        try? await Task.sleep(nanoseconds: UInt64(Self.keychainRetryDelaySeconds * 1_000_000_000))
        // 睡眠期间用户可能已手动保存，写回路径会摘掉已读到的键
        guard !unreadableSecretKeys.isEmpty else { return }
        Log.lifecycle.notice("启动时有 \(self.unreadableSecretKeys.count) 个凭证键没读到，重试一次")
        await loadSecretsFromKeychain()
        if unreadableSecretKeys.isEmpty {
            Log.lifecycle.notice("钥匙串重试成功，补刷一轮额度")
            await refreshAll(trigger: .initial)
        }
    }

    /// 「内存里缺 key」时选文案：若该键在启动加载时就读不到（条目多半还在钥匙串里），
    /// 报「钥匙串读取失败」而不是误导性的「未配置」。
    private func missingKeyMessage(key: SecretKey, missing: I18nKey) -> I18nKey {
        unreadableSecretKeys.contains(key) ? .errSecretKeychainUnreadable : missing
    }

    /// 首刷因网络未就绪等全轮失败时的退避重试。独立任务执行，不阻塞 init 里
    /// 排在后面的钥匙串重试；等待期间任何来源（定时器/手动/网络恢复补刷）刷新成功即停。
    private func retryInitialRefreshIfFailed() async {
        for delay in Self.initialRetryDelaysSeconds {
            guard anyRefreshError() else { return }
            try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            guard anyRefreshError() else { return }
            Log.refresh.notice("首刷未拿到数据，\(delay, privacy: .public)s 后重试")
            await refreshAll(trigger: .initial)
        }
    }

    /// 是否有厂商处于「刷新失败」态（区别于「未配置」）
    private func anyRefreshError() -> Bool {
        quotas.values.contains { $0.hadRefreshError } || customQuotas.values.contains { $0.hadRefreshError }
    }

    /// 订阅 Network.framework 路径监听：只在「断 → 通」边沿触发补刷。
    /// 回调在后台队列，切回 MainActor；构造闭包只捕获 Bool，规避 NWPath 的 Sendable 审计。
    private func hookNetworkRecovery() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let unsatisfied = path.status != .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasUnsatisfied = self.networkWasUnsatisfied
                self.networkWasUnsatisfied = unsatisfied
                guard !unsatisfied, wasUnsatisfied else { return }
                Log.lifecycle.notice("网络已恢复，触发补刷")
                await self.refreshIfStale(olderThan: 120)
            }
        }
        monitor.start(queue: DispatchQueue(label: "TokenBar.NetworkRecovery"))
        pathMonitor = monitor
    }

    /// 把内存里变更过的凭证同步到钥匙串。失败时不降级明文：保留内存值、置 `secretStoreError`
    /// 提示用户，并把 `secretsInKeychain` 打回 false 让 plist 继续兜底，避免丢凭证。
    private func syncSecretsToKeychain() {
        guard secretsLoaded else { return }
        let current = AppSecrets.extract(from: settings)
        let keys = Set(current.keys).union(persistedSecrets.keys)

        var writes: [SecretKey: String] = [:]
        var deletes: Set<SecretKey> = []
        for key in keys {
            switch AppSecrets.saveAction(
                current: current[key],
                previous: persistedSecrets[key],
                storeReadable: !unreadableSecretKeys.contains(key)
            ) {
            case .write(let v): writes[key] = v
            case .delete: deletes.insert(key)
            case .keepExisting, .unchanged: break
            }
        }
        guard !writes.isEmpty || !deletes.isEmpty else { return }

        Task { @MainActor in
            var failed = false
            for (key, value) in writes {
                if await KeychainSecretStore.shared.setAsync(value, for: key) {
                    persistedSecrets[key] = value
                    unreadableSecretKeys.remove(key)
                } else {
                    failed = true
                    Log.lifecycle.error("凭证写入钥匙串失败 account=\(key.account, privacy: .public)")
                }
            }
            for key in deletes {
                if await KeychainSecretStore.shared.deleteAsync(key) {
                    persistedSecrets.removeValue(forKey: key)
                } else {
                    failed = true
                    Log.lifecycle.error("凭证从钥匙串删除失败 account=\(key.account, privacy: .public)")
                }
            }
            if failed {
                secretStoreError = I18n(.warnSecretStoreWriteFailed)
                if settings.secretsInKeychain {
                    settings.secretsInKeychain = false
                    persistSettingsToDefaults()
                }
            } else if secretStoreError != nil, unreadableSecretKeys.isEmpty {
                secretStoreError = nil
                if !settings.secretsInKeychain {
                    settings.secretsInKeychain = true
                    persistSettingsToDefaults()
                }
            }
        }
    }

    private func persistSettingsToDefaults() {
        if let encoded = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(encoded, forKey: userDefaultsKey)
        }
    }

    public func saveSettings() {
        if !settings.geminiEnabled || (geminiRetryCredentials != nil && geminiRetryCredentials != GeminiRetryCredentials(settings)) {
            cancelGeminiRetry()
        }
        LocalizationManager.shared.setLanguage(settings.appLanguage)
        persistSettingsToDefaults()
        syncSecretsToKeychain()
        // 只有间隔真的变了才重建定时器：设置页里切厂商开关、改语言等都会走到这里，
        // 每次都 invalidate 会把计时相位打回零，间隔较长时可能永远刷不到。
        if activeIntervalMinutes != settings.refreshIntervalMinutes {
            startPeriodicTimer()
        }
    }

    public func startPeriodicTimer() {
        refreshTimer?.invalidate()
        let intervalSec = max(60, Double(settings.refreshIntervalMinutes * 60))
        // 注册到 .common 而非默认的 .default —— 否则右键菜单打开、状态项拖拽等
        // 进入 .eventTracking 的交互期间定时器会被暂停。
        let timer = Timer(timeInterval: intervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 距上次 fire 的真实间隔是判断"定时器是否被 App Nap / 睡眠拉长"的关键指标
                if let previous = self.lastTimerFire {
                    let gap = Date().timeIntervalSince(previous)
                    Log.timer.notice("timer fired，距上次 \(gap, format: .fixed(precision: 1))s")
                } else {
                    Log.timer.notice("timer fired（本定时器首次触发）")
                }
                self.lastTimerFire = Date()
                // 稳态失败退避（#20）：连续全失败轮次后按 ×min(2^n, 8) 拉长有效间隔，
                // 网络持续故障时不再按固定间隔硬打。只拦定时器轮次——手动/唤醒/设置
                // 变更刷新直接走 refreshAll，不经过这里。
                let baseInterval = TimeInterval(max(60, self.settings.refreshIntervalMinutes * 60))
                let elapsed = self.lastAttemptDate.map { Date().timeIntervalSince($0) } ?? .infinity
                if Self.failureBackoff(
                    consecutiveFailures: self.consecutiveAllFailedRounds,
                    baseInterval: baseInterval,
                    elapsedSinceLastAttempt: elapsed
                ) {
                    Log.timer.info("失败退避：连续 \(self.consecutiveAllFailedRounds) 轮全失败，距上次尝试 \(elapsed, format: .fixed(precision: 0))s 未到退避后的间隔，跳过本轮 tick")
                    return
                }
                await self.refreshAll(trigger: .timer)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        activeIntervalMinutes = settings.refreshIntervalMinutes
        lastTimerFire = nil
        Log.timer.notice("定时器已创建：interval=\(Int(intervalSec), privacy: .public)s")
    }

    /// 数据过期时才刷新，用于系统唤醒这类"可能已经错过若干个周期"的补刷场景
    public func refreshIfStale(olderThan seconds: TimeInterval) async {
        // 唤醒时 screensDidWake 与 didWake 两条通知会先后到达，60 秒内只认一次。
        if let attempt = lastAttemptDate, Date().timeIntervalSince(attempt) < 60 {
            Log.lifecycle.debug("跳过唤醒补刷：刚刚已尝试过")
            return
        }
        // 数据还新鲜就不打扰。注意判据是 lastRefreshDate（最近一次真的拿到数据），
        // 全失败轮次不会推进它，所以补刷不会被"刷过但没成功"骗过去。
        if let last = lastRefreshDate, Date().timeIntervalSince(last) < seconds { return }
        let age = lastRefreshDate.map { Date().timeIntervalSince($0) } ?? -1
        Log.lifecycle.notice("唤醒补刷，dataAge=\(age, format: .fixed(precision: 0))s")
        await refreshAll(trigger: .wake)
    }

    private func setupInitialData() async {
        // Auto-detect local Claude if available
        if let localClaude = await ClaudeService.shared.readLocalClaudeJson() {
            var quota = quotas[.claudeCode] ?? ProviderQuota(provider: .claudeCode)
            quota.isAuthorized = true
            quota.accountInfo = localClaude.account
            quota.fiveHourWindow = localClaude.fiveHour
            quota.weeklyWindow = localClaude.weekly
            quota.scopedWeeklyWindow = localClaude.scopedWeekly
            quota.isFromLocalCache = true
            quota.localCacheFetchedAt = localClaude.fetchedAt
            quota.lastUpdated = Date()
            quotas[.claudeCode] = quota
        }

        // Auto-detect local Gemini if available。已有自有 Google 登录时不碰 Antigravity 的链路：
        // 刷新本就不走它，启动时读一次只会多一条注定被拒的钥匙串日志
        if await GeminiService.shared.hasOwnLogin() {
            var quota = quotas[.gemini] ?? ProviderQuota(provider: .gemini)
            quota.isAuthorized = true
            if !settings.geminiOwnAccount.isEmpty { quota.accountInfo = settings.geminiOwnAccount }
            quotas[.gemini] = quota
        } else {
            let localGemini = await GeminiService.shared.readLocalGeminiConfig(storedRefreshToken: settings.geminiRefreshToken)
            if localGemini.token != nil || localGemini.account != nil {
                var quota = quotas[.gemini] ?? ProviderQuota(provider: .gemini)
                quota.isAuthorized = true
                quota.accountInfo = localGemini.account
                quotas[.gemini] = quota
            }
        }

        // Trigger first background refresh
        await refreshAll(trigger: .initial)
        // 首刷因网络未就绪全轮失败时的退避重试，独立任务跑，不阻塞钥匙串重试
        Task { @MainActor [weak self] in
            await self?.retryInitialRefreshIfFailed()
        }
    }

    public func refreshAll(trigger: RefreshTrigger = .manual) async {
        if isRefreshing {
            let elapsed = refreshStartedAt.map { Date().timeIntervalSince($0) } ?? .infinity
            if elapsed > Self.gateStaleThreshold {
                // 上一轮卡死了。以前这里只是 return，于是每一次 tick 和每一次手动
                // 刷新都被静默丢弃，界面上完全没有痕迹 —— 这正是"定时刷新彻底停摆"
                // 的成因。现在抢占，并留一条会落盘的 error 供事后回溯。
                Log.refresh.error("闸门被卡住 \(elapsed, format: .fixed(precision: 1))s，强制抢占；trigger=\(trigger.rawValue, privacy: .public)")
            } else {
                Log.refresh.debug("跳过本次刷新：上一轮进行中 \(elapsed, format: .fixed(precision: 1))s；trigger=\(trigger.rawValue, privacy: .public)")
                return
            }
        }

        refreshGeneration &+= 1
        let myGeneration = refreshGeneration
        isRefreshing = true
        refreshStartedAt = Date()
        lastAttemptDate = Date()
        let roundStart = DispatchTime.now()
        defer {
            // 只有仍然是"当前那一轮"才收闸门；被抢占的旧轮次结束时什么都不做，
            // 否则会把接替它的新轮次的闸门提前打开。
            if myGeneration == refreshGeneration {
                isRefreshing = false
                refreshStartedAt = nil
            }
        }

        let enabledNames = trigger == .geminiRetry ? "gemini" : enabledProviderNames()
        Log.refresh.notice("round begin trigger=\(trigger.rawValue, privacy: .public) providers=\(enabledNames, privacy: .public)")

        // 各刷新方法只在成功拿到数据时才推进自己的 lastUpdated，据此判断本轮是否有实际收获
        let updatedBefore = latestQuotaUpdate()

        await withTaskGroup(of: Void.self) { group in
            if trigger == .geminiRetry {
                if settings.geminiEnabled {
                    group.addTask { @MainActor in
                        await self.runProvider("gemini", key: .builtin(.gemini)) { await self.refreshGemini() }
                    }
                }
                return
            }
            if settings.openAIEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("openai", key: .builtin(.openAI)) { await self.refreshOpenAI() }
                }
            }
            if settings.claudeEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("claude", key: .builtin(.claudeCode)) { await self.refreshClaude() }
                }
            }
            if settings.geminiEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("gemini", key: .builtin(.gemini)) { await self.refreshGemini() }
                }
            }
            if settings.deepseekEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("deepseek", key: .builtin(.deepseek)) { await self.refreshDeepSeek() }
                }
            }
            if settings.volcengineEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("volcengine", key: .builtin(.volcengine)) { await self.refreshVolcengine() }
                }
            }
            if settings.kimiEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("kimi", key: .builtin(.kimi)) { await self.refreshKimi() }
                }
            }
            if settings.openRouterEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("openrouter", key: .builtin(.openRouter)) { await self.refreshOpenRouter() }
                }
            }
            if settings.glmEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("glm", key: .builtin(.glm)) { await self.refreshGLM() }
                }
            }
            if settings.aliyunEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("aliyun", key: .builtin(.aliyunBailian)) { await self.refreshAliyun() }
                }
            }
            for config in self.settings.customProviders where config.isEnabled {
                group.addTask { @MainActor in
                    await self.runProvider("custom", key: .custom(config.id)) {
                        await self.refreshCustomProvider(config: config)
                    }
                }
            }
        }

        // 全部厂商都失败时不推进时间戳，避免弹窗上显示"刚刚更新"却是一屏旧数据
        let after = latestQuotaUpdate()
        let advanced = after != nil && after != updatedBefore
        if advanced, let after {
            lastRefreshDate = after
        }

        // count 修正（#21）：以前用 enabledNames.split(",") 反算，custom×N 会被算成 1 个。
        // 该 count 目前无消费方，但留着就是埋坑，改为按实际参与厂商数计算。
        let participantCount = trigger == .geminiRetry ? (settings.geminiEnabled ? 1 : 0) : enabledProviderCount()
        lastRoundOutcome = advanced ? .success : .allFailed(count: max(1, participantCount))

        // 稳态失败退避计数（#20）：任一轮拿到新数据即清零；全失败且有厂商实际参与才累加
        // （零厂商参与时没有发出任何请求，无所谓退避，也不该把计数器推高）
        if trigger != .geminiRetry {
            if advanced {
                consecutiveAllFailedRounds = 0
            } else if participantCount > 0 {
                consecutiveAllFailedRounds += 1
            }
        }

        let ms = Double(DispatchTime.now().uptimeNanoseconds - roundStart.uptimeNanoseconds) / 1_000_000
        Log.refresh.notice("round end in \(ms, format: .fixed(precision: 0))ms, advanced=\(advanced, privacy: .public)")

        // 定时器自愈：Timer 失效、或生效中的间隔与设置不一致时，这里是最后一道防线。
        if RefreshTimerHealth.needsRebuild(
            timerIsValid: refreshTimer?.isValid == true,
            activeIntervalMinutes: activeIntervalMinutes,
            desiredIntervalMinutes: settings.refreshIntervalMinutes
        ) {
            if refreshTimer?.isValid != true {
                Log.timer.error("定时器已失效，重建")
            } else {
                Log.timer.error("定时器间隔与设置不符（生效 \(self.activeIntervalMinutes.map(String.init) ?? "nil", privacy: .public)min，设置 \(self.settings.refreshIntervalMinutes, privacy: .public)min），重建")
            }
            startPeriodicTimer()
        }
    }

    /// 按轮次代数门控的写回：被闸门抢占的旧轮次在新轮次开始后仍会跑完，它的结果
    /// （常常是失败态或过期数据）不能再覆盖新轮次刚写入的状态。`gen` 由各 refresh
    /// 方法在入口处捕获；不在任何轮次内的独立刷新（设置页保存后触发）也走这里——
    /// 若期间恰好开始了新一轮，丢弃它的写入是安全的，新一轮会重新刷到该厂商。
    private func commit(_ quota: ProviderQuota, for type: ProviderType, gen: UInt64) {
        guard gen == refreshGeneration else {
            Log.refresh.debug("丢弃过期轮次结果 provider=\(type.rawValue, privacy: .public) gen=\(gen) current=\(self.refreshGeneration)")
            return
        }
        quotas[type] = quota
    }

    private func commitCustom(_ quota: CustomProviderQuota, for id: UUID, gen: UInt64) {
        guard gen == refreshGeneration else {
            Log.refresh.debug("丢弃过期轮次结果 provider=custom gen=\(gen) current=\(self.refreshGeneration)")
            return
        }
        customQuotas[id] = quota
    }

    /// 定位一个厂商的额度条目，供超时收尾时把卡片从"加载中"拨回错误态
    private enum ProviderKey {
        case builtin(ProviderType)
        case custom(UUID)
    }

    /// 各厂商单轮的时间预算（秒）。
    /// 百炼最宽：AK 签发 + 网关查询 + NotLogined 重试一次 + 账户余额，是链路最长的。
    /// Gemini 次之：token 刷新循环最多 20s + cloudcode 两个 endpoint。
    private static func budget(for name: String) -> TimeInterval {
        switch name {
        case "aliyun": return 35
        case "gemini": return 30
        default:       return 25
        }
    }

    /// 给单个厂商的刷新套一层独立超时。
    ///
    /// 这是"一个厂商挂起就拖垮整轮刷新"的解药：`withTaskGroup` 会等待全部子任务，
    /// 以前任何一个厂商卡住都会让 refreshAll 永不返回，闸门被占死，之后每一次
    /// 定时 tick 和手动刷新都被静默丢弃。
    private func runProvider(
        _ name: String,
        key: ProviderKey? = nil,
        _ body: @escaping @Sendable @MainActor () async -> Void
    ) async {
        let start = DispatchTime.now()
        let finished = await withTimeout(seconds: Self.budget(for: name), label: name, operation: body)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000

        if finished {
            Log.provider.info("provider=\(name, privacy: .public) done in \(ms, format: .fixed(precision: 0))ms")
            return
        }

        Log.provider.error("provider=\(name, privacy: .public) TIMEOUT after \(ms, format: .fixed(precision: 0))ms，已放弃本轮")
        // 被放弃的厂商，其 isLoading 会停在 true（卡片一直转圈），这里补一次收尾。
        finishTimedOutProvider(key: key, name: name)
        if name == "gemini" {
            // 预算取消不是一次新的令牌网络失败，短退避后补刷，避免等完整定时周期。
            scheduleGeminiRetry(at: Date().addingTimeInterval(15))
        }
    }

    private func finishTimedOutProvider(key: ProviderKey?, name: String) {
        let message = I18n(.errRefreshTimeout)
        switch key {
        case .builtin(let type):
            if var quota = quotas[type] {
                quota.isLoading = false
                quota.errorMessage = message
                // 超时大多是网络未就绪/服务端无响应，不算「未配置」；授权态与旧数据保留
                quota.hadRefreshError = true
                quotas[type] = quota
            }
        case .custom(let id):
            if var quota = customQuotas[id] {
                quota.isLoading = false
                quota.errorMessage = message
                quota.hadRefreshError = true
                customQuotas[id] = quota
            }
        case .none:
            break
        }
    }

    /// 本轮参与刷新的厂商名，只用于日志（都是固定标识，不含任何凭证）
    private func enabledProviderNames() -> String {
        var names: [String] = []
        if settings.openAIEnabled { names.append("openai") }
        if settings.claudeEnabled { names.append("claude") }
        if settings.geminiEnabled { names.append("gemini") }
        if settings.deepseekEnabled { names.append("deepseek") }
        if settings.volcengineEnabled { names.append("volcengine") }
        if settings.kimiEnabled { names.append("kimi") }
        if settings.openRouterEnabled { names.append("openrouter") }
        if settings.glmEnabled { names.append("glm") }
        if settings.aliyunEnabled { names.append("aliyun") }
        let customCount = settings.customProviders.filter(\.isEnabled).count
        if customCount > 0 { names.append("custom×\(customCount)") }
        return names.joined(separator: ",")
    }

    /// 本轮实际参与刷新的厂商数（内置启用数 + 启用的自定义厂商数）。
    /// 与 enabledProviderNames 的判定字段一一对应；custom×N 在这里按 N 计。
    private func enabledProviderCount() -> Int {
        let builtinCount = [
            settings.openAIEnabled, settings.claudeEnabled, settings.geminiEnabled,
            settings.deepseekEnabled, settings.volcengineEnabled, settings.kimiEnabled,
            settings.openRouterEnabled, settings.glmEnabled, settings.aliyunEnabled,
        ].filter { $0 }.count
        return builtinCount + settings.customProviders.filter(\.isEnabled).count
    }

    /// 所有厂商中最近一次成功更新的时间
    private func latestQuotaUpdate() -> Date? {
        let providerDates = quotas.values.compactMap(\.lastUpdated)
        let customDates = customQuotas.values.compactMap(\.lastUpdated)
        return (providerDates + customDates).max()
    }

    // MARK: - 简单厂商的表驱动刷新

    /// 六个简单厂商共用的执行器，流程与原 refreshGLM / refreshOpenAI / refreshDeepSeek /
    /// refreshVolcengine / refreshKimi / refreshOpenRouter 逐句一致：
    /// 置 loading 并立即 commit（卡片先转圈）→ 空 Key 判未配置后直接收尾 → 调 service →
    /// 写窗口/账号/授权态 →（有余额的厂商）过一遍 processBalance → 失败只置 hadRefreshError
    /// （保留授权态与旧数据）→ 收尾 commit。
    ///
    /// 两次 commit 都用入口处捕获的 `gen`，被闸门抢占的旧轮次写回会被丢弃 —— 这条语义
    /// 由 `commit(_:for:gen:)` 统一保证，不在描述符里。
    private func runSimpleRefresh(_ spec: ProviderRefreshDescriptor) async {
        let gen = refreshGeneration
        let subscriptionMode = settings.openAIUseCodexSubscription
        let codexPath = settings.codexExecutablePath
        let fetchSettings = settings
        func isCurrentOpenAIConfiguration() -> Bool {
            spec.type != .openAI || (settings.openAIUseCodexSubscription == subscriptionMode
                && settings.codexExecutablePath == codexPath)
        }
        var quota = quotas[spec.type] ?? ProviderQuota(provider: spec.type)
        // A failed query in a newly selected mode must not display the previous mode's quota.
        if spec.type == .openAI && quota.isAuthorized
            && subscriptionMode != (quota.accountInfo?.hasPrefix("Codex · ") == true) {
            quota = ProviderQuota(provider: spec.type)
        }
        quota = SimpleQuotaTransition.beginLoading(quota)
        commit(quota, for: spec.type, gen: gen)

        guard (spec.type == .openAI && subscriptionMode)
            || !spec.apiKey(settings).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let message = I18n(missingKeyMessage(key: spec.secretKey, missing: spec.missingKeyMessage))
            quota = SimpleQuotaTransition.missingKey(quota, message: message)
            quota = SimpleQuotaTransition.finishLoading(quota)
            commit(quota, for: spec.type, gen: gen)
            return
        }

        do {
            let res = try await spec.fetch(fetchSettings)
            guard isCurrentOpenAIConfiguration() else { return }
            quota = SimpleQuotaTransition.success(
                quota,
                fiveHour: res.fiveHour,
                weekly: res.weekly,
                account: res.account,
                now: Date()
            )

            if let balance = spec.balance {
                // 阈值与 displayName 必须在 await 之后读：与原实现一致，设置页在请求期间
                // 改过阈值时，本轮就按新阈值判低余额
                let window = balance.slot == .fiveHour ? quota.fiveHourWindow : quota.weeklyWindow
                let updated = await processBalance(
                    providerKey: balance.providerKey,
                    displayName: spec.type.displayName,
                    window: window,
                    threshold: balance.threshold(settings)
                )
                if balance.slot == .fiveHour {
                    quota.fiveHourWindow = updated
                } else {
                    quota.weeklyWindow = updated
                }
            }
        } catch {
            guard isCurrentOpenAIConfiguration() else { return }
            // Key 已配置的失败按「刷新失败」处理（可能是网络未就绪），不算未配置
            quota = SimpleQuotaTransition.failure(quota, message: error.localizedDescription)
            Log.provider.error("provider=\(spec.logName, privacy: .public) failed: \(error.localizedDescription)")
        }

        quota = SimpleQuotaTransition.finishLoading(quota)
        commit(quota, for: spec.type, gen: gen)
    }

    public func refreshClaude() async {
        let gen = refreshGeneration
        var quota = quotas[.claudeCode] ?? ProviderQuota(provider: .claudeCode)
        quota.isLoading = true
        quota.errorMessage = nil
        commit(quota, for: .claudeCode, gen: gen)

        let localClaude = await ClaudeService.shared.readLocalClaudeJson()
        let hasAnthropicKey = !settings.anthropicApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        var foundAuth = false

        // 1. 订阅额度：实时查远端优先（手填 token → Claude Code 自己的 access token）；
        // 都查不到才退回 ~/.claude.json 缓存，并标注缓存时间。以前没手填 token 时只读缓存，
        // 而缓存只在 Claude Code 自己查用量时才更新，「更新于」却每轮都是新的 —— 这就是「额度刷新不及时」。
        let remote = await fetchClaudeRemoteUsage()
        claudeSubscriptionIsLive = remote.usage != nil
        if let res = remote.usage {
            quota.fiveHourWindow = res.fiveHour
            quota.weeklyWindow = res.weekly
            // 远端若暂未下发 scoped 周额度，回落本地缓存，任一路有数据即可显示
            quota.scopedWeeklyWindow = res.scopedWeekly ?? localClaude?.scopedWeekly
            quota.isAuthorized = true
            if let acc = res.account ?? localClaude?.account { quota.accountInfo = acc }
            quota.isFromLocalCache = false
            quota.localCacheFetchedAt = nil
            foundAuth = true
        } else if let local = localClaude {
            quota.fiveHourWindow = local.fiveHour
            quota.weeklyWindow = local.weekly
            quota.scopedWeeklyWindow = local.scopedWeekly
            quota.isAuthorized = true
            if let acc = local.account { quota.accountInfo = acc }
            quota.isFromLocalCache = true
            quota.localCacheFetchedAt = local.fetchedAt
            foundAuth = true
        } else if let error = remote.error {
            quota.errorMessage = error.localizedDescription
            Log.provider.error("provider=claude failed: \(error.localizedDescription)")
        }

        // 2. If Anthropic API Key is present
        if hasAnthropicKey {
            do {
                let res = try await ClaudeService.shared.fetchAnthropicQuota(
                    apiKey: settings.anthropicApiKey,
                    endpoint: settings.anthropicEndpoint
                )
                if quota.fiveHourWindow == nil {
                    quota.fiveHourWindow = res.primary
                }
                if quota.weeklyWindow == nil {
                    quota.weeklyWindow = res.secondary
                }
                if let acc = res.account {
                    if let prev = quota.accountInfo, !prev.isEmpty {
                        quota.accountInfo = "\(prev) • \(acc)"
                    } else {
                        quota.accountInfo = acc
                    }
                }
                quota.isAuthorized = true
                foundAuth = true
            } catch {
                if !foundAuth {
                    quota.errorMessage = error.localizedDescription
                    Log.provider.error("provider=claude failed: \(error.localizedDescription)")
                }
            }
        }

        if !foundAuth {
            if quota.errorMessage != nil {
                // 配了授权来源但全部失败（多为网络未就绪）：按刷新失败处理，不算未配置
                quota.hadRefreshError = true
            } else {
                quota.isAuthorized = false
                quota.errorMessage = I18n(.errMissingAnthropicAuth)
            }
        }

        // 与其他厂商对齐：只有真的拿到数据才算一次成功更新
        if foundAuth {
            quota.hadRefreshError = false
            quota.lastUpdated = Date()
        }
        quota.isLoading = false
        commit(quota, for: .claudeCode, gen: gen)
    }

    /// 最近一轮 Claude 订阅额度是否来自实时查询（而非本地缓存 / API Key），供设置页按钮给出对症提示
    private var claudeSubscriptionIsLive = false

    /// 依次用设置里手填的 token、Claude Code 自己的 OAuth access token 查实时用量，第一个成功的为准。
    /// 都没有或都失败时 usage 为 nil，error 是最后一次失败的原因（没发出请求则为 nil），
    /// 由调用方退回本地缓存。Claude Code 的 token 只用不续：过期就等它自己续期。
    private func fetchClaudeRemoteUsage() async -> (usage: ClaudeRemoteUsage?, error: Error?) {
        var lastError: Error?

        let manualToken = settings.claudeToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manualToken.isEmpty {
            do {
                return (try await ClaudeService.shared.fetchRemoteUsage(token: manualToken), nil)
            } catch {
                lastError = error
                Log.provider.notice("provider=claude 手填 token 查询失败，改用 Claude Code 凭证: \(error.localizedDescription, privacy: .public)")
            }
        }

        guard let credential = await ClaudeService.shared.readClaudeCodeCredential() else {
            Log.provider.notice("provider=claude 未取得 Claude Code 凭证，退回本地缓存")
            return (nil, lastError)
        }
        guard credential.isUsable(at: Date()) else {
            Log.provider.notice("provider=claude Claude Code access token 已过期，等它自行续期，退回本地缓存")
            return (nil, lastError)
        }
        do {
            return (try await ClaudeService.shared.fetchRemoteUsage(token: credential.accessToken), nil)
        } catch {
            Log.provider.notice("provider=claude Claude Code 凭证查询失败，退回本地缓存: \(error.localizedDescription, privacy: .public)")
            return (nil, error)
        }
    }

    private func cancelGeminiRetry() {
        geminiRetry.cancel()
        geminiRetryCredentials = nil
    }

    private func scheduleGeminiRetry(at deadline: Date) {
        guard settings.geminiEnabled else { return }
        let credentials = GeminiRetryCredentials(settings)
        if geminiRetryCredentials != credentials {
            cancelGeminiRetry()
            geminiRetryCredentials = credentials
        }
        geminiRetry.schedule(at: deadline, ready: { [weak self] in
            guard let self else { return true }
            return !self.isRefreshing && !self.geminiRefreshInProgress
        }) { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.settings.geminiEnabled,
                  GeminiRetryCredentials(self.settings) == credentials,
                  self.quotas[.gemini]?.hadRefreshError == true else { return }
            Log.provider.notice("provider=gemini 冷却/退避结束，自动补刷")
            await self.refreshAll(trigger: .geminiRetry)
        }
    }

    public func refreshGemini() async {
        // 设置页可直接调用此方法；等待它结束，避免全局轮次静默跳过 Gemini。
        while geminiRefreshInProgress {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
        }
        guard !Task.isCancelled else { return }
        geminiRefreshInProgress = true
        let gen = refreshGeneration
        defer {
            geminiRefreshInProgress = false
            if gen == refreshGeneration, var current = quotas[.gemini] {
                current.isLoading = false
                quotas[.gemini] = current
            }
        }
        var quota = quotas[.gemini] ?? ProviderQuota(provider: .gemini)
        quota.isLoading = true
        quota.errorMessage = nil
        commit(quota, for: .gemini, gen: gen)

        let hasApiKey = !settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        // 1. Prioritize Google AI Studio API Key if configured
        if hasApiKey {
            do {
                let res = try await GeminiService.shared.fetchQuotaWithApiKey(
                    apiKey: settings.geminiApiKey,
                    endpoint: settings.geminiEndpoint
                )
                guard !Task.isCancelled, gen == refreshGeneration else { return }
                cancelGeminiRetry()
                quota.fiveHourWindow = res.fiveHour
                quota.weeklyWindow = res.weekly
                quota.scopedWeeklyWindow = nil
                // API Key 路径与周额度无关：从 OAuth 切过来后不能残留旧提示
                quota.isWeeklyQuotaUnavailable = false
                quota.isAuthorized = true
                quota.hadRefreshError = false
                quota.accountInfo = res.account
                quota.lastUpdated = Date()
                quota.isLoading = false
                commit(quota, for: .gemini, gen: gen)
                return
            } catch {
                guard !Task.isCancelled, !GeminiService.isCancellation(error) else { return }
                // If API Key failed, only fall back to OAuth/local if available
                let local = await GeminiService.shared.readLocalGeminiConfig(storedRefreshToken: settings.geminiRefreshToken)
                let hasOAuth = !settings.geminiToken.isEmpty || local.account != nil || local.token != nil || local.refreshToken != nil
                guard !Task.isCancelled, gen == refreshGeneration else { return }
                if !hasOAuth {
                    cancelGeminiRetry()
                    // Key 已配置：失败按「刷新失败」处理（可能是网络未就绪），不算未配置
                    quota.hadRefreshError = true
                    quota.errorMessage = error.localizedDescription
                    Log.provider.error("provider=gemini failed: \(error.localizedDescription)")
                    quota.isLoading = false
                    commit(quota, for: .gemini, gen: gen)
                    return
                }
            }
        }

        // 2. OAuth Web Login / Local Credentials Fallback
        do {
            let res = try await GeminiService.shared.fetchQuota(
                token: settings.geminiToken,
                storedRefreshToken: settings.geminiRefreshToken
            )
            guard !Task.isCancelled, gen == refreshGeneration else { return }
            cancelGeminiRetry()
            quota.fiveHourWindow = res.fiveHour
            quota.weeklyWindow = res.weekly
            quota.scopedWeeklyWindow = res.scopedWeekly
            quota.isWeeklyQuotaUnavailable = res.weeklyUnavailable
            quota.isAuthorized = true
            quota.hadRefreshError = false
            if let acc = res.account { quota.accountInfo = acc }
            quota.lastUpdated = Date()
            persistGeminiRefreshToken(res.refreshToken)
            // 自有登录的 refresh_token 已被服务层自动清掉（被判 invalid_grant）时，
            // 展示层的账号标记同步撤下，别让设置页显示一个实际已失效的登录。
            if !settings.geminiOwnAccount.isEmpty, await GeminiService.shared.hasOwnLogin() == false {
                settings.geminiOwnAccount = ""
                saveSettings()
            }
        } catch {
            guard !Task.isCancelled, !GeminiService.isCancellation(error), gen == refreshGeneration else { return }
            if let credentialError = error as? GeminiService.CredentialError, let retryAt = credentialError.retryAt {
                scheduleGeminiRetry(at: retryAt)
            } else {
                cancelGeminiRetry()
            }
            // 授权来源存在但失败（多为网络未就绪）：不算未配置，保留授权态与旧数据
            quota.hadRefreshError = true
            quota.errorMessage = error.localizedDescription
            Log.provider.error("provider=gemini failed: \(error.localizedDescription)")
            if let credError = error as? GeminiService.CredentialError, credError.stage == .ownLoginRevoked,
               !settings.geminiOwnAccount.isEmpty {
                settings.geminiOwnAccount = ""
                saveSettings()
            }
        }

        guard !Task.isCancelled else { return }
        quota.isLoading = false
        commit(quota, for: .gemini, gen: gen)
    }

    /// 表驱动：公共流程见 `runSimpleRefresh`，本厂商的差异见 `ProviderRefreshDescriptor.glm`
    public func refreshGLM() async {
        await runSimpleRefresh(.glm)
    }

    public func refreshAliyun() async {
        let gen = refreshGeneration
        var quota = quotas[.aliyunBailian] ?? ProviderQuota(provider: .aliyunBailian)
        quota.isLoading = true
        quota.errorMessage = nil
        commit(quota, for: .aliyunBailian, gen: gen)

        do {
            // 钥匙串必须在后台线程读。同步的 SecItemCopyMatching 一旦在 MainActor 上
            // 卡住（授权框、钥匙串锁定、securityd 繁忙），主线程冻结会让所有 provider
            // 的刷新任务一起停摆，超时哨兵也恢复不了 —— 就是"定时刷新整体不动"的成因。
            let prefetched = await KeychainSecretStore.shared.prefetch(
                [.aliyunAccessKeySecret, .aliyunConsoleAccessToken]
            )
            // ~/.bailian/config.json 同样在后台读；传空配置而非 nil，避免 resolveCredentials
            // 在主线程上再同步读一次盘
            let cliConfig = settings.aliyunReuseCLIConfig
                ? (await BailianCLIConfig.loadFromDiskAsync() ?? BailianCLIConfig())
                : BailianCLIConfig()
            let credentials = AliyunBailianService.resolveCredentials(
                settings: settings,
                secretStore: prefetched,
                cliConfig: cliConfig
            )
            let res = try await AliyunBailianService.shared.fetchQuota(credentials: credentials)

            // 新签发的控制台令牌落进安全存储，下次刷新直接复用，避免重复签发。
            // 写入同样不能阻塞主线程，交给后台队列。
            if let refreshed = res.refreshedToken, !refreshed.isEmpty {
                KeychainSecretStore.shared.setInBackground(refreshed, for: .aliyunConsoleAccessToken)
            }

            quota.fiveHourWindow = res.fiveHour
            quota.weeklyWindow = res.longWindow
            quota.accountInfo = res.account
            quota.isAuthorized = true
            quota.hadRefreshError = false
            // 网关成功但没返回窗口数据时，用 note 说明「可能不限量」，
            // 而不是让卡片停在「同步中」——但仍算已授权，不是失败态
            quota.errorMessage = res.note
            quota.lastUpdated = Date()

            // 账户现金余额与额度相互独立：需要 AK/SK 且额外的 bss:DescribeAcccount 权限，
            // 查不到时静默跳过，不能连累已经拿到的额度数据
            if credentials.hasAccessKey,
               let balance = try? await AliyunBailianService.shared.fetchAccountBalance(credentials) {
                let window = TokenWindow.balance(
                    title: .accountBalance,
                    amount: balance.amount,
                    currency: balance.currency,
                    warningThreshold: settings.aliyunBalanceAlertThreshold,
                    criticalThreshold: settings.aliyunBalanceAlertThreshold / 2
                )
                quota.balanceWindow = await processBalance(
                    providerKey: "aliyun",
                    displayName: ProviderType.aliyunBailian.displayName,
                    window: window,
                    threshold: settings.aliyunBalanceAlertThreshold
                )
            } else {
                quota.balanceWindow = nil
            }
        } catch {
            if let channelError = error as? AliyunChannelError, case .missingCredentials = channelError {
                // 百炼没有「Key 为空」前置检查：完全没配凭据在这里浮出，维持未配置态
                quota.isAuthorized = false
            } else {
                // 其余失败（网络未就绪/超时/网关错误）按「刷新失败」处理，保留授权态与旧数据
                quota.hadRefreshError = true
            }
            quota.errorMessage = error.localizedDescription
            Log.provider.error("provider=aliyun failed: \(error.localizedDescription)")
        }

        quota.isLoading = false
        commit(quota, for: .aliyunBailian, gen: gen)
    }

    /// 设置页「读取本地 CLI 授权」的结果，决定给用户哪条提示
    public enum ClaudeLocalImportResult: Equatable {
        /// 拿到了实时数据
        case live
        /// 只读到 ~/.claude.json 缓存（Claude Code 凭证缺失、已过期或网络异常）
        case cacheOnly
        /// 本地什么都没有
        case notFound
    }

    /// 设置页「读取本地 CLI 授权」：立刻刷一轮 Claude，并按结果告诉用户是否已在实时查询。
    /// 读 Claude Code 凭证走 `/usr/bin/security`，无需授权框，所以这里不再有交互读取。
    public func importClaudeFromLocal() async -> ClaudeLocalImportResult {
        await refreshClaude()
        if claudeSubscriptionIsLive { return .live }
        // 只配了 API Key 时也是「已授权、非缓存」，但那不是订阅额度，不能报成「已实时」
        guard let quota = quotas[.claudeCode], quota.isAuthorized, quota.isFromLocalCache else { return .notFound }
        return .cacheOnly
    }

    /// 设置页按钮的入口，**全 App 唯一允许钥匙串弹授权框的地方**：用户在场，
    /// 点一次「始终允许」后 TokenBar 进入 Antigravity 条目的 ACL，刷新链路从此静默读取。
    /// async 是因为授权框会让那次钥匙串调用挂到用户点完为止 —— 调用方 SettingsView 用
    /// Task 包起来，别让按钮点击把主线程占住。
    public func importGeminiFromLocal() async -> Bool {
        cancelGeminiRetry()
        await GeminiService.shared.resetTokenRefreshState()
        let local = await GeminiService.shared.readLocalGeminiConfig(
            storedRefreshToken: settings.geminiRefreshToken,
            allowKeychainInteraction: true
        )
        if let token = local.token {
            settings.geminiToken = token
            saveSettings()
            Task { await refreshGemini() }
            return true
        }
        return false
    }

    /// 把 ~/.gemini 里读到的 refresh_token 快照进自有钥匙串条目。
    /// 只在值变化时写：saveSettings 会走一遍全部凭证的 diff，别每轮刷新都触发。
    private func persistGeminiRefreshToken(_ refreshToken: String?) {
        guard let refreshToken, !refreshToken.isEmpty, refreshToken != settings.geminiRefreshToken else { return }
        settings.geminiRefreshToken = refreshToken
        saveSettings()
    }

    // MARK: - Gemini 自有 Google 登录

    /// 设置页「使用 Google 账号登录」的第一步：生成授权页 URL + loopback 端口。
    /// 返回 nil 表示本地连一个 OAuth client 都找不到（agy / Antigravity 都没装）。
    public func geminiGoogleLoginPlan() async -> GeminiService.GoogleLoginPlan? {
        await GeminiService.shared.prepareGoogleLogin()
    }

    /// 登录窗口拿到授权码后的第二步：换 token、落钥匙串、立刻刷一轮。
    /// 返回 false 时额度仍不可用，具体原因看 quotas[.gemini].errorMessage。
    public func completeGeminiGoogleLogin(code: String, redirectPort: Int) async -> Bool {
        cancelGeminiRetry()
        do {
            let res = try await GeminiService.shared.exchangeGoogleLoginCode(code: code, redirectPort: redirectPort)
            settings.geminiOwnAccount = res.account
            saveSettings()
            await refreshGemini()
            return quotas[.gemini]?.isAuthorized == true
        } catch {
            Log.provider.error("provider=gemini Google 登录交换失败: \(error.localizedDescription)")
            await refreshGemini()
            return false
        }
    }

    /// 「退出登录」：清自有凭证，回到本地 Antigravity 凭证链路。
    public func logoutGeminiOwnLogin() async {
        cancelGeminiRetry()
        await GeminiService.shared.clearOwnLogin()
        settings.geminiOwnAccount = ""
        saveSettings()
        await refreshGemini()
    }

    /// 表驱动：公共流程见 `runSimpleRefresh`，本厂商的差异见 `ProviderRefreshDescriptor.openAI`
    public func refreshOpenAI() async {
        await runSimpleRefresh(.openAI)
    }

    /// 表驱动：公共流程见 `runSimpleRefresh`，本厂商的差异见 `ProviderRefreshDescriptor.deepseek`
    public func refreshDeepSeek() async {
        await runSimpleRefresh(.deepseek)
    }

    /// 表驱动：公共流程见 `runSimpleRefresh`，本厂商的差异见 `ProviderRefreshDescriptor.openRouter`
    public func refreshOpenRouter() async {
        await runSimpleRefresh(.openRouter)
    }

    /// 表驱动：公共流程见 `runSimpleRefresh`，本厂商的差异见 `ProviderRefreshDescriptor.volcengine`
    public func refreshVolcengine() async {
        await runSimpleRefresh(.volcengine)
    }

    /// 表驱动：公共流程见 `runSimpleRefresh`，本厂商的差异见 `ProviderRefreshDescriptor.kimi`
    public func refreshKimi() async {
        await runSimpleRefresh(.kimi)
    }

    public func refreshCustomProvider(config: CustomProviderConfig) async {
        let gen = refreshGeneration
        var q = customQuotas[config.id] ?? CustomProviderQuota(
            configId: config.id,
            name: config.name,
            apiProtocol: config.apiProtocol,
            isEnabled: config.isEnabled
        )
        q.isLoading = true
        q.errorMessage = nil
        commitCustom(q, for: config.id, gen: gen)

        guard !config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            q.isAuthorized = false
            q.errorMessage = I18n(missingKeyMessage(key: SecretKey.custom(config.id, .apiKey), missing: .errMissingCustomKey))
            q.isLoading = false
            commitCustom(q, for: config.id, gen: gen)
            return
        }

        do {
            let res = try await CustomProviderService.shared.fetchQuota(config: config)
            q.primaryWindow = res.primary
            q.secondaryWindow = res.secondary
            q.accountInfo = res.account
            q.isAuthorized = true
            q.hadRefreshError = false
            q.lastUpdated = Date()

            // 余额窗口可能在主槽位（纯余额厂商）或副槽位（MiMo 等订阅+余额双通道厂商）
            let balanceIsPrimary = q.primaryWindow?.isBalance == true
            let balanceWin: TokenWindow? = balanceIsPrimary
                ? q.primaryWindow
                : (q.secondaryWindow?.isBalance == true ? q.secondaryWindow : nil)

            if let updated = await processBalance(
                providerKey: "custom:\(config.id.uuidString)",
                displayName: config.name,
                window: balanceWin,
                threshold: config.balanceAlertThreshold ?? 10
            ) {
                if balanceIsPrimary {
                    q.primaryWindow = updated
                } else {
                    q.secondaryWindow = updated
                }
            }
        } catch {
            q.hadRefreshError = true
            q.errorMessage = error.localizedDescription
            Log.provider.error("provider=custom failed: \(error.localizedDescription)")
        }

        q.isLoading = false
        commitCustom(q, for: config.id, gen: gen)
    }

    /// 余额窗口刷新成功后的统一处理：
    /// 1) 记录与上次刷新的差值；2) 写入本地历史并计算"预计可用天数"；
    /// 3) 低余额时发送一次系统通知，恢复到阈值 1.2 倍以上后重新武装。
    /// TokenWindow 是值类型，返回修改后的窗口由调用方回写到 quota。
    @discardableResult
    private func processBalance(providerKey: String, displayName: String, window: TokenWindow?, threshold: Double) async -> TokenWindow? {
        guard var window = window, window.isBalance, let amount = window.balanceAmount else {
            return window
        }

        if let prev = lastBalanceValues[providerKey] {
            window.lastDelta = amount - prev
        }
        lastBalanceValues[providerKey] = amount

        // 历史落盘与预测在 BalanceHistoryStore actor 上完成，不占主线程
        window.forecastDays = await BalanceHistoryStore.shared.recordAndForecast(providerKey: providerKey, value: amount)

        guard threshold > 0 else { return window }

        var shouldNotify = false
        if amount < threshold {
            if !balanceAlertedKeys.contains(providerKey) {
                balanceAlertedKeys.insert(providerKey)
                shouldNotify = true
            }
        } else if amount >= threshold * 1.2 {
            balanceAlertedKeys.remove(providerKey)
        }

        if shouldNotify {
            postLowBalanceNotification(displayName: displayName, balance: window.balanceFormatted)
        }

        return window
    }

    private func postLowBalanceNotification(displayName: String, balance: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = I18n(.lowBalanceTitle)
        content.body = String(format: I18n(.lowBalanceBody), displayName, balance)
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "low-balance-\(displayName)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )

        // 已授权过就直接投递，不再每次重调 requestAuthorization（#21）
        if notificationAuthorized {
            center.add(request)
            return
        }

        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            guard granted else { return }
            // 回调在任意队列；标志位归 MainActor 管，切回去再写
            Task { @MainActor in self?.notificationAuthorized = true }
            center.add(request)
        }
    }

    public func addCustomProvider(_ config: CustomProviderConfig) {
        settings.customProviders.append(config)
        customQuotas[config.id] = CustomProviderQuota(
            configId: config.id,
            name: config.name,
            apiProtocol: config.apiProtocol,
            isEnabled: config.isEnabled
        )
        saveSettings()
        Task {
            await refreshCustomProvider(config: config)
        }
    }

    public func updateCustomProvider(_ config: CustomProviderConfig) {
        if let idx = settings.customProviders.firstIndex(where: { $0.id == config.id }) {
            settings.customProviders[idx] = config
            saveSettings()
            Task {
                await refreshCustomProvider(config: config)
            }
        }
    }

    public func removeCustomProvider(id: UUID) {
        settings.customProviders.removeAll(where: { $0.id == id })
        // 厂商没了，它的钥匙串条目也一起清掉（saveSettings 的差异同步会看到这两个键从有变无）
        customQuotas.removeValue(forKey: id)
        lastBalanceValues.removeValue(forKey: "custom:\(id.uuidString)")
        balanceAlertedKeys.remove("custom:\(id.uuidString)")
        Task { await BalanceHistoryStore.shared.clear(providerKey: "custom:\(id.uuidString)") }
        saveSettings()
    }
}
