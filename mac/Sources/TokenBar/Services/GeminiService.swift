import Foundation

/// actor：这里有多个可变缓存字段（token 缓存与过期时间、候选 client 列表、刷新失败冷却），
/// 以前是普通 class 且方法全是 nonisolated async——MainActor 上的 refreshGemini 与设置页
/// 「测试」按钮可以并发进入，`antigravityClientCandidates` 的 removeAll / insert 就是数组的
/// 并发读写。actor 让这些状态天然串行化，公开方法本来就都是 async，调用方无需改动。
public actor GeminiService {
    public static let shared = GeminiService()

    private var googleClientId: String {
        return ProcessInfo.processInfo.environment["GOOGLE_CLIENT_ID"] ?? ""
    }
    private var googleClientSecrets: [String] {
        if let envSecret = ProcessInfo.processInfo.environment["GOOGLE_CLIENT_SECRET"], !envSecret.isEmpty {
            return [envSecret]
        }
        return []
    }

    // Antigravity (Google Code Assist) quota backend endpoints.
    // 分组返回集可能随端点和客户端版本变化，逐端点解析后再决定是否回退。
    // 两套后端各自记账：官方客户端只往其中一套发请求，另一套上同名的 Gemini 桶恒为满额。
    // 2026-11-26 对照实测：IDE 把 language_server 钉在 daily 上，真实用量只记在 daily；
    // cloudcode-pa 回的 weekly/5h remainingFraction 恒为 1。此前 cloudcode-pa 排第一且
    // 「首个解析出 Gemini 组的响应就用」，Gemini 卡片于是永远 100%。
    // 默认顺序跟随官方客户端当前的常量（daily 优先）；实际顺序见 orderedCloudCodeEndpoints。
    private static let cloudCodeEndpoints = [
        "https://daily-cloudcode-pa.googleapis.com",
        "https://cloudcode-pa.googleapis.com"
    ]
    static let preferredCloudCodeEndpointKey = "geminiCloudCodeEndpoint"

    // 配额后端曾按 User-Agent 中的客户端版本选择返回分组（2026-10-22 对照实测：裸 "antigravity"
    // 和 1.0.0 仅返回 Claude/GPT 组，官方 2.25.0 协议版本能返回 Gemini 的 weekly/5h）。
    // 2026-12-05 同凭据复测：2.25.0、2.38.0、裸 UA 的返回逐字节相同，都不含 Gemini 组——版本号
    // 已不是判别条件，跟到当前官方版本也拿不回周额度。保留 2.25.0：没有证据表明别的值更好。
    // 远程链路拿不到周额度时由 RemoteQuotaOutcome 标出（卡片提示 + WARN），不再静默。
    // 与 Windows 端 GeminiService.CloudCodeUserAgent 同源；这是接口兼容版本，不是 TokenBar 的应用版本。
    private static let cloudCodeUserAgent = "antigravity/2.25.0"

    // The OAuth client pair used for token refresh is the public "installed app" client that
    // Google ships inside the agy CLI / Antigravity IDE binaries. Nothing is embedded here:
    // candidates are discovered at runtime from the local installation (or the
    // ANTIGRAVITY_CLIENT_ID / ANTIGRAVITY_CLIENT_SECRET environment variables), and the
    // pair that successfully refreshes the stored token is cached for the session.
    private static let clientIdRegex = try! NSRegularExpression(pattern: "[0-9]{6,}-[a-z0-9]{10,}\\.apps\\.googleusercontent\\.com")
    private static let clientSecretRegex = try! NSRegularExpression(pattern: "GOCSPX-[A-Za-z0-9_-]{28}")

    private var antigravityClientCandidates: [(id: String, secret: String)]?

    /// 自有钥匙串里持久化的「上次刷成功的 client 配对」，`id|secret` 格式。
    /// 以前只在内存缓存：每次启动都要重扫几百 MB 的 agy 二进制才能拿回配对；
    /// 持久化后二进制被移动/更新也不影响既有 refresh_token 的刷新。
    private static let clientPairKey = SecretKey(account: "geminiAntigravityClient")

    private func getAntigravityClientCandidates() async -> [(id: String, secret: String)] {
        if let cached = antigravityClientCandidates {
            return cached
        }

        var list: [(id: String, secret: String)] = []
        let env = ProcessInfo.processInfo.environment
        if let envId = env["ANTIGRAVITY_CLIENT_ID"], !envId.isEmpty,
           let envSecret = env["ANTIGRAVITY_CLIENT_SECRET"], !envSecret.isEmpty {
            list.append((envId, envSecret))
            antigravityClientCandidates = list
            return list
        }

        // 持久化的工作配对最优先：它和已存的 refresh_token 是验证过能配对的
        if let persisted = await loadPersistedClient() {
            list.append(persisted)
        }

        // Legacy override: TokenBar's own web-login client (GOOGLE_CLIENT_ID/SECRET).
        if !googleClientId.isEmpty {
            for secret in googleClientSecrets {
                list.append((googleClientId, secret))
            }
        }

        // 扫描几百 MB 的二进制是重 IO，放到独立任务上跑，不占 actor 执行器
        let scanned = await Task.detached(priority: .utility) { Self.scanInstalledBinaries() }.value
        for id in scanned.ids {
            for secret in scanned.secrets {
                guard list.count < 8 else { break }
                list.append((id, secret))
            }
        }

        antigravityClientCandidates = list
        return list
    }

    private func loadPersistedClient() async -> (id: String, secret: String)? {
        guard case .found(let raw) = await KeychainSecretStore.shared.lookupAsync(Self.clientPairKey, timeout: 3) else { return nil }
        let parts = raw.split(separator: "|", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        return (id: String(parts[0]), secret: String(parts[1]))
    }

    private func persistWorkingClient(_ client: (id: String, secret: String)) async {
        await KeychainSecretStore.shared.setAsync("\(client.id)|\(client.secret)", for: Self.clientPairKey)
    }

    private static func scanInstalledBinaries() -> (ids: Set<String>, secrets: Set<String>) {
        var ids = Set<String>()
        var secrets = Set<String>()
        let home = FileManager.default.homeDirectoryForCurrentUser
        var targets = [
            home.appendingPathComponent(".gemini/bin/agy").path,
            "/usr/local/bin/agy",
            "/opt/homebrew/bin/agy"
        ]
        let languageServerDir = "/Applications/Antigravity.app/Contents/Resources/bin"
        if let names = try? FileManager.default.contentsOfDirectory(atPath: languageServerDir) {
            for name in names where name.hasPrefix("language_server") {
                targets.append((languageServerDir as NSString).appendingPathComponent(name))
            }
        }
        // Antigravity 更新后的新落点：~/.gemini/antigravity*/（antigravity-cli 等变体）。
        // 只挑可执行文件，最多补 4 个，避免把整个目录树都扫一遍。
        let geminiDir = home.appendingPathComponent(".gemini").path
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: geminiDir) {
            var extra = 0
            for entry in entries where entry.hasPrefix("antigravity") {
                guard extra < 4 else { break }
                let dir = (geminiDir as NSString).appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue,
                      let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
                for file in files {
                    let path = (dir as NSString).appendingPathComponent(file)
                    guard FileManager.default.isExecutableFile(atPath: path) else { continue }
                    targets.append(path)
                    extra += 1
                    if extra >= 4 { break }
                }
            }
        }
        for target in targets {
            if !ids.isEmpty && !secrets.isEmpty { break }
            if FileManager.default.fileExists(atPath: target) {
                scanFileForClientPatterns(target, ids: &ids, secrets: &secrets)
            }
        }
        return (ids, secrets)
    }

    /// Scans a large binary in overlapping chunks for the embedded OAuth client patterns.
    private static func scanFileForClientPatterns(_ path: String, ids: inout Set<String>, secrets: inout Set<String>) {
        let chunkSize = 4 * 1024 * 1024
        let overlap = 1024
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }

        var carryOver = Data()
        while true {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            let data = carryOver + chunk
            if let text = String(data: data, encoding: .isoLatin1) {
                Self.extractMatches(text, regex: Self.clientIdRegex, into: &ids)
                Self.extractMatches(text, regex: Self.clientSecretRegex, into: &secrets)
            }
            carryOver = data.suffix(overlap)
            if chunk.count < chunkSize { break }
        }
    }

    private static func extractMatches(_ text: String, regex: NSRegularExpression, into set: inout Set<String>) {
        let nsText = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            set.insert(nsText.substring(with: match.range))
        }
    }

    // Refreshed access tokens are short-lived (~1h); cache in memory instead of refreshing on every poll.
    private var cachedAccessToken: String?
    private var cachedAccessTokenExpiry = Date.distantPast

    /// 上一次令牌刷新整体失败的原因和截止时间。候选逐个试是个昂贵操作，
    /// 凭证真的失效时每轮刷新都重试一遍纯属浪费，冷却期内直接放弃。
    /// 与 AliyunBailianService.TokenCoordinator 的 failureCooldown 是同一套思路。
    private struct RefreshFailure {
        let credential: String
        let outcome: TokenRefreshOutcome
        let retryAt: Date
    }
    private var lastTokenRefreshFailure: RefreshFailure?

    // 测试仅替换网络与令牌刷新边界（令牌端点与 CloudCode 额度请求都走 send），
    // 不访问真实账号、钥匙串或已安装二进制。
    struct TokenRefreshEnvironment: Sendable {
        var candidates: @Sendable () async -> [(id: String, secret: String)]
        var send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
        var now: @Sendable () -> Date = { Date() }
    }
    private let tokenRefreshEnvironment: TokenRefreshEnvironment?

    init(tokenRefreshEnvironment: TokenRefreshEnvironment? = nil) {
        self.tokenRefreshEnvironment = tokenRefreshEnvironment
    }

    private var refreshNow: Date { tokenRefreshEnvironment?.now() ?? Date() }

    /// 登录来源切换时，旧 access token 和失败状态都不能继承给新凭证。
    func resetTokenRefreshState() {
        lastTokenRefreshFailure = nil
        cachedAccessToken = nil
        cachedAccessTokenExpiry = .distantPast
    }
    private static let tokenRefreshCooldown: TimeInterval = 120
    /// 单个候选的请求超时；候选循环的总预算见 refreshGoogleAccessToken
    private static let tokenRequestTimeout: TimeInterval = 8
    private static let tokenRefreshBudget: TimeInterval = 20
    /// 最多试几个 client 候选。曾经是全部 8 个 × 默认 60s 超时 = 单次刷新可以挂 8 分钟，
    /// 把 RefreshManager 的刷新闸门占死，导致定时刷新整体停摆，所以砍到 3。
    /// 但候选是 2 id × 2 secret 的笛卡尔积、Set 遍历序不定，砍到 3 会随机漏掉唯一
    /// 能用的那组配对（2026-09-13 断链演练实测踩中）。现在单请求 8s 超时 + 整循环
    /// 20s 硬预算已经把最坏耗时钉死，限额放宽到覆盖全部组合，由预算兜底。
    private static let tokenClientCandidateLimit = 8

    /// 401/403 的标记错误。internal 而非 private：单测要能断言「鉴权被拒时上抛的就是它」（与 Windows 端同口径）。
    struct QuotaAuthError: Error {}

    private var isZh: Bool { LocalizationManager.shared.effectiveLanguage == "zh" }

    // MARK: - 失败阶段

    /// Gemini 凭证链失败的具体阶段。此前只有一个 `keychainDenied` 布尔：只要外来钥匙串
    /// 读不到，**任何**环节的失败（refresh_token 被 Antigravity 轮换、配额接口 401、
    /// 刷新冷却中……）都显示成「钥匙串授权被拒」，把用户反复引向实际上无效的重新授权。
    /// 现在按真实阶段选文案，每个阶段对应一个确实有用的恢复动作。
    public enum CredentialStage: Equatable, Sendable {
        /// 外来条目被 ACL 拒（-25293/-25308），且本地没有任何其它凭证来源——
        /// 唯一活数据源被挡，去设置页授权一次即可永久恢复
        case keychainACL
        /// 哪里都没有凭证（未登录、未安装 Antigravity）
        case noCredentials
        /// refresh_token 存在但 Google 判 invalid_grant——已被 Antigravity 重新登录轮换
        case refreshTokenDead
        /// 刷新刚失败过、处于冷却期（瞬态，下轮自动重试）
        case refreshTokenCooldown
        /// token 端点网络不可达
        case tokenRefreshUnreachable
        /// 扫描出的 client id/secret 全部配不上（Antigravity 组件更新过）；
        /// 重启 TokenBar 触发重扫，或用 Google 账号登录绕开
        case clientMismatch
        /// 换到了 access token，但配额接口 401/403（scope 不足或协议变更）
        case quotaRejected
        /// TokenBar 自己的 Google 登录凭证被判无效（被重新授权吊销）
        case ownLoginRevoked
    }

    /// 带阶段的凭证错误。`errorDescription` 直接产出用户文案。
    public struct CredentialError: LocalizedError, Sendable {
        public let stage: CredentialStage
        public let retryAt: Date?
        public init(_ stage: CredentialStage, retryAt: Date? = nil) {
            self.stage = stage
            self.retryAt = retryAt
        }

        public var errorDescription: String? {
            let isZh = LocalizationManager.shared.effectiveLanguage == "zh"
            return message(isZh: isZh)
        }

        func message(isZh: Bool) -> String {
            let reason = GeminiService.credentialFailureMessage(stage, isZh: isZh)
            guard retryAt != nil else { return reason }
            if stage == .tokenRefreshUnreachable {
                return isZh
                    ? "无法连接 Google 账号服务，请检查网络；冷却结束后自动重试"
                    : "Cannot reach Google's account service; check the network. Will retry automatically after cooldown"
            }
            return reason
        }
    }

    /// 凭证拿不到时的用户文案，按失败阶段分流——每个阶段的恢复动作不同：
    /// - keychainACL：去设置页点「读取本地 Gemini 配置」→ 系统弹窗选「始终允许」。
    ///   在 Antigravity 重新登录**无效**——重建的条目 ACL 依然不含 TokenBar。
    /// - refreshTokenDead：Google 已判 invalid_grant，重试无用；推荐直接用 Google 账号登录。
    /// - 其余阶段同理，见各 case 注释。
    static func credentialFailureMessage(_ stage: CredentialStage, isZh: Bool) -> String {
        switch stage {
        case .keychainACL:
            return isZh
                ? "Gemini 钥匙串授权被拒：请到 设置 → Gemini 点「读取本地 Gemini 配置」，并在系统弹窗中选「始终允许」"
                : "Gemini keychain access denied. Open Settings → Gemini, click \"Read Local Gemini Credentials\" and choose \"Always Allow\" in the system prompt"
        case .noCredentials:
            return isZh
                ? "未找到 Gemini 凭证：请在 设置 → Gemini 用 Google 账号登录，或先在 Antigravity 中登录"
                : "No Gemini credentials found. Sign in with your Google account in Settings → Gemini, or log in via Antigravity first"
        case .refreshTokenDead:
            return isZh
                ? "Gemini 凭证已失效（Antigravity 重新登录会轮换 refresh_token）。推荐在 设置 → Gemini 直接用 Google 账号登录，一次登录不再依赖本地文件"
                : "Gemini credentials are no longer valid (Antigravity re-logins rotate the refresh_token). Sign in with your Google account in Settings → Gemini for a login that no longer depends on local files"
        case .refreshTokenCooldown:
            return isZh
                ? "Gemini 令牌刷新冷却中，稍后自动重试"
                : "Gemini token refresh is cooling down; it will retry automatically"
        case .tokenRefreshUnreachable:
            return isZh
                ? "无法连接 Google 账号服务，请检查网络后稍候重试"
                : "Cannot reach Google's account service; check the network and retry later"
        case .clientMismatch:
            return isZh
                ? "本地 OAuth 客户端配对失效（Antigravity 组件更新过）：请重启 TokenBar 重新扫描，或在 设置 → Gemini 用 Google 账号登录"
                : "Local OAuth client pairing is broken (Antigravity components updated). Restart TokenBar to rescan, or sign in with your Google account in Settings → Gemini"
        case .quotaRejected:
            return isZh
                ? "额度接口拒绝了访问令牌（权限不足或接口协议变更），请尝试重新登录"
                : "The quota API rejected the access token (insufficient scopes or a protocol change). Try signing in again"
        case .ownLoginRevoked:
            return isZh
                ? "TokenBar 的 Google 登录已失效（可能被重新授权吊销），请到 设置 → Gemini 重新登录"
                : "TokenBar's Google sign-in was revoked (possibly by a re-consent). Please sign in again in Settings → Gemini"
        }
    }

    // MARK: - 令牌刷新

    /// 一次 refresh_token 刷新的结构化结果。`String?` 时代调用方只知道「没成」，
    /// 分不清「凭证死了（重试无用）」「网络不通（重试有用）」「冷却中（本轮跳过）」。
    public enum TokenRefreshOutcome: Equatable, Sendable {
        case success(accessToken: String, expiresIn: TimeInterval)
        /// Google 判 invalid_grant：refresh_token 已被轮换/吊销，重试无用
        case invalidGrant
        /// 上一轮刚失败，冷却期内保留原始原因和固定截止时间。
        case cooldown(reason: CredentialStage, retryAt: Date)
        /// 取消不属于网络故障，也不应写入冷却状态。
        case cancelled
        /// token 端点网络不可达 / 全部候选超时
        case unreachable
        /// 候选都被判 invalid_client / unauthorized_client——本地扫描出的 id/secret
        /// 配不上（Antigravity 更换二进制后常见），不是网络问题也不是凭证失效
        case clientMismatch
        /// 一个候选都没有（env 未配、本地无 agy/Antigravity、且无持久化配对）
        case noCandidates

        var accessToken: String? {
            if case .success(let token, _) = self { return token }
            return nil
        }
    }

    // MARK: - 本地凭证

    /// `~/.gemini` 下三个回退文件的解析结果
    struct LocalGeminiFiles {
        var jetskiToken: String?
        var jetskiRefreshToken: String?
        var jetskiExpiry: Date?
        var oauthToken: String?
        var oauthRefreshToken: String?
        var account: String?
    }

    /// Antigravity 在 login.keychain 里的凭证条目（go-keyring 写入）。
    /// 这是**唯一持续更新**的数据源：Antigravity 每次刷新 access token 都原地更新它
    /// （`cdat` 不变、`mdat` 每小时变），而 `~/.gemini/jetski-standalone-oauth-token`
    /// 实测会停在几天前的旧 token 上。
    private static let antigravityKeychainService = "gemini"
    private static let antigravityKeychainAccount = "antigravity"

    struct KeychainCredentials: Equatable {
        var token: String?
        var refreshToken: String?
        var expiry: Date?
    }

    /// 以 TokenBar 自身签名身份读 Antigravity 的条目。
    ///
    /// 刷新链路传 `allowInteraction: false`：ACL 里还没有 TokenBar 时立刻拿到
    /// `.unavailable`，**绝不弹框**；用户在设置页点「读取本地 Gemini 配置」时传 true，
    /// 系统弹一次授权框、点「始终允许」后 TokenBar 进入该条目的 ACL，此后永久静默。
    /// 构建已固定开发者证书签名（Scripts/build_app.sh），ACL 按 designated requirement
    /// 匹配，重新编译不会失配。
    ///
    /// `denied` 只在 OSStatus 是 -25293/-25308（真正的 ACL 拒）时为 true。以前任何
    /// `.unavailable`（含超时、securityd 异常）都算「被拒」，把瞬态故障也引向重新授权。
    private func readAntigravityKeychain(allowInteraction: Bool) async -> (credentials: KeychainCredentials?, denied: Bool) {
        let result = await KeychainSecretStore.shared.readForeignDetailedAsync(
            service: Self.antigravityKeychainService,
            account: Self.antigravityKeychainAccount,
            allowInteraction: allowInteraction
        )
        guard case .found(let raw) = result.lookup, let payload = Self.decodeKeychainPayload(raw) else {
            // ACL 拒（典型 status=-25293）的恢复动作是去设置页重新授权，与「凭证真失效、
            // 去 Antigravity 重登」完全不同；其它 `.unavailable` 原因则两个动作都没用，
            // 由后续失败阶段决定文案，不在这里抢答。
            return (nil, result.lookup == .unavailable && result.isACLDenied)
        }
        return (KeychainCredentials(
            token: payload["access_token"] as? String,
            refreshToken: payload["refresh_token"] as? String,
            expiry: Self.parseServerDate(payload["expiry"])
        ), false)
    }

    /// 解 go-keyring 写入的值：JSON 外面再包一层 `go-keyring-base64:` 前缀的 base64。
    /// 返回内层 `token` 字典（含 access_token / refresh_token / expiry）。
    static func decodeKeychainPayload(_ raw: String) -> [String: Any]? {
        let jsonString: String
        if raw.hasPrefix("go-keyring-base64:") {
            let b64 = String(raw.dropFirst("go-keyring-base64:".count))
            guard let dec = Data(base64Encoded: b64), let s = String(data: dec, encoding: .utf8) else {
                Log.provider.error("provider=gemini 钥匙串 base64 解码失败")
                return nil
            }
            jsonString = s
        } else {
            jsonString = raw
        }
        guard let jsonData = jsonString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let tokDict = json["token"] as? [String: Any] else {
            Log.provider.error("provider=gemini 钥匙串内容格式不符")
            return nil
        }
        return tokDict
    }

    /// 三层来源的合并规则，抽成纯函数以便单测：
    /// 钥匙串（活数据）> `~/.gemini` 文件（可能陈旧）> 自有条目里的 refresh_token 快照。
    /// 钥匙串有 access_token 时连 expiry 一起用它的；缺的字段逐个从文件补。
    static func mergeCredentials(
        keychain: KeychainCredentials?,
        files: LocalGeminiFiles,
        storedRefreshToken: String?
    ) -> (token: String?, refreshToken: String?, expiry: Date?) {
        var token = keychain?.token
        var refreshToken = keychain?.refreshToken
        var expiry = keychain?.expiry

        if token == nil {
            token = files.jetskiToken
            expiry = files.jetskiExpiry
        }
        if refreshToken == nil { refreshToken = files.jetskiRefreshToken }

        if token == nil { token = files.oauthToken }
        if refreshToken == nil { refreshToken = files.oauthRefreshToken }

        if refreshToken == nil, let stored = storedRefreshToken, !stored.isEmpty { refreshToken = stored }

        return (token, refreshToken, expiry)
    }

    /// Read local Gemini credentials: Antigravity keychain entry + ~/.gemini files.
    ///
    /// - Parameter allowKeychainInteraction: 只有设置页的显式按钮传 true。刷新链路必须是
    ///   false——授权框弹出会让 securityd 那次调用无限期挂起，而且每轮刷新弹一次就是
    ///   这个 Bug 本身。
    /// - Parameter storedRefreshToken: TokenBar 自有钥匙串条目里的 refresh_token 快照，
    ///   前两层都没有时兜底，避免 Antigravity 卸载后额度失联。
    public func readLocalGeminiConfig(
        storedRefreshToken: String? = nil,
        allowKeychainInteraction: Bool = false
    ) async -> (token: String?, refreshToken: String?, account: String?, expiry: Date?, keychainDenied: Bool) {
        let keychain = await readAntigravityKeychain(allowInteraction: allowKeychainInteraction)
        let files = await Self.readLocalGeminiFiles()
        let merged = Self.mergeCredentials(keychain: keychain.credentials, files: files, storedRefreshToken: storedRefreshToken)
        Log.provider.debug("provider=gemini 凭证来源 keychain=\(keychain.credentials != nil, privacy: .public) file=\(files.jetskiToken != nil, privacy: .public)")
        return (merged.token, merged.refreshToken, files.account, merged.expiry, keychain.denied)
    }

    /// 在后台队列读 `~/.gemini` 下的三个文件。都是本地小文件，没有超时看门狗的必要，
    /// 但同样不该占着主线程。
    private static func readLocalGeminiFiles() async -> LocalGeminiFiles {
        await withCheckedContinuation { (continuation: CheckedContinuation<LocalGeminiFiles, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: parseLocalGeminiFiles(homeDir: FileManager.default.homeDirectoryForCurrentUser))
            }
        }
    }

    // MARK: - 自有 Google 登录（loopback OAuth）

    /// TokenBar 自己通过 Google 账号登录换来的 refresh_token，存在**自己的**钥匙串条目里。
    /// 与外来 Antigravity 条目的根本区别：ACL 归 TokenBar 所有，永远不需要系统授权框；
    /// Antigravity 重登轮换 token、条目重建重置 ACL，都影响不到它。
    private static let ownRefreshTokenKey = SecretKey(account: "geminiOwnRefreshToken")

    private var ownRefreshTokenCache: String?
    private var ownRefreshTokenLoaded = false
    /// 登录成功时记下的账号（来自 id_token / userinfo），自有路径显示用
    private var ownAccountHint: String?
    /// 一次登录流程中「授权 URL 用的 client」必须和「换 code 的 client」完全一致，
    /// 否则 code 会被 Google 拒收；pendingLoginClient 在 prepare 与 exchange 之间钉住它。
    private var pendingLoginClient: (id: String, secret: String)?

    /// 读取自有登录凭证。钥匙串暂时读不到时不置 loaded——下一轮刷新自然重试。
    public func loadOwnRefreshToken() async -> String? {
        if ownRefreshTokenLoaded { return ownRefreshTokenCache }
        switch await KeychainSecretStore.shared.lookupAsync(Self.ownRefreshTokenKey) {
        case .found(let value):
            ownRefreshTokenCache = value
            ownRefreshTokenLoaded = true
            return value
        case .absent:
            ownRefreshTokenCache = nil
            ownRefreshTokenLoaded = true
            return nil
        case .unavailable:
            return nil
        }
    }

    /// 自有登录是否处于有效状态（设置页展示 / 失效后自愈用）
    public func hasOwnLogin() async -> Bool {
        guard let token = await loadOwnRefreshToken() else { return false }
        return !token.isEmpty
    }

    private func clearOwnRefreshToken() {
        ownRefreshTokenCache = nil
        ownRefreshTokenLoaded = true
        resetTokenRefreshState()
        Task { await KeychainSecretStore.shared.deleteAsync(Self.ownRefreshTokenKey) }
    }

    /// 「退出登录」：清自有凭证与账号提示，回到本地凭证链路。
    public func clearOwnLogin() async {
        clearOwnRefreshToken()
        ownAccountHint = nil
        await KeychainSecretStore.shared.deleteAsync(Self.ownRefreshTokenKey)
    }

    /// 一次 Google 登录的全部前置信息：授权页 URL + loopback 端口。
    public struct GoogleLoginPlan: Sendable {
        public let authorizeURL: URL
        public let redirectPort: Int
    }

    /// 与 Antigravity 凭证完全相同的 scope 集合（从 agy 刷出的 token 实测得到），
    /// 保证自有登录换出的 access token 对配额接口有同等权限。
    public static let loginScopes = [
        "openid",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/aicode",
        "https://www.googleapis.com/auth/experimentsandconfigs",
    ]

    /// 构造授权页 URL（loopback 重定向，随机端口）。本地找不到任何 OAuth client 时返回 nil。
    public func prepareGoogleLogin() async -> GoogleLoginPlan? {
        guard let client = await getAntigravityClientCandidates().first else { return nil }
        pendingLoginClient = client
        let port = Int.random(in: 21000...60000)

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "redirect_uri", value: "http://localhost:\(port)"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.loginScopes.joined(separator: " ")),
            // access_type=offline + prompt=consent 确保 Google 一定下发 refresh_token
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        guard let url = comps.url else {
            pendingLoginClient = nil
            return nil
        }
        return GoogleLoginPlan(authorizeURL: url, redirectPort: port)
    }

    /// 用授权码换 token 并落库。`redirectPort` 必须与 `prepareGoogleLogin` 返回的一致。
    public func exchangeGoogleLoginCode(code: String, redirectPort: Int) async throws -> (account: String, refreshToken: String) {
        guard let tokenUrl = URL(string: "https://oauth2.googleapis.com/token") else {
            throw CredentialError(.tokenRefreshUnreachable)
        }
        let client: (id: String, secret: String)?
        if let pending = pendingLoginClient {
            client = pending
        } else {
            client = await getAntigravityClientCandidates().first
        }
        guard let client else { throw CredentialError(.noCredentials) }

        var request = URLRequest(url: tokenUrl)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let params = [
            "client_id": client.id,
            "client_secret": client.secret,
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": "http://localhost:\(redirectPort)"
        ]
        request.httpBody = Self.formBody(params)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await HTTPClient.data(for: request)
        } catch {
            throw CredentialError(.tokenRefreshUnreachable)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let refreshToken = json["refresh_token"] as? String, !refreshToken.isEmpty else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"
            Log.provider.error("provider=gemini Google 登录 code 交换失败: \(detail, privacy: .public)")
            throw CredentialError(.ownLoginRevoked)
        }

        pendingLoginClient = nil
        await persistWorkingClient(client)
        // 落自有钥匙串条目：以前只放内存，App 一重启自有登录就丢，又退回 Antigravity 链路。
        // 写失败也保留内存值（本次运行照常可用），只记 error，别为此让整个登录失败。
        if await KeychainSecretStore.shared.setAsync(refreshToken, for: Self.ownRefreshTokenKey) == false {
            Log.provider.error("provider=gemini 自有登录 refresh_token 写入钥匙串失败，重启后需重新登录")
        }
        resetTokenRefreshState()
        ownRefreshTokenCache = refreshToken
        ownRefreshTokenLoaded = true
        let accessToken = json["access_token"] as? String
        if let accessToken {
            cachedAccessToken = accessToken
            let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
            cachedAccessTokenExpiry = Date().addingTimeInterval(max(60, expiresIn - 120))
        }
        if let idEmail = Self.emailFromIDToken(json["id_token"] as? String) {
            ownAccountHint = idEmail
        } else if let accessToken {
            ownAccountHint = await fetchUserInfo(token: accessToken)
        }
        let account = ownAccountHint ?? "Google Account"
        return (account, refreshToken)
    }

    /// `application/x-www-form-urlencoded` 请求体，严格 RFC 3986 编码。
    /// 不能用 `.urlQueryAllowed`——它不转义 `& = +`，refresh_token / client_secret
    /// 含这些字符时表单体直接被拆坏（与 AliyunBailianService.formBody 同一坑）。
    static func formBody(_ params: [String: String]) -> Data {
        params
            .sorted { $0.key < $1.key }
            .map { "\(AliyunSigner.percentEncode($0.key))=\(AliyunSigner.percentEncode($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8) ?? Data()
    }

    /// 从 Google id_token（JWT）里解出 email。不做签名校验：token 是刚从 Google 的
    /// TLS 响应体里拿到的，中间没有不可信环节；这里只是展示账号，不是鉴权依据。
    static func emailFromIDToken(_ idToken: String?) -> String? {
        guard let idToken else { return nil }
        let parts = idToken.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["email"] as? String
    }

    /// 纯解析：给定 home 目录读三个文件。抽出来是为了让单测用临时目录喂 fixture，
    /// 而不是依赖开发者机器上真实的 ~/.gemini。
    static func parseLocalGeminiFiles(homeDir: URL) -> LocalGeminiFiles {
                let jetskiTokenPath = homeDir.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
                let oauthCredsPath = homeDir.appendingPathComponent(".gemini/oauth_creds.json")
                let accountsPath = homeDir.appendingPathComponent(".gemini/google_accounts.json")

                var result = LocalGeminiFiles()

                // 1. jetski-standalone-oauth-token
                if let data = try? Data(contentsOf: jetskiTokenPath),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let tokDict = json["token"] as? [String: Any] {
                    result.jetskiToken = tokDict["access_token"] as? String
                    result.jetskiRefreshToken = tokDict["refresh_token"] as? String
                    result.jetskiExpiry = Self.parseServerDate(tokDict["expiry"])
                }

                // 2. oauth_creds.json
                if let data = try? Data(contentsOf: oauthCredsPath),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    result.oauthToken = json["access_token"] as? String
                    result.oauthRefreshToken = json["refresh_token"] as? String
                }

                // 3. Read Google account email
                if let data = try? Data(contentsOf: accountsPath),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let active = json["active"] as? String, !active.isEmpty {
                        result.account = active
                    } else if let old = json["old"] as? [String], let first = old.first, !first.isEmpty {
                        result.account = first
                    }
                }

                return result
    }

    /// Parses ISO-8601 strings (with or without fractional seconds) or epoch seconds into a Date.
    private static func parseServerDate(_ any: Any?) -> Date? {
        if let s = any as? String {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = fractional.date(from: s) { return d }
            let plain = ISO8601DateFormatter()
            return plain.date(from: s)
        }
        if let n = any as? NSNumber {
            return Date(timeIntervalSince1970: n.doubleValue)
        }
        return nil
    }

    /// Refresh Google OAuth access token using refresh_token.
    /// Tries every discovered OAuth client pair until one is accepted (the binaries contain
    /// more than one client); on success the pair is moved to the front, persisted to the
    /// keychain, and the token is cached in memory for its lifetime (~1h).
    public func refreshGoogleAccessToken(refreshToken: String) async -> TokenRefreshOutcome {
        guard let tokenUrl = URL(string: "https://oauth2.googleapis.com/token") else { return .unreachable }

        guard !Task.isCancelled else { return .cancelled }
        if let last = lastTokenRefreshFailure,
           last.credential == refreshToken, refreshNow < last.retryAt {
            Log.provider.info("gemini token 刷新处于冷却期，跳过本轮并保留原始原因")
            return .cooldown(reason: Self.failureStage(last.outcome), retryAt: last.retryAt)
        }

        let discovered: [(id: String, secret: String)]
        if let environment = tokenRefreshEnvironment {
            discovered = await environment.candidates()
        } else {
            discovered = await getAntigravityClientCandidates()
        }
        guard !Task.isCancelled else { return .cancelled }
        let candidates = discovered.prefix(Self.tokenClientCandidateLimit)
        if candidates.isEmpty { return .noCandidates }

        // 整个候选循环的硬预算：任何一个候选慢下来都不能让整轮刷新失控。
        let deadline = refreshNow.addingTimeInterval(Self.tokenRefreshBudget)
        var sawInvalidGrant = false
        var sawClientRejection = false
        var sawTransportError = false

        for client in candidates {
            guard !Task.isCancelled else { return .cancelled }
            if refreshNow >= deadline {
                Log.provider.error("gemini token 刷新超出 \(Self.tokenRefreshBudget, format: .fixed(precision: 0))s 预算，放弃剩余候选")
                break
            }

            var request = URLRequest(url: tokenUrl)
            request.httpMethod = "POST"
            request.timeoutInterval = Self.tokenRequestTimeout
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

            let params = [
                "client_id": client.id,
                "client_secret": client.secret,
                "grant_type": "refresh_token",
                "refresh_token": refreshToken
            ]

            request.httpBody = Self.formBody(params)

            do {
                let (data, response): (Data, URLResponse)
                if let environment = tokenRefreshEnvironment {
                    (data, response) = try await environment.send(request)
                } else {
                    (data, response) = try await HTTPClient.data(for: request)
                }
                guard !Task.isCancelled else { return .cancelled }
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let newAccessToken = json["access_token"] as? String {
                    let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
                    // Cache the working pair first so later refreshes skip the trial-and-error.
                    antigravityClientCandidates?.removeAll { $0.id == client.id && $0.secret == client.secret }
                    antigravityClientCandidates?.insert(client, at: 0)
                    if tokenRefreshEnvironment == nil { await persistWorkingClient(client) }
                    guard !Task.isCancelled else { return .cancelled }
                    cachedAccessToken = newAccessToken
                    cachedAccessTokenExpiry = Date().addingTimeInterval(max(60, expiresIn - 120))
                    lastTokenRefreshFailure = nil
                    // 不再写回 ~/.gemini/jetski-standalone-oauth-token：那是 Antigravity 的文件，
                    // 非原子写会在它并发写入时留下截断 JSON、还会把 0600 改成 umask 默认权限
                    // （与 ARCH 5.1 对 ~/.bailian/config.json「只读不写回」是同一条规矩）。
                    // 内存缓存 cachedAccessToken 已经覆盖了「下次刷新不用重签」的需求。
                    return .success(accessToken: newAccessToken, expiresIn: expiresIn)
                }
                // 非 200：解析错误体区分「凭证死了」「配对错了」「网络不通」。
                // invalid_grant 是 refresh_token 级的判决（已被轮换/吊销），换候选也救不回来，
                // 但仍让循环跑完——万一有别的 client 真的认它；invalid_client /
                // unauthorized_client 只是当前配对不对，直接试下一个。
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let code = json["error"] as? String {
                    if code == "invalid_grant" { sawInvalidGrant = true }
                    if code == "invalid_client" || code == "unauthorized_client" { sawClientRejection = true }
                    Log.provider.error("gemini token 刷新候选被拒 code=\(code, privacy: .public) status=\(http.statusCode, privacy: .public)")
                }
            } catch {
                if Self.isCancellation(error) {
                    return .cancelled
                }
                sawTransportError = true
                continue
            }
        }
        guard !Task.isCancelled else { return .cancelled }
        let outcome: TokenRefreshOutcome
        if sawInvalidGrant {
            Log.provider.error("gemini token 刷新失败：refresh_token 已被判 invalid_grant（被轮换或吊销）")
            outcome = .invalidGrant
        } else if sawClientRejection && !sawTransportError {
            Log.provider.error("gemini token 刷新失败：全部候选的 id/secret 配不上（Antigravity 组件更新过）")
            outcome = .clientMismatch
        } else {
            Log.provider.error("gemini token 刷新失败：所有候选都没能换到 access token")
            outcome = .unreachable
        }
        lastTokenRefreshFailure = RefreshFailure(
            credential: refreshToken, outcome: outcome,
            retryAt: refreshNow.addingTimeInterval(Self.tokenRefreshCooldown)
        )
        return outcome
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private static func failureStage(_ outcome: TokenRefreshOutcome) -> CredentialStage {
        switch outcome {
        case .invalidGrant: return .refreshTokenDead
        case .clientMismatch: return .clientMismatch
        default: return .tokenRefreshUnreachable
        }
    }

    /// 首次失败与冷却命中走同一错误映射；只有临时故障安排自动重试。
    func credentialError(for outcome: TokenRefreshOutcome, ownLogin: Bool = false) -> CredentialError {
        let stage: CredentialStage
        let retryAt: Date?
        if case .cooldown(let reason, let deadline) = outcome {
            stage = reason
            retryAt = reason == .tokenRefreshUnreachable ? deadline : nil
        } else {
            stage = Self.failureStage(outcome)
            retryAt = stage == .tokenRefreshUnreachable ? lastTokenRefreshFailure?.retryAt : nil
        }
        return CredentialError(ownLogin && stage == .refreshTokenDead ? .ownLoginRevoked : stage, retryAt: retryAt)
    }

    // MARK: - 本地 Antigravity LanguageServer 探测（快速通道，含 Gemini 4 Argon 独立额度）

    private static let localLanguageServerSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 3.0
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config, delegate: LocalhostTrustDelegate.shared, delegateQueue: nil)
    }()

    /// 上一轮命中的本地服务。第 2 轮起先试它，省掉进程扫描。
    /// 带着令牌来源与 lsVersion：走缓存的轮次也要能在命中日志里报出「令牌来源=…」。
    /// internal 而非 private：单测要能造出它，验证「缓存探针超时后不再对同一端点重试」的判定。
    struct CachedLocalServer: Sendable {
        var port: Int
        var csrfToken: String
        var source: LocalTokenSource
        var lsVersion: String?
        var useHTTPS: Bool = true
    }

    /// CSRF token 的来源。前两个与进程绑定，发现文件靠 pid 匹配（pid 可能被复用），排在最后。
    enum LocalTokenSource: String, Sendable {
        case argv
        case environment
        case hubDiscovery
    }

    private static var cachedLocalServerEndpoint: CachedLocalServer?

    /// 缓存探针刚因超时落空时，扫描阶段要不要跳过这对 (端口, 令牌)：一对都相同才算「刚才已经问过的那个端点」。
    /// 进程重启后端口或令牌必然换了，新端点照常查询。timedOutCached 为 nil（没超时，或没走过缓存探针）一律不跳过。
    static func isJustTimedOutEndpoint(_ timedOutCached: CachedLocalServer?, port: Int, csrfToken: String) -> Bool {
        guard let timedOutCached else { return false }
        return timedOutCached.port == port && timedOutCached.csrfToken == csrfToken
    }

    struct LocalLanguageServerCandidate: Sendable {
        let pid: pid_t
        let csrfToken: String
        let ports: [Int]
        var tokenSource: LocalTokenSource = .argv
        var lsVersion: String? = nil
        /// 明确已知的协议：来自 hub 发现文件时为 true（httpsPort）或 false（仅 httpPort）；
        /// 来自 lsof 时为 nil（先试 HTTPS，TLS 握手失败再退 HTTP）。
        var preferredUseHTTPS: Bool? = nil
    }

    /// 一次进程扫描的结果。`cloudCodeEndpoint` 只要看到启动参数就带上，与探针能否查通无关——
    /// 查不通时远程链路仍然要跟着官方客户端的端点走。
    struct LocalLanguageServerScan: Sendable {
        var candidates: [LocalLanguageServerCandidate] = []
        var cloudCodeEndpoint: String?
        /// 进程表里到底有没有 language_server：未命中日志据此区分「无进程」与「有进程但取不到令牌」
        var sawLanguageServer = false
        /// 进程表读不到（ps 没有输出）：未命中日志报「进程扫描失败」而不是「无进程」
        var processListUnavailable = false
        /// 逐进程的落空原因（取不到令牌 / 没有监听端口），只进未命中日志
        var skipReasons: [String] = []
    }

    /// hub 发现文件（~/.gemini/antigravity/daemon/hub_*.json）的一条记录。
    /// 2.38.0 等旧版提供有效 httpsPort；2.42.0 起 httpsPort 为 0、仅提供明文 httpPort。
    struct HubDiscoveryEntry: Sendable, Equatable {
        var pid: pid_t
        var httpsPort: Int
        var httpPort: Int?
        var lsVersion: String?
        var csrfToken: String?
        var modifiedAt: Date

        /// 首选可用端点：有有效 httpsPort 时优先走 https，否则回退到有效 httpPort。
        var preferredEndpoint: (port: Int, useHTTPS: Bool)? {
            if (1...65535).contains(httpsPort) { return (httpsPort, true) }
            if let httpPort, (1...65535).contains(httpPort) { return (httpPort, false) }
            return nil
        }
    }

    /// 本地通道一次命中的结果。warnings 是该打成 WARN 的行（本地响应的判据自检），由 fetchQuota 落日志；
    /// tokenSource 与 lsVersion 只进日志，不参与任何决策。
    struct LocalChannelResult {
        var fiveHour: TokenWindow?
        var weekly: TokenWindow?
        var scopedWeekly: TokenWindow?
        var warnings: [String] = []
        var tokenSource: LocalTokenSource = .argv
        var lsVersion: String? = nil
        var fromCache = false
        var usedHTTPS = true
    }

    /// 新版 language_server 不再从 argv 读 CSRF token（argv 对所有用户可见），改读环境变量；
    /// 旧版仍是 `--csrf_token`。2.38.0 起两个地方都没有，令牌只写进 hub 发现文件。
    /// 三种来源都要认，否则 IDE 一升级快速通道就静默失效。
    static let languageServerCsrfEnvironmentKey = "ANTIGRAVITY_SERVER_CSRF_TOKEN"

    /// hub 发现文件所在目录：~/.gemini/antigravity/daemon
    static var hubDiscoveryDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
    }

    /// os.Logger 对非字面量插值默认打 <private>。这里的诊断行只含主机名、分组名、桶名、端口、耗时与
    /// 异常类型名，统一按 public 记，否则 log show 回溯时全是脱敏占位。
    private static func logProviderInfo(_ message: String) {
        Log.provider.info("\(message, privacy: .public)")
    }

    private static func logProviderWarning(_ message: String) {
        Log.provider.warning("\(message, privacy: .public)")
    }

    private static func elapsedMilliseconds(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    static func describeTokenSource(_ source: LocalTokenSource) -> String {
        switch source {
        case .argv: return "argv"
        case .environment: return "环境变量"
        case .hubDiscovery: return "hub 发现文件"
        }
    }

    // lsVersion 只进日志（「令牌来源=hub 发现文件，lsVersion=2.38.0」），不参与任何决策
    private static func describeLsVersion(_ lsVersion: String?) -> String {
        guard let lsVersion else { return "" }
        return "，lsVersion=\(lsVersion)"
    }

    /// 探测本地正在运行的 Antigravity LanguageServer（Connect-RPC 端口）。
    /// 当用户在 Antigravity IDE 中使用时，IDE 启动的 language_server 进程直接提供包含「Gemini 4 Argon」在内的全量实时额度。
    /// 每轮留一行日志：命中带端口与令牌来源，未命中带原因。
    func fetchLocalAntigravityQuota() async -> LocalChannelResult? {
        let started = Date()
        // 0. 若有缓存的可用探针，先尝试一次极速请求（通常 <10ms）
        var timedOutCached: CachedLocalServer?
        if let cached = Self.cachedLocalServerEndpoint {
            let (cachedQuery, _, cachedTimedOut) = await tryQueryLanguageServerQuota(
                port: cached.port, csrfToken: cached.csrfToken, useHTTPS: cached.useHTTPS, allowHTTPFallback: false)
            if var result = cachedQuery {
                let cachedSource = Self.describeTokenSource(cached.source)
                let cachedLsVersion = Self.describeLsVersion(cached.lsVersion)
                let cachedElapsed = Self.elapsedMilliseconds(since: started)
                let scheme = cached.useHTTPS ? "https" : "http"
                Self.logProviderInfo("provider=gemini 本地通道命中：port=\(cached.port)（\(scheme)），令牌来源=\(cachedSource)\(cachedLsVersion)，周窗缺失=\(Self.yesNo(result.weekly == nil))（沿用缓存，\(cachedElapsed)ms）")
                result.tokenSource = cached.source
                result.lsVersion = cached.lsVersion
                return result
            }
            // 落空且出现过超时（强制刷新 2 秒、读缓存再 2 秒，最坏已耗 4 秒）：记下它，扫描阶段不再对
            // 同一对端口与令牌问第二遍——同样的请求再发一次只是把等待时间翻倍。
            // 快速失败（非 2xx、连接被拒）不在此列：重试只要几毫秒，还可能赶上服务刚起来的那一下。
            if cachedTimedOut { timedOutCached = cached }
            Self.cachedLocalServerEndpoint = nil
        }

        // 1. 扫描本地 language_server 进程、令牌来源（argv / 环境变量 / hub 发现文件）与端口
        let scan = await findLocalLanguageServers()
        if let endpoint = scan.cloudCodeEndpoint { noteOfficialCloudCodeEndpoint(endpoint) }
        guard !scan.candidates.isEmpty else {
            let elapsed = Self.elapsedMilliseconds(since: started)
            if scan.processListUnavailable {
                // ps 没有输出：是工具失败，不是真的没有进程
                Self.logProviderInfo("provider=gemini 本地通道未命中：进程扫描失败（ps 没有输出）（\(elapsed)ms）")
            } else if scan.sawLanguageServer {
                let joined = scan.skipReasons.joined(separator: "；")
                let reason = joined.isEmpty ? "取不到令牌或监听端口" : joined
                Self.logProviderInfo("provider=gemini 本地通道未命中：\(reason)（\(elapsed)ms）")
            } else {
                Self.logProviderInfo("provider=gemini 本地通道未命中：无 language_server 进程（\(elapsed)ms）")
            }
            return nil
        }

        var reasons: [String] = []
        for server in scan.candidates {
            for port in server.ports {
                // 缓存探针刚因超时落空的同一端点：本轮不再问第二遍
                if Self.isJustTimedOutEndpoint(timedOutCached, port: port, csrfToken: server.csrfToken) {
                    reasons.append("pid \(server.pid) port \(port) 缓存探针已超时，本轮不再重试")
                    continue
                }
                let useHTTPS = server.preferredUseHTTPS ?? true
                let allowHTTPFallback = server.preferredUseHTTPS == nil
                let (query, missReason, _) = await tryQueryLanguageServerQuota(
                    port: port, csrfToken: server.csrfToken, useHTTPS: useHTTPS, allowHTTPFallback: allowHTTPFallback)
                if var result = query {
                    Self.cachedLocalServerEndpoint = CachedLocalServer(
                        port: port, csrfToken: server.csrfToken, source: server.tokenSource, lsVersion: server.lsVersion, useHTTPS: result.usedHTTPS)
                    let source = Self.describeTokenSource(server.tokenSource)
                    let lsVersion = Self.describeLsVersion(server.lsVersion)
                    let elapsed = Self.elapsedMilliseconds(since: started)
                    let scheme = result.usedHTTPS ? "https" : "http"
                    Self.logProviderInfo("provider=gemini 本地通道命中：port=\(port)（\(scheme)），令牌来源=\(source)\(lsVersion)，周窗缺失=\(Self.yesNo(result.weekly == nil))（\(elapsed)ms）")
                    result.tokenSource = server.tokenSource
                    result.lsVersion = server.lsVersion
                    return result
                }
                    reasons.append("pid \(server.pid) port \(port) \(missReason)")
            }
        }
        let joinedReasons = reasons.joined(separator: "；")
        let elapsed = Self.elapsedMilliseconds(since: started)
        Self.logProviderInfo("provider=gemini 本地通道未命中：\(joinedReasons)（\(elapsed)ms）")
        return nil
    }

    /// 向本地 language_server 查一次额度的生产包装：接上真实的 URLSession（自签证书、2 秒超时）。
    /// 返回 (结果, 未命中时的原因, 这次查询里是否出现过超时)，与 Windows 端 TryQueryLocalLanguageServerAsync 同形。
    private func tryQueryLanguageServerQuota(
        port: Int,
        csrfToken: String,
        useHTTPS: Bool = true,
        allowHTTPFallback: Bool = false
    ) async -> (result: LocalChannelResult?, missReason: String, timedOut: Bool) {
        let session = Self.localLanguageServerSession
        let query = await Self.queryLanguageServerQuotaWithOutcome(
            port: port, csrfToken: csrfToken, useHTTPS: useHTTPS, allowHTTPFallback: allowHTTPFallback
        ) { request in
            return try await session.data(for: request)
        }
        if let result = query.result {
            Log.provider.info("provider=gemini 成功通过本地 Antigravity LanguageServer (port \(port)) 获取最新额度，含 Argon=\(result.scopedWeekly != nil, privacy: .public)")
            if result.fromCache {
                Self.logProviderInfo("provider=gemini 本地通道：port=\(port) 强制刷新超时，改读 language_server 的缓存后命中")
            }
        }
        return query
    }

    static func localQuotaRequest(port: Int, csrfToken: String, forceRefresh: Bool, useHTTPS: Bool = true) -> URLRequest? {
        let scheme = useHTTPS ? "https" : "http"
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(csrfToken, forHTTPHeaderField: "x-codeium-csrf-token")
        req.httpBody = Data("{\"force_refresh\": \(forceRefresh)}".utf8)
        req.timeoutInterval = 2.0
        return req
    }

    /// 本地端口收到 HTTPS 握手失败（如 2.42.0 只开明文 HTTP 端口，TLS 握手报 URLError -1200）时允许回退 HTTP。
    /// 超时、连接被拒、取消都不回退。
    static func shouldFallbackToHTTP(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .secureConnectionFailed, .networkConnectionLost, .cannotParseResponse:
            return true
        default:
            return false
        }
    }

    /// 向本地 language_server 查一次额度：先发 force_refresh: true；仅当这一下超时时，改发
    /// force_refresh: false 读它自己的缓存——强制刷新要向 Google 现取，偶尔超过 2 秒，
    /// 这时退到远程链路反而更慢、更不全。其它失败（非 2xx、连接失败、调用方取消）不重试。
    /// 响应与远程链路过同一个解析器，也跑同一个判据自检：判据说有周额度而解析不出，随结果带一行 WARN。
    /// - Parameter send: 发请求、返回响应；超时抛 URLError(.timedOut)
    static func queryLanguageServerQuota(
        port: Int,
        csrfToken: String,
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> LocalChannelResult? {
        let query = await queryLanguageServerQuotaWithReason(port: port, csrfToken: csrfToken, send: send)
        return query.result
    }

    /// 旧签名的薄包装：既有用例按 (result, missReason) 两元组解构。生产包装与新的用例走 queryLanguageServerQuotaWithOutcome。
    static func queryLanguageServerQuotaWithReason(
        port: Int,
        csrfToken: String,
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> (result: LocalChannelResult?, missReason: String) {
        let query = await queryLanguageServerQuotaWithOutcome(port: port, csrfToken: csrfToken, send: send)
        return (query.result, query.missReason)
    }

    /// 同 queryLanguageServerQuota，并带上未命中原因（只进日志）：查询无窗口 / 查询非 2xx / 查询超时 / 连接失败 / 调用已取消……
    /// 原因取自最后一次请求，读缓存那一下的结果覆盖前一下的。
    /// timedOut：这次查询里是否出现过超时（URLError(.timedOut)，而调用方没有取消）。读缓存命中时它也为真，
    /// 但那时 result 非空；只在未命中时有意义——调用方据此决定扫描阶段还要不要对同一端点再问一遍。
    static func queryLanguageServerQuotaWithOutcome(
        port: Int,
        csrfToken: String,
        useHTTPS: Bool = true,
        allowHTTPFallback: Bool = false,
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> (result: LocalChannelResult?, missReason: String, timedOut: Bool) {
        guard !csrfToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, "令牌为空白", false)
        }

        func fetch(forceRefresh: Bool, https: Bool) async throws -> (Data, URLResponse) {
            guard let request = Self.localQuotaRequest(port: port, csrfToken: csrfToken, forceRefresh: forceRefresh, useHTTPS: https) else {
                throw URLError(.badURL)
            }
            return try await send(request)
        }

        func fetchWithCacheFallback(https: Bool) async -> (response: (Data, URLResponse)?, missReason: String, fromCache: Bool, timedOut: Bool, rawError: Error?) {
            do {
                let resp = try await fetch(forceRefresh: true, https: https)
                return (resp, "", false, false, nil)
            } catch {
                // 只有「超时」才值得改读缓存；调用方取消、连接失败都直接算未命中
                guard (error as? URLError)?.code == .timedOut else {
                    return (nil, describeLocalQueryFailure(error), false, false, error)
                }
                do {
                    let resp = try await fetch(forceRefresh: false, https: https)
                    return (resp, "", true, true, nil)
                } catch {
                    return (nil, "查询超时，读缓存也失败", false, true, error)
                }
            }
        }

        var activeHTTPS = useHTTPS
        var attempt = await fetchWithCacheFallback(https: activeHTTPS)
        if attempt.response == nil, activeHTTPS, allowHTTPFallback,
           let rawError = attempt.rawError, Self.shouldFallbackToHTTP(rawError) {
            activeHTTPS = false
            attempt = await fetchWithCacheFallback(https: false)
        }
        guard let response = attempt.response else {
            return (nil, attempt.missReason, attempt.timedOut)
        }
        let fromCache = attempt.fromCache
        let timedOut = attempt.timedOut

        let (data, urlResponse) = response
        guard let http = urlResponse as? HTTPURLResponse else {
            return (nil, "响应不是 HTTP", timedOut)
        }
        guard (200..<300).contains(http.statusCode) else {
            return (nil, "查询非 2xx（HTTP \(http.statusCode)）", timedOut)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, "响应不是 JSON", timedOut)
        }
        let (fiveHour, weekly, scopedWeekly) = Self.parseGeminiGroupWindows(json)
        guard fiveHour != nil || weekly != nil || scopedWeekly != nil else {
            return (nil, "查询无窗口", timedOut)
        }

        var result = LocalChannelResult()
        result.fiveHour = fiveHour
        result.weekly = weekly
        result.scopedWeekly = scopedWeekly
        result.fromCache = fromCache
        result.usedHTTPS = activeHTTPS
        if weekly == nil, Self.looksLikeGeminiWeeklyPresent(json) {
            result.warnings.append("gemini 本地 language_server（port=\(port)）的响应含周额度特征，但采纳的组里解析不出周桶（桶字段名可能已变，或周桶在别的组里）：groups=[\(Self.describeSummaryGroups(json))]")
        }
        return (result, "", timedOut)
    }

    /// 本地查询失败时未命中日志里的一句话。取消与超时各有各的说法，其余按异常类型记。
    private static func describeLocalQueryFailure(_ error: Error) -> String {
        if error is CancellationError { return "调用已取消" }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return "调用已取消" }
            if urlError.code == .timedOut { return "查询超时" }
            return "连接失败（URLError \(urlError.errorCode)）"
        }
        return "查询失败（\(String(describing: type(of: error)))）"
    }

    private func findLocalLanguageServers() async -> LocalLanguageServerScan {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.scanLocalLanguageServers(
                    processList: Self.runSystemTool("/bin/ps", ["-ww", "-A", "-o", "pid,command"]),
                    // ps eww 只对本人进程显示环境变量。输出里还有该进程的其它环境变量，
                    // 只取要的那一个，用完即弃，绝不落日志。
                    environment: { Self.runSystemTool("/bin/ps", ["eww", "-o", "command=", "-p", "\($0)"]) },
                    listeningPorts: Self.listeningPorts,
                    // 在后台队列里顺带读 hub 发现文件；目录不存在就当没有
                    hubEntries: Self.loadHubDiscoveryEntries(dir: Self.hubDiscoveryDirectory),
                    // 可执行文件路径单取一份：命令行里路径含空格时首个 token 会被截断
                    executableList: Self.runSystemTool("/bin/ps", ["-ww", "-A", "-o", "pid,comm"])
                ))
            }
        }
    }

    /// 纯扫描逻辑：从 `ps -A -o pid,command` 的输出里挑出 language_server 进程，
    /// 取 CSRF token（argv、环境变量或 hub 发现文件）与额度端点（`--cloud_code_endpoint`）。
    /// 输入全部注入，单测用 fixture 喂，不依赖本机装没装 Antigravity。
    ///
    /// 令牌来源的优先级：argv > 环境变量 > hub 发现文件。前两个与进程绑定，发现文件靠 pid 匹配
    /// （pid 会被别的进程复用），所以排最后；旧版本客户端的行为不变。
    /// 有效性一律按非空白判定，环境变量读到空串不能挡住发现文件。
    static func scanLocalLanguageServers(
        processList: String?,
        environment: (pid_t) -> String?,
        listeningPorts: (pid_t) -> [Int],
        hubEntries: [HubDiscoveryEntry] = [],
        executableList: String? = nil
    ) -> LocalLanguageServerScan {
        var scan = LocalLanguageServerScan()
        guard let processList else {
            // ps 没有输出：记下来，未命中日志据此报「进程扫描失败」而不是「无进程」
            scan.processListUnavailable = true
            return scan
        }
        // 先扫一遍全表，按可执行文件名取「存活且真是 language_server」的严格集合（候选扫描的宽匹配不动）。
        // executableList 是 `ps -o pid,comm` 的输出，只有可执行文件路径、不含参数，路径里有空格也认得
        let liveLanguageServerPids = languageServerPIDs(in: processList, executableList: executableList)
        scan.sawLanguageServer = !liveLanguageServerPids.isEmpty
        for line in processList.components(separatedBy: .newlines) {
            guard line.contains("language_server") else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let pidStr = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first,
                  let pid = Int32(pidStr) else { continue }

            if scan.cloudCodeEndpoint == nil, let endpoint = commandFlag(line, name: "--cloud_code_endpoint") {
                scan.cloudCodeEndpoint = endpoint
            }

            // argv 令牌同样按非空白判定：纯空白的值视同缺失，继续试下一来源（与 Windows 同口径）
            let argvToken = commandFlag(line, name: "--csrf_token").flatMap { token in
                token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : token
            }
            var environmentToken: String?
            if argvToken == nil {
                environmentToken = environment(pid).flatMap { environmentValue($0, key: languageServerCsrfEnvironmentKey) }
            }
            // 环境变量也按非空白判定（与 Windows 的 IsNullOrWhiteSpace 同口径）：空白串不能挡住发现文件
            let environmentMissing = (environmentToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hub = (argvToken == nil && environmentMissing)
                ? selectHubDiscoveryEntry(hubEntries, pid: pid, isLiveLanguageServer: { liveLanguageServerPids.contains($0) })
                : nil
            guard let csrfToken = argvToken ?? (environmentMissing ? nil : environmentToken) ?? hub?.csrfToken,
                  !csrfToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                scan.skipReasons.append("pid \(pid) 取不到令牌")
                continue
            }
            let fromHub = argvToken == nil && environmentMissing && hub != nil

            // 令牌来自发现文件：直接用首选端口与协议，不调 listeningPorts（省掉 lsof）
            let ports: [Int]
            let preferredUseHTTPS: Bool?
            if fromHub, let hub, let endpoint = hub.preferredEndpoint {
                ports = [endpoint.port]
                preferredUseHTTPS = endpoint.useHTTPS
            } else {
                ports = listeningPorts(pid)
                preferredUseHTTPS = nil
            }
            guard !ports.isEmpty else {
                scan.skipReasons.append("pid \(pid) 没有监听端口")
                continue
            }

            let tokenSource: LocalTokenSource
            if argvToken != nil {
                tokenSource = .argv
            } else if fromHub {
                tokenSource = .hubDiscovery
            } else {
                tokenSource = .environment
            }
            scan.candidates.append(LocalLanguageServerCandidate(
                pid: pid,
                csrfToken: csrfToken,
                ports: ports,
                tokenSource: tokenSource,
                lsVersion: fromHub ? hub?.lsVersion : nil,
                preferredUseHTTPS: preferredUseHTTPS
            ))
        }
        return scan
    }

    /// 存活且可执行文件名是 language_server 的 pid 集合。命令里只是提到 language_server 的进程
    /// （`tail … language_server.log`、grep）不算；旧版二进制名 language_server_macos 算在内。
    ///
    /// 两个来源取并集，哪一份读不到或格式变了都还有另一份兜底：
    /// - `processList`（`ps -o pid,command`）：取每行首个 token 的 basename。它在路径含空格时会截断，
    ///   但不会误报——首个 token 的 basename 得以 language_server 开头；
    /// - `executableList`（`ps -o pid,comm`）：整行只剩可执行文件路径，路径含空格也认得。
    static func languageServerPIDs(in processList: String, executableList: String? = nil) -> Set<pid_t> {
        var pids: Set<pid_t> = []
        for line in processList.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = Int32(parts[0]),
                  let executable = parts[1].split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first else { continue }
            if URL(fileURLWithPath: String(executable)).lastPathComponent.hasPrefix("language_server") {
                pids.insert(pid)
            }
        }
        if let executableList {
            for line in executableList.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2, let pid = Int32(parts[0]) else { continue }
                if URL(fileURLWithPath: String(parts[1])).lastPathComponent.hasPrefix("language_server") {
                    pids.insert(pid)
                }
            }
        }
        return pids
    }

    /// 解析一份 hub 发现文件。pid 为正、csrfToken 非空白，且 httpsPort / httpPort 至少一个在 1～65535
    /// （出现但越界或非整数则整份作废）；2.42.0 起 httpsPort 为 0、仅提供 httpPort。
    static func parseHubDiscoveryJSON(_ json: String, modifiedAt: Date) -> HubDiscoveryEntry? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = jsonInt(object["pid"]), pid > 0, let pidValue = pid_t(exactly: pid),
              let csrfToken = object["csrfToken"] as? String,
              !csrfToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let httpsPort: Int
        if let rawHttps = object["httpsPort"], !(rawHttps is NSNull) {
            guard let parsed = jsonInt(rawHttps), (0...65535).contains(parsed) else { return nil }
            httpsPort = parsed
        } else {
            httpsPort = 0
        }

        let httpPort: Int?
        if let rawHttp = object["httpPort"], !(rawHttp is NSNull) {
            guard let parsed = jsonInt(rawHttp), (0...65535).contains(parsed) else { return nil }
            httpPort = parsed
        } else {
            httpPort = nil
        }

        let entry = HubDiscoveryEntry(
            pid: pidValue,
            httpsPort: httpsPort,
            httpPort: httpPort,
            lsVersion: object["lsVersion"] as? String,
            csrfToken: csrfToken,
            modifiedAt: modifiedAt
        )
        return entry.preferredEndpoint != nil ? entry : nil
    }

    /// JSON 数值 → Int：整数才算；布尔在 Swift 里也能 cast 成 NSNumber，要排掉。
    private static func jsonInt(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number.doubleValue)
    }

    /// 读 dir 下全部 hub_*.json。单个文件损坏或读不了就跳过；目录不存在返回空。
    static func loadHubDiscoveryEntries(dir: URL) -> [HubDiscoveryEntry] {
        let modificationKey = Set([URLResourceKey.contentModificationDateKey])
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(modificationKey)) else { return [] }
        var entries: [HubDiscoveryEntry] = []
        for file in files where file.lastPathComponent.hasPrefix("hub_") && file.pathExtension == "json" {
            // 被占用、刚被删掉、读到一半：跳过这一份
            guard let data = try? Data(contentsOf: file),
                  let json = String(data: data, encoding: .utf8),
                  let modified = try? file.resourceValues(forKeys: modificationKey).contentModificationDate,
                  let entry = parseHubDiscoveryJSON(json, modifiedAt: modified) else { continue }
            entries.append(entry)
        }
        return entries
    }

    /// 从发现记录里挑出可用于 pid 的那一条。isLiveLanguageServer 给出「当前存活且进程名是 language_server」的 pid 集合：
    /// 发现文件靠 pid 匹配，而 pid 会被别的进程复用，所以 pid 不在那个集合里就不选。
    /// 同一个 pid 有多份文件时取修改时间最新的。
    static func selectHubDiscoveryEntry(
        _ entries: [HubDiscoveryEntry],
        pid: pid_t,
        isLiveLanguageServer: (pid_t) -> Bool
    ) -> HubDiscoveryEntry? {
        guard isLiveLanguageServer(pid) else { return nil }
        return entries
            .filter { entry in
                entry.pid == pid
                    && entry.preferredEndpoint != nil
                    && !(entry.csrfToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .max { $0.modifiedAt < $1.modifiedAt }
    }

    /// `--flag value` 与 `--flag=value` 两种写法都认；`--flag_xxx` 这类更长的参数名不算命中。
    static func commandFlag(_ line: String, name: String) -> String? {
        var searchRange = line.startIndex..<line.endIndex
        while let range = line.range(of: name, range: searchRange) {
            var after = line[range.upperBound...]
            if after.first == "=" {
                after = after.dropFirst()
            } else if let next = after.first, next != " " {
                searchRange = range.upperBound..<line.endIndex
                continue
            }
            return after.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init)
        }
        return nil
    }

    /// `ps eww` 把环境变量以 `KEY=VALUE` 追加在命令行后面，取指定的一项。
    static func environmentValue(_ psOutput: String, key: String) -> String? {
        var searchRange = psOutput.startIndex..<psOutput.endIndex
        while let range = psOutput.range(of: key + "=", range: searchRange) {
            // 必须是一项的开头，不能是别的值里恰好包含的片段
            let startsEntry = range.lowerBound == psOutput.startIndex
                || psOutput[psOutput.index(before: range.lowerBound)].isWhitespace
            let after = psOutput[range.upperBound...]
            // 值为空（KEY= 后面直接是空白或行尾）时不能把下一个变量当成值：
            // 下面带 omittingEmptySubsequences 的切分会跳过前导空白，所以先看第一个字符
            let startsWithValue = after.first.map { !$0.isWhitespace } ?? false
            if startsEntry, startsWithValue,
               let value = after.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace }).first,
               !value.isEmpty {
                return String(value)
            }
            searchRange = range.upperBound..<psOutput.endIndex
        }
        return nil
    }

    /// 跑一个系统工具取标准输出；启动失败返回 nil，标准错误一律丢弃。
    private static func runSystemTool(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    /// 该进程正在监听的 TCP 端口（lsof -n -P：不解析主机名与服务名）。
    private static func listeningPorts(pid: pid_t) -> [Int] {
        guard let lsofOutput = runSystemTool("/usr/sbin/lsof", ["-a", "-p", "\(pid)", "-i", "-sTCP:LISTEN", "-n", "-P"]) else { return [] }
        var ports: [Int] = []
        for line in lsofOutput.components(separatedBy: .newlines) {
            guard line.contains("LISTEN"),
                  let colonIdx = line.range(of: ":", options: .backwards) else { continue }
            let afterColon = line[colonIdx.upperBound...]
            guard let endIdx = afterColon.range(of: " ") else { continue }
            let portStr = String(afterColon[..<endIdx.lowerBound]).trimmingCharacters(in: .whitespaces)
            if let port = Int(portStr), !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    /// 远程链路优先命中的额度端点：本地 language_server 启动参数里的 --cloud_code_endpoint。
    /// 落盘是为了 IDE 没开的那几轮（含重启后）也跟着官方客户端走。
    private(set) var preferredCloudCodeEndpoint: String? = UserDefaults.standard.string(forKey: preferredCloudCodeEndpointKey)

    /// 额度请求的端点顺序：官方客户端在用的那个排第一，其余按默认顺序跟在后面。
    /// 只在已知端点之间换位——启动参数里出现陌生主机时不跟随，access token 不会被送去别处。
    static func orderedCloudCodeEndpoints(preferred: String?, defaults: [String] = cloudCodeEndpoints) -> [String] {
        guard let preferred, let index = defaults.firstIndex(of: preferred), index != 0 else { return defaults }
        return [defaults[index]] + defaults[0..<index] + defaults[(index + 1)...]
    }

    private var orderedCloudCodeEndpoints: [String] {
        Self.orderedCloudCodeEndpoints(preferred: preferredCloudCodeEndpoint)
    }

    /// 记下官方客户端实际在用的额度端点（来自 language_server 的 --cloud_code_endpoint）。
    func noteOfficialCloudCodeEndpoint(_ rawEndpoint: String) {
        let endpoint = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.cloudCodeEndpoints.contains(endpoint), endpoint != preferredCloudCodeEndpoint else { return }
        preferredCloudCodeEndpoint = endpoint
        UserDefaults.standard.set(endpoint, forKey: Self.preferredCloudCodeEndpointKey)
        Log.provider.notice("provider=gemini 额度端点跟随本地 Antigravity 客户端：\(endpoint, privacy: .public)")
    }

    /// Fetch Gemini usage quota and window limits from the Antigravity (Google Code Assist)
    /// quota API — the same source the Antigravity IDE's usage panel displays.
    /// 返回值里带上本轮用到的 refresh_token，调用方据此把它落进自有钥匙串条目做快照。
    ///
    /// 凭证优先级：**TokenBar 自己的 Google 登录**（`geminiOwnRefreshToken`）> 外来
    /// Antigravity 钥匙串条目 > `~/.gemini` 文件 > 快照。自有登录走通时完全不碰外来
    /// 钥匙串——ACL 授权丢失、Antigravity 重登轮换 token 都与它无关，这是「一劳永逸」
    /// 的那条路；自有凭证被判 invalid_grant 时清掉并当场落到旧链路，额度尽量不失联。
    ///
    /// 返回元组末尾的 weeklyUnavailable：这一轮没拿到周额度（返回的 weekly 为 nil），不分数据来自
    /// 本地通道还是远程链路。调用方据此在卡片上提示，免得「只有 5 小时窗」的结果冒充完整结果。
    public func fetchQuota(token: String?, storedRefreshToken: String? = nil) async throws -> (fiveHour: TokenWindow?, weekly: TokenWindow?, scopedWeekly: TokenWindow?, account: String?, refreshToken: String?, weeklyUnavailable: Bool) {
        try Task.checkCancellation()

        // 优先尝试本地正在运行的 Antigravity LanguageServer：
        // 当用户打开 Antigravity IDE 时，本地服务直接持有最全且权威的实时额度（含 Gemini 4 Argon），
        // 且无需消耗网络与令牌刷新，零延迟。
        if let localQuota = await fetchLocalAntigravityQuota() {
            for line in localQuota.warnings { Self.logProviderWarning(line) }
            let local = await readLocalGeminiConfig(storedRefreshToken: storedRefreshToken)
            let account = local.account ?? (isZh ? "Antigravity 本地" : "Antigravity Local")
            return (localQuota.fiveHour, localQuota.weekly, localQuota.scopedWeekly, account, local.refreshToken ?? storedRefreshToken, localQuota.weekly == nil)
        }

        if let own = await loadOwnRefreshToken(), !own.isEmpty {
            do {
                let (outcome, account) = try await fetchQuotaWithOwnCredential(own)
                return (outcome.fiveHour, outcome.weekly, outcome.scopedWeekly, account, nil, outcome.weeklyMissing)
            } catch let error as CredentialError where error.stage == .ownLoginRevoked {
                clearOwnRefreshToken()
                // 落到下面的本地链路；若本地链路也失败，最终错误按它的阶段报
            }
        }

        let local = await readLocalGeminiConfig(storedRefreshToken: storedRefreshToken)
        try Task.checkCancellation()
        let refreshToken = local.refreshToken
        var detectedAccount = local.account

        // Resolve an access token: cached refresh result > valid local token (keychain/jetski) > explicit setting (if valid) > refreshed.
        let accessToken: String
        if let cached = cachedAccessToken, Date() < cachedAccessTokenExpiry {
            accessToken = cached
        } else if let localToken = local.token, local.expiry != nil && local.expiry! > Date().addingTimeInterval(120) {
            accessToken = localToken
        } else if let explicitToken = token, !explicitToken.isEmpty, local.expiry == nil || local.expiry! > Date().addingTimeInterval(120) {
            accessToken = explicitToken
        } else if let refreshToken {
            switch await refreshGoogleAccessToken(refreshToken: refreshToken) {
            case .success(let refreshed, _): accessToken = refreshed
            case .invalidGrant: throw CredentialError(.refreshTokenDead)
            case .cooldown(let reason, let deadline):
                throw credentialError(for: .cooldown(reason: reason, retryAt: deadline))
            case .cancelled: throw CancellationError()
            case .unreachable: throw credentialError(for: .unreachable)
            case .clientMismatch: throw CredentialError(.clientMismatch)
            case .noCandidates: throw CredentialError(.noCredentials)
            }
        } else if let stored = (token?.isEmpty == false ? token : local.token) {
            // No expiry info and no refresh token: try it, auth errors surface a clear message below.
            accessToken = stored
        } else {
            // 什么凭证都没有。此时若外来钥匙串被 ACL 拒，说明唯一活数据源被挡——
            // 指引去设置页授权；否则就是真的没配置过。
            throw CredentialError(local.keychainDenied ? .keychainACL : .noCredentials)
        }

        let remote = try await legacyQuotaWithAuthRetry(accessToken, refreshToken: refreshToken)

        if detectedAccount == nil {
            detectedAccount = await fetchUserInfo(token: accessToken)
        }

        return (remote.fiveHour, remote.weekly, remote.scopedWeekly, detectedAccount ?? (isZh ? "Google 账号" : "Google Account"), refreshToken, remote.weeklyMissing)
    }

    /// 自有登录凭证的完整路径：刷新 → 配额 → 账号，任何一环失败都按阶段抛 `CredentialError`。
    ///
    /// 返回远程链路的结果与账号显示名。它不交出 refresh_token：自有 token 已在自己的钥匙串条目里，
    /// 交出去只会覆盖掉 `geminiRefreshToken` 槽里 Antigravity 的快照。
    private func fetchQuotaWithOwnCredential(_ refreshToken: String) async throws -> (outcome: RemoteQuotaOutcome, account: String?) {
        let accessToken: String
        if let cached = cachedAccessToken, Date() < cachedAccessTokenExpiry {
            accessToken = cached
        } else {
            switch await refreshGoogleAccessToken(refreshToken: refreshToken) {
            case .success(let refreshed, _): accessToken = refreshed
            case .invalidGrant: throw CredentialError(.ownLoginRevoked)
            case .cooldown(let reason, let deadline):
                throw credentialError(for: .cooldown(reason: reason, retryAt: deadline), ownLogin: true)
            case .cancelled: throw CancellationError()
            case .unreachable: throw credentialError(for: .unreachable)
            case .clientMismatch: throw CredentialError(.clientMismatch)
            case .noCandidates: throw CredentialError(.noCredentials)
            }
        }

        do {
            let outcome = try await fetchAntigravityQuotaOutcome(accessToken: accessToken)
            if ownAccountHint == nil, let fetched = await fetchUserInfo(token: accessToken) {
                ownAccountHint = fetched
            }
            let account = ownAccountHint ?? (isZh ? "Google 账号" : "Google Account")
            return (outcome, account)
        } catch is QuotaAuthError {
            // 缓存的 token 刚好跨过过期线：强制刷新一次再试；仍被拒才判 quotaRejected。
            cachedAccessToken = nil
            cachedAccessTokenExpiry = .distantPast
            switch await refreshGoogleAccessToken(refreshToken: refreshToken) {
            case .success(let refreshed, _):
                do {
                    let outcome = try await fetchAntigravityQuotaOutcome(accessToken: refreshed)
                    if ownAccountHint == nil, let fetched = await fetchUserInfo(token: refreshed) {
                        ownAccountHint = fetched
                    }
                    let account = ownAccountHint ?? (isZh ? "Google 账号" : "Google Account")
                    return (outcome, account)
                } catch is QuotaAuthError {
                    throw CredentialError(.quotaRejected)
                }
            case .invalidGrant: throw CredentialError(.ownLoginRevoked)
            case .cooldown(let reason, let deadline):
                throw credentialError(for: .cooldown(reason: reason, retryAt: deadline), ownLogin: true)
            case .cancelled: throw CancellationError()
            case .unreachable: throw credentialError(for: .unreachable)
            case .clientMismatch: throw CredentialError(.clientMismatch)
            case .noCandidates: throw CredentialError(.noCredentials)
            }
        }
    }

    /// Fetches quota; on auth rejection refreshes the token (when possible) and retries once.
    private func legacyQuotaWithAuthRetry(_ accessToken: String, refreshToken: String?) async throws -> RemoteQuotaOutcome {
        do {
            return try await fetchAntigravityQuotaOutcome(accessToken: accessToken)
        } catch is QuotaAuthError {
            guard let refreshToken else { throw CredentialError(.quotaRejected) }
            switch await refreshGoogleAccessToken(refreshToken: refreshToken) {
            case .success(let refreshed, _):
                do {
                    return try await fetchAntigravityQuotaOutcome(accessToken: refreshed)
                } catch is QuotaAuthError {
                    throw CredentialError(.quotaRejected)
                }
            case .invalidGrant: throw CredentialError(.refreshTokenDead)
            case .cooldown(let reason, let deadline):
                throw credentialError(for: .cooldown(reason: reason, retryAt: deadline))
            case .cancelled: throw CancellationError()
            case .unreachable: throw credentialError(for: .unreachable)
            case .clientMismatch: throw CredentialError(.clientMismatch)
            case .noCandidates: throw CredentialError(.noCredentials)
            }
        }
    }

    /// 远程链路一轮的结果。weeklyMissing = 这一轮没拿到周额度（weekly 为 nil）；warnings 是告警行——
    /// 由 fetchAntigravityQuotaOutcome 按级别落日志（退化行稳态时降为 INFO，见 classifyRemoteWarning），
    /// 测试据此断言「退化必留痕」。
    /// 字段与 Windows 端 GeminiService.RemoteQuotaOutcome 一一对应。
    struct RemoteQuotaOutcome {
        var fiveHour: TokenWindow?
        var weekly: TokenWindow?
        var scopedWeekly: TokenWindow?
        var weeklyMissing: Bool
        /// 走了按模型回退
        var usedModelFallback: Bool
        /// 每端点一行，供 INFO 日志；不含账号标识
        var diagnostics: String
        var warnings: [String]
    }

    /// 退化告警行的开头；从开头到「。各端点：」之前是去重键（后面的逐端点诊断带耗时，每轮都不同，不能进键）
    static let remoteDegradationPrefix = "gemini 远程链路退化："
    static let remoteDegradationDiagnosticsSeparator = "。各端点："

    /// 上一次打成 WARN 的远程链路退化原因（remoteDegradationKey 的返回值）；nil = 上一轮没有退化。
    /// 稳态退化（Antigravity 没开时每轮都走按模型回退）只在原因变化时再打 WARN，见 classifyRemoteWarning。
    private var lastRemoteDegradation: String?

    /// 这一行是不是退化告警（而不是判据自检之类的其它告警）
    static func isRemoteDegradation(_ line: String) -> Bool {
        line.hasPrefix(remoteDegradationPrefix)
    }

    /// 退化告警的去重键：「没拿到周额度。原因=…」，不含其后的逐端点诊断。
    static func remoteDegradationKey(_ degradationLine: String) -> String {
        guard let cut = degradationLine.range(of: remoteDegradationDiagnosticsSeparator) else { return degradationLine }
        return String(degradationLine[degradationLine.startIndex..<cut.lowerBound])
    }

    /// 远程链路的一条告警该用什么级别落日志，返回 (是否 WARN, 要记住的退化原因)。
    /// 退化行按原因去重：与上一次告警的原因相同即为稳态，降为 INFO（逐端点诊断仍随每轮的 INFO 行留痕）；
    /// 原因变化才再打 WARN。不是退化的告警（判据自检）少见且指向解析器可能失效，每轮都是 WARN，也不动去重状态。
    /// 恢复（某一轮拿到了周额度）由调用方把状态清空，见 logRemoteQuotaOutcome。
    static func classifyRemoteWarning(_ line: String, lastDegradation: String?) -> (warn: Bool, remembered: String?) {
        guard isRemoteDegradation(line) else { return (warn: true, remembered: lastDegradation) }
        let key = remoteDegradationKey(line)
        if key == lastDegradation { return (warn: false, remembered: lastDegradation) }
        return (warn: true, remembered: key)
    }

    /// 旧签名的薄包装：既有用例对它做三元组解构。新的调用方与用例走 fetchAntigravityQuotaOutcome。
    func fetchAntigravityQuota(accessToken: String) async throws -> (TokenWindow?, TokenWindow?, TokenWindow?) {
        let outcome = try await fetchAntigravityQuotaOutcome(accessToken: accessToken)
        return (outcome.fiveHour, outcome.weekly, outcome.scopedWeekly)
    }

    /// Maps the "Gemini Models" group's weekly / 5-hour buckets of retrieveUserQuotaSummary to TokenWindows,
    /// alongside any "Gemini 4 Argon" scoped quota bucket.
    ///
    /// 两个配额端点不能「第一个 2xx 就用」，逐个端点解析，直到某个响应里解析出 Gemini 组；
    /// 全部没有再走按模型聚合的回退。此前 daily 排第一且首个 2xx 即返回，Gemini 组永远
    /// 匹配不上，静默退化到只产 5h 窗口的回退——这正是「只有 5 小时额度、没有每周额度」
    /// 那次线上问题的根因。
    ///
    /// **端点级原子**：首个解析出目标窗口的端点被整体采纳，缺的槽位就空着，不从后面的端点补。两套后端
    /// 各自记账，非首选端点上同名的 Gemini 桶可能恒为满额（v1.7.10 修的「永远 100%」），跨端点拼出来的
    /// 窗口会在界面上冒充完整结果。首端点一个窗口都没有（或抛了非鉴权异常）时才继续问下一个端点。
    ///
    /// 端点顺序必须是官方客户端在用的那个优先（orderedCloudCodeEndpoints）。
    func fetchAntigravityQuotaOutcome(accessToken: String) async throws -> RemoteQuotaOutcome {
        let started = Date()
        let endpoints = orderedCloudCodeEndpoints
        var diagnostics: [String] = []
        var warnings: [String] = []
        var lastError: Error?
        var sawSuccessfulSummary = false

        for base in endpoints {
            try Task.checkCancellation()
            let host = Self.hostOf(base)
            let endpointStarted = Date()
            do {
                let summary = try await postCloudCodeOnce(accessToken: accessToken, path: "/v1internal:retrieveUserQuotaSummary", base: base)
                let (fiveHour, weekly, scopedWeekly) = Self.parseGeminiGroupWindows(summary)
                // postCloudCodeOnce 反序列化失败即抛：走到这里 JSON 一定合法，才算「拿到过汇总」
                sawSuccessfulSummary = true
                let groups = Self.describeSummaryGroups(summary)
                let summaryMs = Self.elapsedMilliseconds(since: endpointStarted)
                diagnostics.append("\(host): 200 \(summaryMs)ms groups=[\(groups)] 解析=5h:\(Self.yesNo(fiveHour != nil)), weekly:\(Self.yesNo(weekly != nil)), scoped:\(Self.yesNo(scopedWeekly != nil))")
                if weekly == nil, Self.looksLikeGeminiWeeklyPresent(summary) {
                    warnings.append("gemini 端点 \(host) 的响应含周额度特征，但采纳的组里解析不出周桶（桶字段名可能已变，或周桶在别的组里）：groups=[\(groups)]")
                }

                if fiveHour != nil || weekly != nil || scopedWeekly != nil {
                    if weekly == nil {
                        // 周窗缺失指账户级的 Gemini 组周桶；按模型圈定的额度（如 Gemini 4 Argon）另计，可与缺失同时存在
                        let cause = scopedWeekly != nil
                            ? "端点 \(host) 的响应里没有账户级的周桶（按模型圈定的额度另计）"
                            : "端点 \(host) 的响应里没有可解析的周桶"
                        let soFar = diagnostics.joined(separator: "；")
                        warnings.append("\(Self.remoteDegradationPrefix)没拿到周额度。原因=\(cause)\(Self.remoteDegradationDiagnosticsSeparator)\(soFar)")
                    }
                    return logRemoteQuotaOutcome(RemoteQuotaOutcome(
                        fiveHour: fiveHour, weekly: weekly, scopedWeekly: scopedWeekly,
                        weeklyMissing: weekly == nil, usedModelFallback: false,
                        diagnostics: diagnostics.joined(separator: "；"), warnings: warnings), started: started)
                }
            } catch is QuotaAuthError {
                // 401/403 是令牌级问题，换端点无意义——抛给上层走刷新重试
                throw QuotaAuthError()
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                // 超时、连接失败、非 2xx、JSON 不合法：记下被吞掉的异常，继续下一个端点
                lastError = error
                let failedMs = Self.elapsedMilliseconds(since: endpointStarted)
                diagnostics.append("\(host): 异常 \(Self.errorTypeName(error))（已吞掉）\(failedMs)ms")
            }
        }

        guard sawSuccessfulSummary else {
            throw lastError ?? URLError(.badServerResponse)
        }

        // Older/alternative response shape: fall back to per-model quota and aggregate the gemini family.
        // 回退只产 5 小时窗，周窗恒为 nil（fetchAvailableModels 的 quotaInfo 是 5 小时口径）——必须留痕。
        let summarySoFar = diagnostics.joined(separator: "；")
        warnings.append("\(Self.remoteDegradationPrefix)没拿到周额度。原因=各端点均无 Gemini 组，进入按模型回退\(Self.remoteDegradationDiagnosticsSeparator)\(summarySoFar)")

        // 回退逐端点、首个 2xx 即用（响应形状与端点无关的接口不必逐个解析）
        var fallbackFiveHour: TokenWindow?
        var modelsFrom: String?
        for base in endpoints {
            try Task.checkCancellation()
            let host = Self.hostOf(base)
            let endpointStarted = Date()
            do {
                let models = try await postCloudCodeOnce(accessToken: accessToken, path: "/v1internal:fetchAvailableModels", base: base)
                fallbackFiveHour = Self.parseAntigravityModelsFallback(models)
                modelsFrom = host
                let modelsMs = Self.elapsedMilliseconds(since: endpointStarted)
                diagnostics.append("\(host): fetchAvailableModels 200 \(modelsMs)ms")
                break
            } catch is QuotaAuthError {
                throw QuotaAuthError()
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                lastError = error
                let failedMs = Self.elapsedMilliseconds(since: endpointStarted)
                diagnostics.append("\(host): fetchAvailableModels 异常 \(Self.errorTypeName(error))（已吞掉）\(failedMs)ms")
            }
        }
        guard modelsFrom != nil else {
            throw lastError ?? URLError(.badServerResponse)
        }
        guard let fallbackFiveHour else {
            throw NSError(domain: "GeminiService", code: 0, userInfo: [NSLocalizedDescriptionKey: isZh ? "Antigravity 额度响应中未找到 Gemini 配额数据" : "No Gemini quota data found in the Antigravity response"])
        }
        return logRemoteQuotaOutcome(RemoteQuotaOutcome(
            fiveHour: fallbackFiveHour, weekly: nil, scopedWeekly: nil,
            weeklyMissing: true, usedModelFallback: true,
            diagnostics: diagnostics.joined(separator: "；"), warnings: warnings), started: started)
    }

    /// 把结果里的告警行按级别落日志（稳态退化降为 INFO），再记一条带每端点诊断与总耗时的 INFO，然后原样返回。
    private func logRemoteQuotaOutcome(_ outcome: RemoteQuotaOutcome, started: Date) -> RemoteQuotaOutcome {
        for line in outcome.warnings {
            // 稳态退化：原因没变就降为 INFO，免得 Antigravity 没开时每 15 分钟重复一条相同的告警
            let (warn, remembered) = Self.classifyRemoteWarning(line, lastDegradation: lastRemoteDegradation)
            if warn { Self.logProviderWarning(line) } else { Self.logProviderInfo(line) }
            lastRemoteDegradation = remembered
        }
        if !outcome.weeklyMissing { lastRemoteDegradation = nil }   // 恢复后再次退化要重新告警
        let fallbackText = outcome.usedModelFallback ? "是" : "否"
        let missingText = outcome.weeklyMissing ? "是" : "否"
        let totalMs = Self.elapsedMilliseconds(since: started)
        Self.logProviderInfo("provider=gemini 远程链路 done in \(totalMs)ms（模型回退=\(fallbackText)，周窗缺失=\(missingText)）\(outcome.diagnostics)")
        return outcome
    }

    static func hostOf(_ base: String) -> String {
        URL(string: base)?.host ?? base
    }

    private static func yesNo(_ value: Bool) -> String {
        value ? "是" : "否"
    }

    /// 诊断行里的异常类型名。NSError 在不同系统版本上可能是私有的桥接子类，统一归成稳定的名字。
    private static func errorTypeName(_ error: Error) -> String {
        if error is URLError { return "URLError" }
        let name = String(describing: type(of: error))
        if name.hasPrefix("_NS") || name.hasPrefix("NSError") { return "NSError" }
        return name
    }

    /// 把汇总响应压成一行，例如 `Claude and GPT models[3p-weekly=1, 3p-5h=1]`。只取组名、桶 ID（或 window）
    /// 与 remainingFraction，供诊断日志使用；不含账号标识。没有 groups 时返回占位符。
    static func describeSummaryGroups(_ summary: [String: Any]) -> String {
        let root = (summary["response"] as? [String: Any]) ?? summary
        guard let groups = root["groups"] as? [[String: Any]] else { return "<无 groups>" }
        let parts: [String] = groups.map { group in
            let name = (group["displayName"] as? String) ?? "(未命名)"
            var bucketTexts: [String] = []
            if let buckets = group["buckets"] as? [[String: Any]] {
                for bucket in buckets {
                    let id = (bucket["bucketId"] as? String) ?? (bucket["window"] as? String) ?? "?"
                    let fraction: String
                    if let number = bucket["remainingFraction"] as? NSNumber {
                        fraction = plainFraction(number)
                    } else {
                        fraction = "?"
                    }
                    bucketTexts.append("\(id)=\(fraction)")
                }
            }
            let joinedBuckets = bucketTexts.joined(separator: ", ")
            return "\(name)[\(joinedBuckets)]"
        }
        return parts.joined(separator: "; ")
    }

    /// 最多 4 位小数、不补尾零：与 Windows 端的 "0.####" 同一格式。
    private static func plainFraction(_ number: NSNumber) -> String {
        var text = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), number.doubleValue)
        while text.hasSuffix("0") {
            text.removeLast()
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        return text
    }

    /// 独立于解析器的判据：这份汇总响应里有没有 Gemini 的周额度。只看结构——名字含 gemini 且不含 argon 的组里，
    /// 是否有一个子对象（桶，不看键名）的整棵子树同时含数值与含 "week" 的字符串（键或值）。
    ///
    /// 故意不复用 parseQuotaBucket 认的那几个字段名：后端改字段名时，解析器给不出周窗而它仍然报「有」，
    /// 运行期据此告警，单测据此做无条件断言。递归是为了认得 {"remaining":{"remainingFraction":…}}
    /// 这种解析器本来就支持的嵌套形态。局限：桶的 ID、显示名、窗口名全都不含 week 时它也认不出。
    ///
    /// 另一处与解析器的分叉：它看所有 Gemini 组，解析器只采纳 Gemini Models 组（或首个 Gemini 组）。
    /// 周桶落在别的组时它报「有」而解析器合法地报「无」——运行期的 WARN 文案把这两种可能都写出来了。
    static func looksLikeGeminiWeeklyPresent(_ summary: [String: Any]) -> Bool {
        let root = (summary["response"] as? [String: Any]) ?? summary
        guard let groups = root["groups"] as? [[String: Any]] else { return false }
        for group in groups {
            let name = ((group["displayName"] as? String) ?? "").lowercased()
            guard name.contains("gemini"), !name.contains("argon") else { continue }
            // 组自己的字符串属性（如 description）不看，只看桶这类子对象
            for (_, value) in group {
                if let dictionary = value as? [String: Any] {
                    if subtreeHasNumericAndWeek(dictionary) { return true }
                } else if let array = value as? [Any] {
                    for item in array {
                        if let dictionary = item as? [String: Any], subtreeHasNumericAndWeek(dictionary) { return true }
                    }
                }
            }
        }
        return false
    }

    private static func subtreeHasNumericAndWeek(_ node: Any) -> Bool {
        let found = scanNumericAndWeek(node)
        return found.hasNumeric && found.hasWeek
    }

    private static func scanNumericAndWeek(_ node: Any) -> (hasNumeric: Bool, hasWeek: Bool) {
        // 先判 String 再判 NSNumber：字符串值不该因为长得像数字被当成数值
        if let string = node as? String {
            return (false, string.lowercased().contains("week"))
        }
        if let number = node as? NSNumber {
            // 布尔在 Swift 里也能 cast 成 NSNumber，不算数值
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return (false, false) }
            return (true, false)
        }
        if let dictionary = node as? [String: Any] {
            var hasNumeric = false
            var hasWeek = false
            for (key, value) in dictionary {
                if key.lowercased().contains("week") { hasWeek = true }
                let child = scanNumericAndWeek(value)
                hasNumeric = hasNumeric || child.hasNumeric
                hasWeek = hasWeek || child.hasWeek
            }
            return (hasNumeric, hasWeek)
        }
        if let array = node as? [Any] {
            var hasNumeric = false
            var hasWeek = false
            for item in array {
                let child = scanNumericAndWeek(item)
                hasNumeric = hasNumeric || child.hasNumeric
                hasWeek = hasWeek || child.hasWeek
            }
            return (hasNumeric, hasWeek)
        }
        return (false, false)
    }

    /// 从 retrieveUserQuotaSummary 响应里挑 Gemini 组并映射成 weekly/5h 窗口，同时提取 Gemini 4 Argon 额度。
    /// 组选择：
    /// - 正主 Gemini Models 组：优先名字含 "gemini models" 的组；没有时退回第一个名字含 gemini 且不含 argon 的组。
    /// - Gemini 4 Argon 组：优先名字含 "gemini 4 argon" 的组；没有时退回第一个名字含 argon 的组。
    /// 返回 (fiveHour, weekly, scopedWeekly)，当该响应里没有任何可用的 Gemini 相关组时返回 (nil, nil, nil)。
    static func parseGeminiGroupWindows(_ summary: [String: Any]) -> (fiveHour: TokenWindow?, weekly: TokenWindow?, scopedWeekly: TokenWindow?) {
        let root = (summary["response"] as? [String: Any]) ?? summary
        guard let groups = root["groups"] as? [[String: Any]] else { return (nil, nil, nil) }

        var target: [String: Any]?
        var firstGemini: [String: Any]?
        var targetArgon: [String: Any]?
        var firstArgon: [String: Any]?

        for group in groups {
            guard let groupName = group["displayName"] as? String else { continue }
            let lower = groupName.lowercased()

            if lower.contains("argon") {
                if lower.contains("gemini 4 argon") {
                    targetArgon = group
                } else if firstArgon == nil {
                    firstArgon = group
                }
                continue
            }

            guard lower.contains("gemini") else { continue }
            if lower.contains("gemini models") {
                target = group
            } else if firstGemini == nil {
                firstGemini = group
            }
        }

        let mainGroup = target ?? firstGemini
        let argonGroup = targetArgon ?? firstArgon

        var fiveHour: TokenWindow? = nil
        var weekly: TokenWindow? = nil
        if let group = mainGroup, let buckets = group["buckets"] as? [[String: Any]] {
            for bucket in buckets {
                if let (window, isWeekly) = parseQuotaBucket(bucket) {
                    if isWeekly { weekly = window } else { fiveHour = window }
                }
            }
        }

        var scopedWeekly: TokenWindow? = nil
        if let group = argonGroup, let buckets = group["buckets"] as? [[String: Any]] {
            let argonName = (group["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let titleText = (argonName?.isEmpty == false) ? argonName! : "Gemini 4 Argon"
            for bucket in buckets {
                if let (window, isWeekly) = parseQuotaBucket(bucket) {
                    var w = window
                    w.titleKind = .custom(titleText)
                    if isWeekly {
                        scopedWeekly = w
                        break
                    } else if scopedWeekly == nil {
                        scopedWeekly = w
                    }
                }
            }
        }

        return (fiveHour, weekly, scopedWeekly)
    }

    /// Single-base POST to a Cloud Code quota endpoint.
    /// 401/403 抛 QuotaAuthError（令牌级问题，换端点救不了）；非 2xx 与解析失败抛
    /// 普通错误，由调用方决定是否换下一个端点。
    private func postCloudCodeOnce(accessToken: String, path: String, base: String) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard let url = URL(string: base + path) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(Self.cloudCodeUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        req.timeoutInterval = 15

        let (data, resp): (Data, URLResponse)
        if let environment = tokenRefreshEnvironment {
            (data, resp) = try await environment.send(req)
        } else {
            (data, resp) = try await HTTPClient.data(for: req)
        }
        try Task.checkCancellation()
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw QuotaAuthError()
        }
        guard (200..<300).contains(http.statusCode) else {
            let raw = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw NSError(domain: "GeminiService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: isZh ? "Antigravity 额度接口响应异常 (\(http.statusCode)): \(raw)" : "Antigravity quota API error (\(http.statusCode)): \(raw)"])
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "GeminiService", code: 0, userInfo: [NSLocalizedDescriptionKey: isZh ? "Antigravity 额度响应解析失败" : "Failed to parse the Antigravity quota response"])
        }
        return json
    }

    /// Maps one quota bucket ({window/bucketId, remainingFraction, resetTime}) to a TokenWindow.
    static func parseQuotaBucket(_ bucket: [String: Any]) -> (window: TokenWindow, isWeekly: Bool)? {
        var kind = (bucket["window"] as? String) ?? ""
        if kind.isEmpty { kind = (bucket["bucketId"] as? String) ?? "" }
        if kind.isEmpty { kind = (bucket["displayName"] as? String) ?? "" }
        kind = kind.lowercased()

        let isWeekly = kind.contains("week")
        let isFiveHour = !isWeekly && (kind.contains("5h") || kind.contains("five") || kind.contains("hour"))
        guard isWeekly || isFiveHour else { return nil }

        let remainingFraction: Double?
        if let n = bucket["remainingFraction"] as? NSNumber {
            remainingFraction = n.doubleValue
        } else if let rem = bucket["remaining"] as? [String: Any],
                  let n = rem["remainingFraction"] as? NSNumber {
            remainingFraction = n.doubleValue
        } else {
            return nil
        }
        // 上方 else 已 return，这里必然非 nil；用 guard let 绑定替代两处强解包
        guard let remainingFraction else { return nil }

        let span: TimeInterval = isWeekly ? 7 * 86400 : 5 * 3600
        // While idle the API keeps the last reset anchor; roll forward so the countdown stays positive.
        var end = Self.parseServerDate(bucket["resetTime"]) ?? Date().addingTimeInterval(span)
        while end <= Date() { end = end.addingTimeInterval(span) }

        let usedPct = min(max((1.0 - remainingFraction) * 100.0, 0.0), 100.0)
        let window = TokenWindow(
            title: isWeekly ? .weekly : .fiveHour,
            usedPercentage: usedPct,
            startTime: end.addingTimeInterval(-span),
            endTime: end,
            unit: "%",
            isIdle: remainingFraction >= 0.999
        )
        return (window, isWeekly)
    }

    /// fetchAvailableModels 的按模型回退：取 gemini* 模型里最紧的 quotaInfo，造一个 5 小时窗。周窗恒为 nil。
    /// 2026-12-05 实测这个接口的 quotaInfo 只有 remainingFraction 与 resetTime 两个字段，是 5 小时口径，
    /// 整个响应里没有周额度可取——所以走到这里的轮次一定缺周额度，由 fetchAntigravityQuotaOutcome 留痕。
    static func parseAntigravityModelsFallback(_ response: [String: Any]) -> TokenWindow? {
        guard let models = response["models"] as? [String: Any] else { return nil }

        var minRemaining: Double?
        var reset: Date?
        for (key, value) in models {
            guard key.lowercased().hasPrefix("gemini"),
                  let info = value as? [String: Any],
                  let quota = info["quotaInfo"] as? [String: Any],
                  let n = quota["remainingFraction"] as? NSNumber else { continue }
            let fraction = n.doubleValue
            if minRemaining == nil || fraction < minRemaining! {
                minRemaining = fraction
                reset = Self.parseServerDate(quota["resetTime"])
            }
        }
        guard let remaining = minRemaining else { return nil }

        let span: TimeInterval = 5 * 3600
        var end = reset ?? Date().addingTimeInterval(span)
        while end <= Date() { end = end.addingTimeInterval(span) }

        return TokenWindow(
            title: .fiveHour,
            usedPercentage: min(max((1.0 - remaining) * 100.0, 0.0), 100.0),
            startTime: end.addingTimeInterval(-span),
            endTime: end,
            unit: "%",
            isIdle: remaining >= 0.999
        )
    }

    private func fetchUserInfo(token: String) async -> String? {
        guard let userUrl = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo") else { return nil }
        var req = URLRequest(url: userUrl)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 6

        guard let (data, resp) = try? await HTTPClient.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let userJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return userJson["email"] as? String ?? userJson["name"] as? String
    }

    /// Fetch Gemini usage quota and test connection using Google AI Studio API Key
    public func fetchQuotaWithApiKey(apiKey: String, endpoint: String) async throws -> (fiveHour: TokenWindow?, weekly: TokenWindow?, account: String?) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isZh = LocalizationManager.shared.effectiveLanguage == "zh"
        guard !trimmedKey.isEmpty else {
            throw NSError(domain: "GeminiService", code: 401, userInfo: [NSLocalizedDescriptionKey: isZh ? "请输入有效的 Google AI Studio API Key" : "Please enter a valid Google AI Studio API Key"])
        }

        let cleanBase = normalizeEndpoint(endpoint, fallback: "https://generativelanguage.googleapis.com")

        let urlString: String
        if cleanBase.hasSuffix("/v1beta") || cleanBase.hasSuffix("/v1") {
            urlString = "\(cleanBase)/models?pageSize=50"
        } else {
            urlString = "\(cleanBase)/v1beta/models?pageSize=50"
        }

        guard let url = URL(string: urlString) else {
            throw NSError(domain: "GeminiService", code: 400, userInfo: [NSLocalizedDescriptionKey: isZh ? "无效的 Gemini API 终端地址" : "Invalid Gemini API endpoint address"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 12

        let (data, response) = try await HTTPClient.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        if http.statusCode != 200 {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errObj = json["error"] as? [String: Any],
               let msg = errObj["message"] as? String {
                throw NSError(domain: "GeminiService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: isZh ? "Gemini API 错误: \(msg)" : "Gemini API error: \(msg)"])
            }
            let rawMsg = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "GeminiService", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: isZh ? "Gemini API 响应异常 (\(http.statusCode)): \(rawMsg)" : "Gemini API response error (\(http.statusCode)): \(rawMsg)"])
        }

        var modelCount = 0
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let models = json["models"] as? [[String: Any]] {
            modelCount = models.count
        }

        // Check rate limit headers if returned
        var rpmWindow: TokenWindow? = nil
        let limitReqsStr = http.value(forHTTPHeaderField: "x-ratelimit-limit-requests") ?? http.value(forHTTPHeaderField: "x-ratelimit-limit-rpm")
        let remainingReqsStr = http.value(forHTTPHeaderField: "x-ratelimit-remaining-requests") ?? http.value(forHTTPHeaderField: "x-ratelimit-remaining-rpm")

        if let limitReqs = Double(limitReqsStr ?? ""),
           let remReqs = Double(remainingReqsStr ?? ""),
           limitReqs > 0 {
            let used = max(0.0, limitReqs - remReqs)
            let usedPct = min(max((used / limitReqs) * 100.0, 0.0), 100.0)
            let now = Date()
            rpmWindow = TokenWindow(
                title: .rpmRate,
                usedPercentage: usedPct,
                startTime: now,
                endTime: now.addingTimeInterval(60),
                usedAmount: used,
                totalLimit: limitReqs,
                unit: "req/min",
                isIdle: used == 0.0
            )
        }

        // API Key 模式只能探测连通性与模型清单，拿不到真实的 5 小时 / 每周额度。
        // 以前用「当前小时 / 5」拼出 5 小时起止、再无条件给一条 0% 的每周窗口，都是没有数据来源的假数据。
        let fiveHour = rpmWindow ?? TokenWindow.status(title: .connected())
        let weekly = TokenWindow.status(title: modelCount > 0 ? .availableModels(count: modelCount) : .aiStudioQuota)

        let maskedKey: String
        if trimmedKey.count > 8 {
            let prefix = String(trimmedKey.prefix(6))
            let suffix = String(trimmedKey.suffix(4))
            maskedKey = "\(prefix)...\(suffix)"
        } else {
            maskedKey = "AI Studio Key"
        }

        let accountDisplay = "AI Studio (\(maskedKey))"
        return (fiveHour, weekly, accountDisplay)
    }
}

private final class LocalhostTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    static let shared = LocalhostTrustDelegate()
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let host = challenge.protectionSpace.host as String?,
           (host == "127.0.0.1" || host == "localhost"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
