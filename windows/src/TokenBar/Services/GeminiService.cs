using TokenBar.I18n;
using System;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using TokenBar.Models;

namespace TokenBar.Services
{
    public class GeminiService
    {
        public static GeminiService Instance { get; } = new GeminiService();

        private GeminiService() { }

        // Antigravity (Google Code Assist) quota backend endpoints.
        // 分组返回集可能随端点和客户端版本变化，逐端点解析后再决定是否回退。
        // 两套后端各自记账：官方客户端只往其中一套发请求，另一套上同名的 Gemini 桶恒为满额。
        // 2026-11-26 对照实测：IDE 把 language_server 钉在 daily 上，真实用量只记在 daily；
        // cloudcode-pa 回的 weekly/5h remainingFraction 恒为 1。此前 cloudcode-pa 排第一且
        // 「首个解析出 Gemini 组的响应就用」，Gemini 卡片于是永远 100%。
        // 默认顺序跟随官方客户端当前的常量（daily 优先）；实际顺序见 OrderedCloudCodeQuotaBases。
        private static readonly string[] CloudCodeQuotaBases = new[]
        {
            "https://daily-cloudcode-pa.googleapis.com",
            "https://cloudcode-pa.googleapis.com"
        };

        // 官方客户端实际在用的额度端点（本地 language_server 启动参数里的 --cloud_code_endpoint）。
        // 落盘是为了 IDE 没开的那几轮（含重启后）也跟着官方客户端走；文件缺失或读坏就当没有偏好。
        // 与 mac 端 UserDefaults 的 geminiCloudCodeEndpoint 同义。
        private static string PreferredCloudCodeBasePath => Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "TokenBar", "gemini_cloud_code_endpoint.txt");
        private static readonly object _preferredCloudCodeBaseLock = new();
        private static string? _preferredCloudCodeBase;
        private static bool _preferredCloudCodeBaseLoaded;

        /// <summary>额度请求的端点顺序：官方客户端在用的那个排第一，其余按默认顺序跟在后面。
        /// 只在已知端点之间换位——启动参数里出现陌生主机时不跟随，access token 不会被送去别处。</summary>
        internal static IReadOnlyList<string> OrderCloudCodeQuotaBases(string? preferred, IReadOnlyList<string>? bases = null)
        {
            var list = bases ?? CloudCodeQuotaBases;
            var ordered = new List<string>(list.Count);
            if (preferred != null && list.Contains(preferred)) ordered.Add(preferred);
            ordered.AddRange(list.Where(b => b != preferred));
            return ordered;
        }

        private static IReadOnlyList<string> OrderedCloudCodeQuotaBases
        {
            get
            {
                lock (_preferredCloudCodeBaseLock)
                {
                    if (!_preferredCloudCodeBaseLoaded)
                    {
                        _preferredCloudCodeBase = LoadPreferredCloudCodeBase(PreferredCloudCodeBasePath);
                        _preferredCloudCodeBaseLoaded = true;
                    }
                    return OrderCloudCodeQuotaBases(_preferredCloudCodeBase);
                }
            }
        }

        internal static string? LoadPreferredCloudCodeBase(string path)
        {
            try
            {
                var value = File.Exists(path) ? File.ReadAllText(path).Trim() : null;
                return value != null && Array.IndexOf(CloudCodeQuotaBases, value) >= 0 ? value : null;
            }
            catch
            {
                // 读不到就当没有偏好，走默认顺序
                return null;
            }
        }

        internal static void SavePreferredCloudCodeBase(string path, string baseUrl)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(path, baseUrl);
        }

        /// <summary>记下官方客户端实际在用的额度端点（来自 language_server 的 --cloud_code_endpoint）。</summary>
        private static void NoteOfficialCloudCodeEndpoint(string rawEndpoint)
        {
            var baseUrl = rawEndpoint.Trim();
            if (Array.IndexOf(CloudCodeQuotaBases, baseUrl) < 0) return;

            bool changed;
            lock (_preferredCloudCodeBaseLock)
            {
                changed = _preferredCloudCodeBase != baseUrl;
                _preferredCloudCodeBase = baseUrl;
                _preferredCloudCodeBaseLoaded = true;
            }
            if (!changed) return;

            try
            {
                SavePreferredCloudCodeBase(PreferredCloudCodeBasePath, baseUrl);
                Log.Notice("provider", $"Gemini 额度端点跟随本地 Antigravity 客户端: {baseUrl}");
            }
            catch (Exception ex)
            {
                // 落盘失败不影响本次运行：内存里的偏好已经生效
                Log.Debug("provider", $"Gemini 额度端点偏好落盘失败: {ex.Message}");
            }
        }

        // 配额后端曾按 User-Agent 中的客户端版本选择返回分组（2026-10 本机同凭证对照实测：裸 "antigravity"
        // 只回 Claude/GPT 组，带官方 2.25.0 协议版本才回 Gemini 的 weekly/5h 两组桶）。
        // 2026-12-05 同凭据复测：2.25.0、2.38.0、裸 UA 三者的返回逐字节相同，都不含 Gemini 组——版本号
        // 已不是判别条件，跟到当前官方版本也拿不回周额度。保留 2.25.0：没有证据表明别的值更好。
        // 远程链路拿不到周额度时由 RemoteQuotaOutcome 标出（卡片提示 + WARN），不再静默。
        // 与 mac 端 GeminiService.cloudCodeUserAgent 同源；这是接口兼容版本，非应用版本。
        private const string CloudCodeUserAgent = "antigravity/2.25.0";

        // The OAuth client pair used for token refresh is the public "installed app" client that
        // Google ships inside the agy CLI / Antigravity IDE binaries. Nothing is embedded here:
        // candidates are discovered at runtime from the local installation (or the
        // ANTIGRAVITY_CLIENT_ID / ANTIGRAVITY_CLIENT_SECRET environment variables), and the
        // pair that successfully refreshes the stored token is cached for the session.
        private static readonly System.Text.RegularExpressions.Regex ClientIdRegex = new(
            "[0-9]{6,}-[a-z0-9]{10,}\\.apps\\.googleusercontent\\.com",
            System.Text.RegularExpressions.RegexOptions.Compiled);
        private static readonly System.Text.RegularExpressions.Regex ClientSecretRegex = new(
            "GOCSPX-[A-Za-z0-9_-]{28}",
            System.Text.RegularExpressions.RegexOptions.Compiled);

        private static List<(string Id, string Secret)>? _antigravityClientCandidates;

        private static List<(string Id, string Secret)> GetAntigravityClientCandidates()
        {
            lock (_staticStateLock)
            {
                if (_antigravityClientCandidates != null)
                    return _antigravityClientCandidates;
            }

            var list = new List<(string Id, string Secret)>();
            var envId = Environment.GetEnvironmentVariable("ANTIGRAVITY_CLIENT_ID");
            var envSecret = Environment.GetEnvironmentVariable("ANTIGRAVITY_CLIENT_SECRET");
            if (!string.IsNullOrWhiteSpace(envId) && !string.IsNullOrWhiteSpace(envSecret))
            {
                list.Add((envId!.Trim(), envSecret!.Trim()));
                lock (_staticStateLock)
                {
                    return _antigravityClientCandidates ??= list;
                }
            }

            var ids = new HashSet<string>();
            var secrets = new HashSet<string>();
            var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var scanTargets = new[]
            {
                Path.Combine(localAppData, "agy", "bin", "agy.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".gemini", "bin", "agy.exe"),
                Path.Combine(localAppData, "Programs", "Antigravity", "resources", "bin", "language_server.exe"),
            };
            foreach (var target in scanTargets)
            {
                if (ids.Count > 0 && secrets.Count > 0)
                    break;
                if (File.Exists(target))
                    ScanFileForClientPatterns(target, ids, secrets);
            }

            foreach (var id in ids)
            {
                foreach (var secret in secrets)
                {
                    list.Add((id, secret));
                    // 与 TokenClientCandidateLimit 对齐：截断会像 Take(3) 一样把真配对挡在门外
                    if (list.Count >= TokenClientCandidateLimit)
                        break;
                }
                if (list.Count >= TokenClientCandidateLimit)
                    break;
            }

            lock (_staticStateLock)
            {
                // 并发下先到者 wins：另一个线程已填充就直接复用它的结果
                return _antigravityClientCandidates ??= list;
            }
        }

        /// <summary>Scans a large binary in overlapping chunks for the embedded OAuth client patterns.</summary>
        private static void ScanFileForClientPatterns(string path, HashSet<string> ids, HashSet<string> secrets)
        {
            const int chunkSize = 4 * 1024 * 1024;
            const int overlap = 1024;
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, chunkSize);
                var buffer = new byte[chunkSize + overlap];
                int carryOver = 0;
                while (true)
                {
                    var read = fs.Read(buffer, carryOver, chunkSize);
                    if (read == 0)
                        break;
                    var len = carryOver + read;
                    var text = System.Text.Encoding.Latin1.GetString(buffer, 0, len);
                    foreach (System.Text.RegularExpressions.Match m in ClientIdRegex.Matches(text))
                        ids.Add(m.Value);
                    foreach (System.Text.RegularExpressions.Match m in ClientSecretRegex.Matches(text))
                        secrets.Add(m.Value);
                    carryOver = Math.Min(overlap, len);
                    Array.Copy(buffer, len - carryOver, buffer, 0, carryOver);
                    if (read < chunkSize)
                        break;
                }
            }
            catch (Exception ex)
            {
                Log.Warn("provider", $"扫描 Antigravity 二进制失败: {ex.Message}");
            }
        }

        // Refreshed access tokens are short-lived (~1h); cache in memory instead of refreshing on every poll.
        private static string? _cachedAccessToken;
        private static DateTime _cachedAccessTokenExpiryUtc = DateTime.MinValue;

        // 上一次令牌刷新整体失败的时刻。候选逐个试是昂贵操作，凭证真失效时每轮都重试纯属浪费。
        private static DateTime? _lastTokenRefreshFailureUtc;
        // 以上字段与 _antigravityClientCandidates 都是 static 可变状态：设置页「测试连接」
        // 会与定时轮次并发进入，必须持锁成对读写，否则出现「旧 token 配新 expiry」错配。
        private static readonly object _staticStateLock = new();
        // token 刷新整体串行化（候选循环含 HTTP 请求，用 SemaphoreSlim 而非 lock），防并发刷新互相踩踏。
        private static readonly SemaphoreSlim _tokenRefreshSemaphore = new(1, 1);
        private static readonly TimeSpan TokenRefreshCooldown = TimeSpan.FromSeconds(120);
        // 候选循环的总预算。共享 HttpClient 的 Timeout 是 30s，多个候选串行最坏会到分钟级，
        // 远超刷新间隔，会把 RefreshManager 的闸门长时间占住。
        private static readonly TimeSpan TokenRefreshBudget = TimeSpan.FromSeconds(20);
        // agy 二进制里嵌着多个 OAuth client（2026-10 本机实测 3 个 ID × 3 个 secret），
        // 交叉配对共 9 个组合；真正的 Antigravity 登录客户端可能排在第 4 位之后，
        // 只试前 3 个会永远刷不出 token，必须覆盖全量（每个失败响应都很快，20s 预算兜底）。
        private const int TokenClientCandidateLimit = 9;

        // ---------- 自有 Google 登录（loopback OAuth）----------
        // 与 mac 端 geminiOwnRefreshToken 钥匙串条目同义：TokenBar 自己登录换来的
        // refresh_token 存在自己的凭据管理器条目里，Antigravity 重登轮换 token 影响不到它。
        private static readonly SecretKey OwnRefreshTokenKey = SecretKey.GeminiOwnRefreshToken;
        private static readonly TimeSpan LoginCallbackBudget = TimeSpan.FromMinutes(5);
        private static readonly Random LoginPortRandom = new();
        private readonly object _ownStateLock = new();
        private string? _ownRefreshTokenCache;
        private bool _ownRefreshTokenLoaded;
        /// <summary>登录成功时记下的账号（来自 id_token / userinfo），自有路径显示用</summary>
        private string? _ownAccountHint;
        /// <summary>一次登录流程中「授权 URL 用的 client」必须和「换 code 的 client」完全一致，否则 Google 拒收 code。</summary>
        private (string Id, string Secret)? _pendingLoginClient;

        // internal 而非 private：单测要能造出它，验证「401/403 不换端点、直接上抛」
        internal sealed class QuotaAuthException : Exception
        {
            public QuotaAuthException() : base("quota auth rejected") { }
        }

        /// <summary>
        /// Gemini 凭证链的失败阶段，每个阶段对应一个确实有用的恢复动作。
        /// 与 mac 端 CredentialStage 同构（去掉 keychainACL：Windows 凭据管理器没有 ACL 授权框这回事）。
        /// </summary>
        internal enum GeminiCredentialStage
        {
            /// <summary>哪里都没有凭证（未登录、未安装 Antigravity）</summary>
            NoCredentials,
            /// <summary>refresh_token 存在但 Google 判 invalid_grant——已被 Antigravity 重新登录轮换</summary>
            RefreshTokenDead,
            /// <summary>刷新刚失败过、处于冷却期（瞬态，下轮自动重试）</summary>
            RefreshTokenCooldown,
            /// <summary>token 端点网络不可达</summary>
            TokenRefreshUnreachable,
            /// <summary>扫描出的 client id/secret 全部配不上（Antigravity 组件更新过）</summary>
            ClientMismatch,
            /// <summary>换到了 access token，但配额接口 401/403</summary>
            QuotaRejected,
            /// <summary>TokenBar 自己的 Google 登录凭证被判无效（被重新授权吊销）</summary>
            OwnLoginRevoked
        }

        internal sealed class GeminiCredentialException : Exception
        {
            public GeminiCredentialStage Stage { get; }

            public GeminiCredentialException(GeminiCredentialStage stage)
                : base(CredentialFailureMessage(stage))
            {
                Stage = stage;
            }

            internal static string CredentialFailureMessage(GeminiCredentialStage stage)
            {
                var zh = LocalizationManager.Instance.IsChinese;
                return stage switch
                {
                    GeminiCredentialStage.NoCredentials => zh
                        ? "未找到 Gemini 凭证：请在 设置 → Gemini 用 Google 账号登录，或先在 Antigravity 中登录（也可设置 ANTIGRAVITY_CLIENT_ID / ANTIGRAVITY_CLIENT_SECRET 环境变量）"
                        : "No Gemini credentials found. Sign in with your Google account in Settings → Gemini, or log in via Antigravity first (you can also set ANTIGRAVITY_CLIENT_ID / ANTIGRAVITY_CLIENT_SECRET)"
                    ,
                    GeminiCredentialStage.RefreshTokenDead => zh
                        ? "Gemini 凭证已失效（Antigravity 重新登录会轮换 refresh_token）。推荐在 设置 → Gemini 直接用 Google 账号登录，一次登录不再依赖本地文件"
                        : "Gemini credentials are no longer valid (Antigravity re-logins rotate the refresh_token). Sign in with your Google account in Settings → Gemini for a login that no longer depends on local files"
                    ,
                    GeminiCredentialStage.RefreshTokenCooldown => zh
                        ? "Gemini 令牌刷新冷却中，稍后自动重试"
                        : "Gemini token refresh is cooling down; it will retry automatically"
                    ,
                    GeminiCredentialStage.TokenRefreshUnreachable => zh
                        ? "无法连接 Google 账号服务，请检查网络后稍候重试"
                        : "Cannot reach Google's account service; check the network and retry later"
                    ,
                    GeminiCredentialStage.ClientMismatch => zh
                        ? "本地 OAuth 客户端配对失效（Antigravity 组件更新过）：请重启 TokenBar 重新扫描，或在 设置 → Gemini 用 Google 账号登录"
                        : "Local OAuth client pairing is broken (Antigravity components updated). Restart TokenBar to rescan, or sign in with your Google account in Settings → Gemini"
                    ,
                    GeminiCredentialStage.QuotaRejected => zh
                        ? "额度接口拒绝了访问令牌（权限不足或接口协议变更），请尝试重新登录"
                        : "The quota API rejected the access token (insufficient scopes or a protocol change). Try signing in again"
                    ,
                    GeminiCredentialStage.OwnLoginRevoked => zh
                        ? "TokenBar 的 Google 登录已失效（可能被重新授权吊销），请到 设置 → Gemini 重新登录"
                        : "TokenBar's Google sign-in was revoked (possibly by a re-consent). Please sign in again in Settings → Gemini"
                    ,
                    _ => zh ? "Gemini 凭证获取失败" : "Failed to obtain Gemini credentials"
                };
            }
        }

        /// <summary>
        /// 一次 refresh_token 刷新的结构化结果。旧的 string 返回值时代调用方只知道「没成」，
        /// 分不清「凭证死了（重试无用）」「网络不通（重试有用）」「冷却中（本轮跳过）」。
        /// </summary>
        internal enum TokenRefreshOutcomeKind
        {
            Success,
            /// <summary>Google 判 invalid_grant：refresh_token 已被轮换/吊销，重试无用</summary>
            InvalidGrant,
            /// <summary>全部候选的 id/secret 配不上（Antigravity 组件更新过）</summary>
            ClientMismatch,
            /// <summary>网络/传输层失败，或响应形状不认识</summary>
            Unreachable,
            /// <summary>上一轮刷新刚失败过，冷却期内跳过本轮</summary>
            Cooldown,
            /// <summary>本机找不到任何 OAuth client 配对</summary>
            NoCandidates
        }

        private readonly struct TokenRefreshResult
        {
            public TokenRefreshOutcomeKind Kind { get; }
            public string? AccessToken { get; }
            public TokenRefreshResult(TokenRefreshOutcomeKind kind, string? accessToken = null)
            {
                Kind = kind;
                AccessToken = accessToken;
            }
        }

        private static string? ReadCredential(string target)
        {
            try
            {
                // 复用 SecretStore 的 CredRead/CredFree P/Invoke（此前本文件自带一份拷贝）。
                // 语义保持原样：条目不存在 / blob 为空返回 null；异常在此捕获并按原文案记日志。
                return CredentialSecretStore.ReadRawCredentialBlob(target);
            }
            catch (Exception ex)
            {
                Log.Warn("provider", $"读取凭据管理器 {target} 失败: {ex.Message}");
            }
            return null;
        }

        /// <summary>
        /// 读取本地 Gemini 凭证：凭据管理器 `gemini:antigravity` > jetski 文件 > oauth_creds.json。
        /// 三层都没有 refresh_token 时用设置里的快照兜底，避免 Antigravity 卸载/轮换后额度失联。
        /// </summary>
        public (string? Token, string? RefreshToken, string? Account, DateTime? Expiry) ReadLocalGeminiConfig(string? storedRefreshToken = null)
        {
            var userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            var geminiDir = Path.Combine(userProfile, ".gemini");

            var jetskiPath = Path.Combine(geminiDir, "jetski-standalone-oauth-token");
            var oauthCredsPath = Path.Combine(geminiDir, "oauth_creds.json");
            var accountsPath = Path.Combine(geminiDir, "google_accounts.json");

            string? token = null;
            string? refreshToken = null;
            string? account = null;
            DateTime? expiry = null;

            // 0. Check Windows Credential Manager (gemini:antigravity)
            var credBlob = ReadCredential("gemini:antigravity");
            if (!string.IsNullOrEmpty(credBlob))
            {
                try
                {
                    using var doc = JsonDocument.Parse(credBlob);
                    if (doc.RootElement.TryGetProperty("token", out var tokObj))
                    {
                        if (tokObj.TryGetProperty("access_token", out var ap))
                            token = ap.GetString();
                        if (tokObj.TryGetProperty("refresh_token", out var rp))
                            refreshToken = rp.GetString();
                        if (tokObj.TryGetProperty("expiry", out var ep) && ep.ValueKind == JsonValueKind.String)
                            expiry = ParseTokenExpiry(ep.GetString());
                    }
                    else if (doc.RootElement.TryGetProperty("access_token", out var ap2))
                    {
                        token = ap2.GetString();
                        if (doc.RootElement.TryGetProperty("refresh_token", out var rp2))
                            refreshToken = rp2.GetString();
                    }
                }
                catch (Exception ex)
                {
                    Log.Warn("provider", $"解析 gemini:antigravity 凭据失败: {ex.Message}");
                }
            }

            // 1. Check jetski token
            if (token == null && File.Exists(jetskiPath))
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(jetskiPath));
                    if (doc.RootElement.TryGetProperty("token", out var tokObj))
                    {
                        if (tokObj.TryGetProperty("access_token", out var ap))
                            token = ap.GetString();
                        if (tokObj.TryGetProperty("refresh_token", out var rp))
                            refreshToken = rp.GetString();
                        if (tokObj.TryGetProperty("expiry", out var ep) && ep.ValueKind == JsonValueKind.String)
                            expiry = ParseTokenExpiry(ep.GetString());
                    }
                }
                catch (Exception ex)
                {
                    Log.Warn("provider", $"解析 jetski-standalone-oauth-token 失败: {ex.Message}");
                }
            }

            // 2. Fallback to oauth_creds.json
            if (token == null && File.Exists(oauthCredsPath))
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(oauthCredsPath));
                    if (doc.RootElement.TryGetProperty("access_token", out var ap))
                        token = ap.GetString();
                    if (refreshToken == null && doc.RootElement.TryGetProperty("refresh_token", out var rp))
                        refreshToken = rp.GetString();
                }
                catch (Exception ex)
                {
                    Log.Warn("provider", $"解析 oauth_creds.json 失败: {ex.Message}");
                }
            }

            // 3. Read Google account email
            if (File.Exists(accountsPath))
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(accountsPath));
                    if (doc.RootElement.TryGetProperty("active", out var act) && act.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(act.GetString()))
                        account = act.GetString();
                    else if (doc.RootElement.TryGetProperty("old", out var old) && old.ValueKind == JsonValueKind.Array && old.GetArrayLength() > 0)
                        account = old[0].GetString();
                }
                catch (Exception ex)
                {
                    Log.Warn("provider", $"解析 google_accounts.json 失败: {ex.Message}");
                }
            }

            if (string.IsNullOrWhiteSpace(refreshToken) && !string.IsNullOrWhiteSpace(storedRefreshToken))
                refreshToken = storedRefreshToken;

            return (token, refreshToken, account, expiry);
        }

        /// <summary>Parses the RFC3339 expiry written by agy/Gemini CLI, e.g. "2026-09-08T01:23:12.8592338+08:00".</summary>
        private static DateTime? ParseTokenExpiry(string? value)
        {
            if (string.IsNullOrWhiteSpace(value))
                return null;
            if (DateTimeOffset.TryParse(value, CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var parsed))
            {
                return parsed.LocalDateTime;
            }
            return null;
        }

        public async Task<(TokenWindow? FiveHour, TokenWindow? Weekly, string? Account)> FetchQuotaWithApiKeyAsync(
            string apiKey,
            string endpoint = "https://generativelanguage.googleapis.com",
            CancellationToken ct = default)
        {
            var trimmedKey = apiKey.Trim();
            if (string.IsNullOrEmpty(trimmedKey))
            {
                throw new ArgumentException(LocalizationManager.Instance.IsChinese ? "请输入有效的 Google AI Studio API Key" : "Please enter a valid Google AI Studio API Key");
            }

            var cleanBase = ProviderShared.NormalizeEndpoint(endpoint, "https://generativelanguage.googleapis.com");

            var urlString = (cleanBase.EndsWith("/v1beta", StringComparison.OrdinalIgnoreCase) ||
                             cleanBase.EndsWith("/v1", StringComparison.OrdinalIgnoreCase))
                ? $"{cleanBase}/models?pageSize=50"
                : $"{cleanBase}/v1beta/models?pageSize=50";

            using var request = new HttpRequestMessage(HttpMethod.Get, urlString);
            request.Headers.Add("x-goog-api-key", trimmedKey);
            request.Headers.Add("Accept", "application/json");

            using var resp = await Http.Shared.SendAsync(request, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);

            if (!resp.IsSuccessStatusCode)
            {
                string? apiErrorMessage = null;
                try
                {
                    using var doc = JsonDocument.Parse(body);
                    if (doc.RootElement.TryGetProperty("error", out var err) &&
                        err.TryGetProperty("message", out var msg) && msg.ValueKind == JsonValueKind.String)
                    {
                        apiErrorMessage = msg.GetString();
                    }
                }
                catch (JsonException ex)
                {
                    Log.Warn("provider", $"gemini 错误响应不是 JSON: {ex.Message}");
                }
                if (!string.IsNullOrEmpty(apiErrorMessage))
                {
                    throw new Exception(LocalizationManager.Instance.IsChinese ? $"Gemini API 错误: {apiErrorMessage}" : $"Gemini API error: {apiErrorMessage}");
                }
                var snippet = body.Length > 300 ? body[..300] : body;
                throw new Exception(LocalizationManager.Instance.IsChinese ? $"Gemini API 响应异常 ({(int)resp.StatusCode}): {snippet}" : $"Gemini API response error ({(int)resp.StatusCode}): {snippet}");
            }

            int modelCount = 0;
            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.TryGetProperty("models", out var models) && models.ValueKind == JsonValueKind.Array)
                {
                    modelCount = models.GetArrayLength();
                }
            }
            catch (JsonException ex)
            {
                Log.Warn("provider", $"gemini /models 响应不是 JSON: {ex.Message}");
            }

            // RPM 窗口：requests 头缺失时回退 rpm 头（候选顺序与原 GetHeader ?? 链一致），固定 1 分钟窗口
            TokenWindow? rpmWindow = resp.BuildRateLimitWindow(
                RateLimitHeaderSet.OpenAIFixedWindow("requests", "rpm"), WindowTitle.RpmRate, "req/min");

            // AI Studio 的 API Key 没有任何可查询的周期额度：
            // 没有速率头时只显示「API 连接正常」状态窗口；第二行用「可用模型 (N)」状态窗口，
            // 不再用「当前小时/5」拼出假的 5 小时起止，也不再编造 usedPercentage=0 的每周额度。
            var fiveHour = rpmWindow ?? TokenWindow.Status(WindowTitle.Connected);
            TokenWindow? weekly = modelCount > 0 ? TokenWindow.Status(WindowTitle.AvailableModels(modelCount)) : null;

            string maskedKey = trimmedKey.Length > 8
                ? $"{trimmedKey[..6]}...{trimmedKey[^4..]}"
                : "AI Studio Key";

            var accountDisplay = $"AI Studio ({maskedKey})";
            return (fiveHour, weekly, accountDisplay);
        }

        // 缓存探针：上一轮命中的本地服务。第 2 轮起先试它，省掉进程扫描。
        // 带着令牌来源与 lsVersion：走缓存的轮次也要能在命中日志里报出「令牌来源=…」。
        // 用不可变引用类型而不是值元组：定时轮次与设置页「测试连接」会并发读写这个静态字段，
        // 多字段的值元组赋值不是原子的，可能读到撕裂值；引用赋值是原子的。
        // internal 而非 private：单测要能造出它，验证「缓存探针超时后不再对同一端点重试」的判定。
        internal sealed record CachedLocalServer(int Port, string CsrfToken, CsrfTokenSource Source, string? LsVersion, bool UseHttps = true);

        private static CachedLocalServer? _cachedLocalServer;

        /// <summary>
        /// 缓存探针刚因超时落空时，扫描阶段要不要跳过这对 (端口, 令牌)：一对都相同才算「刚才已经问过的那个端点」。
        /// 进程重启后端口或令牌必然换了，新端点照常查询。timedOutCached 为 null（没超时，或没走过缓存探针）一律不跳过。
        /// </summary>
        internal static bool IsJustTimedOutEndpoint(CachedLocalServer? timedOutCached, int port, string csrfToken) =>
            timedOutCached != null && timedOutCached.Port == port
            && string.Equals(timedOutCached.CsrfToken, csrfToken, StringComparison.Ordinal);

        // 记住已经读过命令行的 language_server 进程（每个进程读一次，见 LanguageServerProcessTracker）。
        // 实例字段：GeminiService 是单例普通类而非 actor，设置页「测试连接」会与定时轮次并发进入，
        // 加锁在 tracker 内部。
        private readonly LanguageServerProcessTracker _processTracker = new();

        /// <summary>本地 language_server 的 CSRF token 从哪来。前两个与进程绑定，发现文件靠 pid 匹配，排在最后。</summary>
        internal enum CsrfTokenSource { None, Argv, Environment, HubDiscovery }

        // hub 发现文件（~/.gemini/antigravity/daemon/hub_*.json）的一条记录。
        // 2.38.0 等旧版提供有效 httpsPort；2.42.0 起 httpsPort 为 0、仅提供明文 httpPort。
        internal readonly record struct HubDiscoveryEntry(
            int Pid, int HttpsPort, int HttpPort, string? LsVersion, string? CsrfToken, DateTime LastWriteUtc)
        {
            /// <summary>首选可用端点：有有效 httpsPort 时优先走 https，否则回退到有效 httpPort。</summary>
            internal bool TryGetPreferredEndpoint(out int port, out bool useHttps)
            {
                if (HttpsPort >= 1 && HttpsPort <= 65535)
                {
                    port = HttpsPort;
                    useHttps = true;
                    return true;
                }
                if (HttpPort >= 1 && HttpPort <= 65535)
                {
                    port = HttpPort;
                    useHttps = false;
                    return true;
                }
                port = 0;
                useHttps = true;
                return false;
            }
        }

        /// <summary>本地通道一次命中的结果。Source 与 LsVersion 只进日志，不参与任何决策。</summary>
        internal sealed record LocalChannelResult(
            TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly,
            IReadOnlyList<string> Warnings, CsrfTokenSource Source, string? LsVersion, bool FromCache,
            bool UsedHttps = true);

        private const string CsrfTokenFlag = "--csrf_token";
        private const string CsrfTokenValuePattern = @"[A-Za-z0-9_\-]+";
        private const string CloudCodeEndpointFlag = "--cloud_code_endpoint";
        private const string CloudCodeEndpointValuePattern = @"https?://[^\s""]+";

        /// <summary>
        /// pid → (进程启动时刻, 命令行里的 CSRF token, --cloud_code_endpoint)。进程的命令行在它的生命周期内不变，
        /// 而读一次要起一个 PowerShell（WMI），所以每个进程只读一次。所有方法在内部锁里读写。
        /// </summary>
        internal sealed class LanguageServerProcessTracker
        {
            private readonly object _gate = new();
            private readonly Dictionary<int, (DateTime StartTimeUtc, string? ArgvToken, string? CloudCodeEndpoint)> _known = new();

            /// <summary>这个 pid 的命令行是否已经读过。启动时刻读不到、或与记下的不同（pid 被复用），都算没读过。</summary>
            public bool TryGetKnown(int pid, DateTime? startTimeUtc, out string? argvToken, out string? cloudCodeEndpoint)
            {
                argvToken = null;
                cloudCodeEndpoint = null;
                if (startTimeUtc == null) return false;
                lock (_gate)
                {
                    if (!_known.TryGetValue(pid, out var known) || known.StartTimeUtc != startTimeUtc.Value) return false;
                    argvToken = known.ArgvToken;
                    cloudCodeEndpoint = known.CloudCodeEndpoint;
                    return true;
                }
            }

            /// <summary>
            /// 记下读到的命令行，同时给出其中与我们有关的两项。启动时刻读不到、或命令行是空的，不记——
            /// 下次仍然重读，免得一次空读让这个进程的端点永远跟不上。
            /// </summary>
            public bool Remember(int pid, DateTime? startTimeUtc, string? commandLine, out string? argvToken, out string? cloudCodeEndpoint)
            {
                argvToken = MatchCommandFlag(commandLine, CsrfTokenFlag, CsrfTokenValuePattern);
                cloudCodeEndpoint = MatchCommandFlag(commandLine, CloudCodeEndpointFlag, CloudCodeEndpointValuePattern);
                if (startTimeUtc == null || string.IsNullOrWhiteSpace(commandLine)) return false;
                lock (_gate)
                {
                    _known[pid] = (startTimeUtc.Value, argvToken, cloudCodeEndpoint);
                }
                return true;
            }

            public void RetainOnly(IEnumerable<int> livePids)
            {
                lock (_gate)
                {
                    var live = new HashSet<int>(livePids);
                    foreach (var pid in _known.Keys.Where(pid => !live.Contains(pid)).ToList())
                        _known.Remove(pid);
                }
            }
        }

        private static readonly HttpClientHandler _insecureHandler = new()
        {
            ServerCertificateCustomValidationCallback = HttpClientHandler.DangerousAcceptAnyServerCertificateValidator
        };
        private static readonly HttpClient _localLanguageServerClient = new(_insecureHandler)
        {
            Timeout = TimeSpan.FromSeconds(2)
        };

        /// <summary>
        /// 探测本地运行的 Antigravity LanguageServer（Connect-RPC 端口）。
        /// 当用户运行 Antigravity IDE 时，本地 language_server 进程直接提供包含「Gemini 4 Argon」在内的全量实时额度。
        /// 每轮留一行 INFO：命中带端口与令牌来源，未命中带原因。
        /// </summary>
        private async Task<LocalChannelResult?> FetchLocalAntigravityQuotaAsync(CancellationToken ct = default)
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            try
            {
                // 0. 若有缓存的探针，先尝试一次快速请求
                CachedLocalServer? timedOutCached = null;
                if (_cachedLocalServer is { } cached)
                {
                    var (cachedResult, _, cachedTimedOut) = await TryQueryLocalLanguageServerAsync(
                        cached.Port, cached.CsrfToken, ct, useHttps: cached.UseHttps, allowHttpFallback: false);
                    if (cachedResult != null)
                    {
                        var scheme = cached.UseHttps ? "https" : "http";
                        Log.Info("provider", $"provider=gemini 本地通道命中：port={cached.Port}（{scheme}），令牌来源={DescribeTokenSource(cached.Source)}{DescribeLsVersion(cached.LsVersion)}，周窗缺失={YesNo(cachedResult.Weekly == null)}（沿用缓存，{sw.ElapsedMilliseconds}ms）");
                        return cachedResult with { Source = cached.Source, LsVersion = cached.LsVersion };
                    }
                    // 落空且出现过超时（强制刷新 2 秒、读缓存再 2 秒，最坏已耗 4 秒）：记下它，扫描阶段不再对
                    // 同一对端口与令牌问第二遍——同样的请求再发一次只是把等待时间翻倍。
                    // 快速失败（非 2xx、连接被拒）不在此列：重试只要几毫秒，还可能赶上服务刚起来的那一下。
                    if (cachedTimedOut) timedOutCached = cached;
                    _cachedLocalServer = null;
                }

                // 1. 查找是否有 language_server 进程
                var procs = System.Diagnostics.Process.GetProcessesByName("language_server");
                try
                {
                    if (procs.Length == 0)
                    {
                        Log.Info("provider", $"provider=gemini 本地通道未命中：无 language_server 进程（{sw.ElapsedMilliseconds}ms）");
                        return null;
                    }

                    // 2. hub 发现文件；顺手清掉已死 pid 的命令行缓存
                    var hubEntries = ReadHubDiscoveryEntries(HubDiscoveryDirectory);
                    var livePids = new HashSet<int>(procs.Select(p => p.Id));
                    _processTracker.RetainOnly(livePids);

                    // 3. 逐个进程取令牌与端口：令牌 命令行 > 环境变量 > 发现文件
                    var reasons = new List<string>();
                    foreach (var proc in procs)
                    {
                        var pid = proc.Id;
                        DateTime? startTimeUtc = null;
                        try { startTimeUtc = proc.StartTime.ToUniversalTime(); } catch { }

                        if (!_processTracker.TryGetKnown(pid, startTimeUtc, out var argvToken, out var cloudCodeEndpoint))
                        {
                            // 首次见到这个进程（或 pid 被复用）：读一次命令行。
                            // 官方客户端把额度后端钉在 --cloud_code_endpoint 上；探针查不通也要先记下，
                            // 让远程链路跟着它走。读不到只放弃这一轮的端点观察，不放弃这个进程：
                            // 环境变量与 hub 发现文件两条令牌来源都不依赖命令行（也不 Remember，下一轮重读）
                            try
                            {
                                _processTracker.Remember(pid, startTimeUtc, ReadProcessCommandLine(pid), out argvToken, out cloudCodeEndpoint);
                            }
                            catch (Exception ex)
                            {
                                argvToken = null;
                                cloudCodeEndpoint = null;
                                reasons.Add($"pid {pid} 读命令行失败（{ex.GetType().Name}）");
                            }
                        }
                        if (!string.IsNullOrEmpty(cloudCodeEndpoint)) NoteOfficialCloudCodeEndpoint(cloudCodeEndpoint);

                        string? environmentToken = null;
                        if (string.IsNullOrWhiteSpace(argvToken))
                        {
                            try { environmentToken = ReadProcessEnvironmentVariable(pid, LanguageServerCsrfEnvironmentKey); }
                            catch { }
                        }

                        var hubEntry = SelectHubDiscoveryEntry(hubEntries, pid, livePids.Contains);
                        var (csrfToken, source) = ResolveCsrfToken(argvToken, environmentToken, hubEntry);
                        if (csrfToken == null)
                        {
                            reasons.Add($"pid {pid} 取不到令牌");
                            continue;
                        }

                        // 令牌来自发现文件：端口直接用首选端口，不跑 netstat；否则照旧找监听端口
                        var ports = ResolvePorts(source, Array.Empty<int>(), hubEntry);
                        if (ports.Count == 0) ports = ResolvePorts(source, ListListeningPorts(pid), hubEntry);
                        if (ports.Count == 0)
                        {
                            reasons.Add($"pid {pid} 没有监听端口");
                            continue;
                        }
                        var preferredUseHttps = ResolvePreferredUseHttps(source, hubEntry);

                        foreach (var port in ports)
                        {
                            // 缓存探针刚因超时落空的同一端点：本轮不再问第二遍
                            if (IsJustTimedOutEndpoint(timedOutCached, port, csrfToken))
                            {
                                reasons.Add($"pid {pid} port {port} 缓存探针已超时，本轮不再重试");
                                continue;
                            }
                            var (result, missReason, _) = await TryQueryLocalLanguageServerAsync(
                                port, csrfToken, ct,
                                useHttps: preferredUseHttps ?? true,
                                allowHttpFallback: preferredUseHttps == null);
                            if (result != null)
                            {
                                var lsVersion = source == CsrfTokenSource.HubDiscovery ? hubEntry?.LsVersion : null;
                                _cachedLocalServer = new CachedLocalServer(port, csrfToken, source, lsVersion, result.UsedHttps);
                                var scheme = result.UsedHttps ? "https" : "http";
                                Log.Info("provider", $"provider=gemini 本地通道命中：port={port}（{scheme}），令牌来源={DescribeTokenSource(source)}{DescribeLsVersion(lsVersion)}，周窗缺失={YesNo(result.Weekly == null)}（{sw.ElapsedMilliseconds}ms）");
                                return result with { Source = source, LsVersion = lsVersion };
                            }
                            reasons.Add($"pid {pid} port {port} {missReason}");
                        }
                        if (ct.IsCancellationRequested) return null;
                    }

                    Log.Info("provider", $"provider=gemini 本地通道未命中：{string.Join("；", reasons)}（{sw.ElapsedMilliseconds}ms）");
                }
                finally
                {
                    foreach (var proc in procs) proc.Dispose();
                }
            }
            catch (Exception ex)
            {
                Log.Debug("provider", $"本地 Antigravity LanguageServer 探测失败: {ex.Message}");
            }
            return null;
        }

        internal static string LocalLanguageServerUrl(int port, bool useHttps = true) =>
            $"{(useHttps ? "https" : "http")}://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary";

        /// <summary>
        /// HTTPS 请求打到明文 HTTP 端口（2.42.0 只开 httpPort）时，.NET HttpClient 抛 TLS 握手异常。
        /// 仅这类协议/握手错误允许改走 http:// 重试；超时、连接被拒、取消都不回退。
        /// </summary>
        internal static bool ShouldFallbackToHttp(Exception ex)
        {
            if (ex is HttpRequestException hre && hre.HttpRequestError == HttpRequestError.SecureConnectionError)
                return true;
            for (var cur = ex; cur != null; cur = cur.InnerException)
            {
                if (cur is AuthenticationException) return true;
                if (cur is IOException ioe && ioe.InnerException is not SocketException) return true;
            }
            return false;
        }

        /// <summary>
        /// 向本地 language_server 查一次额度的生产包装：接上真实的 HTTP。返回 (结果, 未命中时的原因, 这次查询里是否出现过超时)。
        /// 非 2xx、连接失败、调用方取消都按未命中处理，不上抛（现状如此；取消后的远程请求会被同一个 ct 取消）。
        /// 第三个值只在未命中时有意义：调用方据此决定扫描阶段还要不要对同一端点再问一遍。
        /// </summary>
        private async Task<(LocalChannelResult? Result, string MissReason, bool TimedOut)> TryQueryLocalLanguageServerAsync(
            int port, string csrfToken, CancellationToken ct, bool useHttps = true, bool allowHttpFallback = false)
        {
            var miss = "查询无窗口";
            // HttpClient.Timeout 到点而调用方没有取消。读缓存命中时它也为真，但那时 Result 非空，调用方不看它
            var timedOut = false;
            try
            {
                var core = await QueryLocalLanguageServerWithSchemeFallbackAsync(port, csrfToken, useHttps, allowHttpFallback,
                    async (https, body, token) =>
                    {
                        // 每次请求都从「查询无窗口」起算：强制刷新超时后改读缓存时，别把上一下的「查询超时」带下来
                        miss = "查询无窗口";
                        using var req = new HttpRequestMessage(HttpMethod.Post, LocalLanguageServerUrl(port, https));
                        req.Headers.Add("x-codeium-csrf-token", csrfToken);
                        req.Content = new StringContent(body, System.Text.Encoding.UTF8, "application/json");

                        try
                        {
                            using var resp = await _localLanguageServerClient.SendAsync(req, token);
                            if (!resp.IsSuccessStatusCode)
                            {
                                miss = $"查询非 2xx（HTTP {(int)resp.StatusCode}）";
                                return null;
                            }
                            return await resp.Content.ReadAsStringAsync(token);
                        }
                        catch (OperationCanceledException) when (!token.IsCancellationRequested)
                        {
                            // HttpClient.Timeout 到点：交给核心改读缓存；这里先记下原因，读缓存也超时时别报成「查询无窗口」
                            miss = "查询超时";
                            timedOut = true;
                            throw;
                        }
                        catch (HttpRequestException ex)
                        {
                            miss = $"查询失败（{ex.GetType().Name}）";
                            throw;
                        }
                    }, ct, reason => miss = reason);
                if (core == null) return (null, miss, timedOut);

                var (fiveHour, weekly, scopedWeekly, warnings, fromCache, usedHttps) = core.Value;
                if (fromCache)
                    Log.Info("provider", $"provider=gemini 本地通道：port={port} 强制刷新超时，改读 language_server 的缓存后命中");
                // Source 与 LsVersion 由调用方按这一轮的取值过程补上
                return (new LocalChannelResult(fiveHour, weekly, scopedWeekly, warnings, CsrfTokenSource.None, null, fromCache, usedHttps), "", timedOut);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                return (null, "调用已取消", timedOut);
            }
            catch (Exception ex)
            {
                return (null, $"查询失败（{ex.GetType().Name}）", timedOut);
            }
        }

        /// <summary>
        /// 带 HTTPS→HTTP 协议回退的本地查询核心：未知端口协议（allowHttpFallback=true）时先走 HTTPS，
        /// 仅在遇到 TLS 握手错误时改走 HTTP（并在 HTTP 上保留超时读缓存逻辑）。
        /// </summary>
        internal static async Task<(TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly,
            IReadOnlyList<string> Warnings, bool FromCache, bool UsedHttps)?>
            QueryLocalLanguageServerWithSchemeFallbackAsync(int port, string csrfToken,
                bool useHttps, bool allowHttpFallback,
                Func<bool, string, CancellationToken, Task<string?>> post,
                CancellationToken ct, Action<string>? noteMiss = null)
        {
            var activeHttps = useHttps;
            Exception? tlsError = null;
            var core = await QueryLocalLanguageServerAsync(port, csrfToken, async (body, token) =>
            {
                try
                {
                    return await post(activeHttps, body, token);
                }
                catch (HttpRequestException ex) when (activeHttps && allowHttpFallback && ShouldFallbackToHttp(ex))
                {
                    tlsError = ex;
                    throw;
                }
            }, ct, noteMiss);

            if (core == null && tlsError != null && activeHttps && allowHttpFallback && !ct.IsCancellationRequested)
            {
                activeHttps = false;
                core = await QueryLocalLanguageServerAsync(port, csrfToken,
                    (body, token) => post(false, body, token), ct, noteMiss);
            }
            if (core == null) return null;
            var (fiveHour, weekly, scopedWeekly, warnings, fromCache) = core.Value;
            return (fiveHour, weekly, scopedWeekly, warnings, fromCache, activeHttps);
        }

        /// <summary>
        /// 向本地 language_server 查一次额度：先发 force_refresh: true；仅当这一下超时（调用方没有取消）时，
        /// 改发 force_refresh: false 读它自己的缓存——强制刷新要向 Google 现取，偶尔超过 2 秒，
        /// 这时退到远程链路反而更慢、更不全。其它失败（非 2xx、连接失败、调用方取消）不重试。
        /// 响应与远程链路过同一个解析器，也跑同一个判据自检：判据说有周额度而解析不出，随结果带一行 WARN。
        /// </summary>
        /// <param name="post">发请求体，返回响应体；非 2xx / 连接失败返回 null；超时抛 OperationCanceledException（调用方的 ct 未取消）</param>
        /// <param name="noteMiss">未命中原因的回调，只进日志，说法与 mac 的 queryLanguageServerQuotaWithReason 对齐。
        /// 只报核心自己知道的几种：令牌为空白 / 查询超时，读缓存也失败 / 响应不是 JSON；
        /// 非 2xx、连接失败、单次超时由 post 那一侧记，「查询无窗口」是调用方的默认值</param>
        internal static async Task<(TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly,
            IReadOnlyList<string> Warnings, bool FromCache)?>
            QueryLocalLanguageServerAsync(int port, string csrfToken,
                Func<string, CancellationToken, Task<string?>> post, CancellationToken ct, Action<string>? noteMiss = null)
        {
            if (string.IsNullOrWhiteSpace(csrfToken))
            {
                noteMiss?.Invoke("令牌为空白");
                return null;
            }

            string? body;
            var fromCache = false;
            try
            {
                body = await post("{\"force_refresh\": true}", ct);
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                try
                {
                    body = await post("{\"force_refresh\": false}", ct);
                    fromCache = true;
                }
                catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                {
                    noteMiss?.Invoke("查询超时，读缓存也失败");
                    return null;   // 读缓存也超时：算未命中
                }
                catch (HttpRequestException)
                {
                    noteMiss?.Invoke("查询超时，读缓存也失败");
                    return null;
                }
            }
            catch (HttpRequestException)
            {
                return null;
            }
            if (body == null) return null;

            (TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly) windows;
            try
            {
                windows = ParseGeminiGroupWindows(body);
            }
            catch (JsonException)
            {
                noteMiss?.Invoke("响应不是 JSON");
                return null;
            }
            if (windows.FiveHour == null && windows.Weekly == null && windows.ScopedWeekly == null) return null;

            var warnings = new List<string>();
            if (windows.Weekly == null && LooksLikeGeminiWeeklyPresent(body))
                warnings.Add($"gemini 本地 language_server（port={port}）的响应含周额度特征，但采纳的组里解析不出周桶（桶字段名可能已变，或周桶在别的组里）：groups=[{DescribeSummaryGroups(body)}]");
            return (windows.FiveHour, windows.Weekly, windows.ScopedWeekly, warnings, fromCache);
        }

        /// <summary>hub 发现文件所在目录：~/.gemini/antigravity/daemon。</summary>
        internal static string HubDiscoveryDirectory => Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".gemini", "antigravity", "daemon");

        /// <summary>
        /// 解析一份 hub 发现文件。pid 为正、csrfToken 非空白，且 httpsPort / httpPort 至少一个在 1～65535
        /// （出现但越界或非整数则整份作废）；2.42.0 起 httpsPort 为 0、仅提供 httpPort。
        /// </summary>
        internal static HubDiscoveryEntry? ParseHubDiscoveryJson(string json, DateTime lastWriteUtc)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                if (root.ValueKind != JsonValueKind.Object
                    || !TryReadInt(root, "pid", out var pid) || pid <= 0
                    || !root.TryGetProperty("csrfToken", out var tokenElement) || tokenElement.ValueKind != JsonValueKind.String)
                    return null;

                var csrfToken = tokenElement.GetString();
                if (string.IsNullOrWhiteSpace(csrfToken)) return null;

                if (!TryReadOptionalPort(root, "httpsPort", out var httpsPort)
                    || !TryReadOptionalPort(root, "httpPort", out var httpPort))
                    return null;

                string? lsVersion = root.TryGetProperty("lsVersion", out var versionElement) && versionElement.ValueKind == JsonValueKind.String
                    ? versionElement.GetString()
                    : null;
                var entry = new HubDiscoveryEntry(pid, httpsPort, httpPort, lsVersion, csrfToken, lastWriteUtc);
                return entry.TryGetPreferredEndpoint(out _, out _) ? entry : null;
            }
            catch (JsonException)
            {
                return null;
            }
        }

        /// <summary>读可选端口字段：缺失或 null 视为 0；存在时须为 0～65535 的整数，越界或类型不对返回 false。</summary>
        private static bool TryReadOptionalPort(JsonElement parent, string name, out int port)
        {
            port = 0;
            if (!parent.TryGetProperty(name, out var element) || element.ValueKind == JsonValueKind.Null)
                return true;
            return element.ValueKind == JsonValueKind.Number
                && element.TryGetInt32(out port)
                && port >= 0 && port <= 65535;
        }

        /// <summary>只认 JSON 数值（且须为整数）。pid、端口写成字符串的文件按无效处理，与 mac 端 jsonInt 同口径。</summary>
        private static bool TryReadInt(JsonElement parent, string name, out int value)
        {
            value = 0;
            return parent.TryGetProperty(name, out var element)
                && element.ValueKind == JsonValueKind.Number
                && element.TryGetInt32(out value);
        }

        /// <summary>读 dir 下全部 hub_*.json。单个文件损坏或读不了就跳过；目录不存在返回空。</summary>
        internal static IReadOnlyList<HubDiscoveryEntry> ReadHubDiscoveryEntries(string dir)
        {
            var entries = new List<HubDiscoveryEntry>();
            string[] files;
            try
            {
                files = Directory.GetFiles(dir, "hub_*.json");
            }
            catch (Exception ex)
            {
                Log.Debug("provider", $"读取 hub 发现目录失败: {ex.Message}");
                return entries;
            }

            foreach (var file in files)
            {
                try
                {
                    var entry = ParseHubDiscoveryJson(File.ReadAllText(file), File.GetLastWriteTimeUtc(file));
                    if (entry != null) entries.Add(entry.Value);
                }
                catch (Exception ex)
                {
                    // 被占用、刚被删掉、读到一半：跳过这一份
                    Log.Debug("provider", $"跳过读不了的 hub 发现文件 {Path.GetFileName(file)}: {ex.GetType().Name}");
                }
            }
            return entries;
        }

        /// <summary>
        /// 从发现记录里挑出可用于 pid 的那一条。isLiveLanguageServer 给出「当前存活且进程名是 language_server」的 pid 集合：
        /// 发现文件靠 pid 匹配，而 pid 会被别的进程复用（本机 81 份文件里 7 个 pid 存活、只有 1 个真是 language_server），
        /// 所以 pid 不在那个集合里就不选。同一个 pid 有多份文件时取修改时间最新的。
        /// </summary>
        internal static HubDiscoveryEntry? SelectHubDiscoveryEntry(
            IEnumerable<HubDiscoveryEntry> entries, int pid, Func<int, bool> isLiveLanguageServer)
        {
            if (!isLiveLanguageServer(pid)) return null;

            HubDiscoveryEntry? newest = null;
            foreach (var entry in entries)
            {
                if (entry.Pid != pid) continue;
                if (string.IsNullOrWhiteSpace(entry.CsrfToken) || !entry.TryGetPreferredEndpoint(out _, out _)) continue;
                if (newest == null || entry.LastWriteUtc > newest.Value.LastWriteUtc) newest = entry;
            }
            return newest;
        }

        /// <summary>
        /// CSRF token 的来源优先级：命令行 --csrf_token &gt; 环境变量 ANTIGRAVITY_SERVER_CSRF_TOKEN &gt; hub 发现文件。
        /// 前两个与进程绑定，发现文件靠 pid 匹配（pid 可能被复用），所以排最后；旧版本客户端的行为不变。
        /// 有效性一律按非空白判定：环境变量取到的是空串而不是 null 时，不能挡住发现文件。
        /// </summary>
        internal static (string? Token, CsrfTokenSource Source) ResolveCsrfToken(
            string? argvToken, string? environmentToken, HubDiscoveryEntry? hubEntry)
        {
            if (!string.IsNullOrWhiteSpace(argvToken)) return (argvToken, CsrfTokenSource.Argv);
            if (!string.IsNullOrWhiteSpace(environmentToken)) return (environmentToken, CsrfTokenSource.Environment);
            if (hubEntry != null && !string.IsNullOrWhiteSpace(hubEntry.Value.CsrfToken))
                return (hubEntry.Value.CsrfToken, CsrfTokenSource.HubDiscovery);
            return (null, CsrfTokenSource.None);
        }

        /// <summary>令牌来自发现文件时端口就是它的首选端口（httpsPort 优先，否则 httpPort，不再跑 netstat）；否则用枚举到的监听端口。</summary>
        internal static IReadOnlyList<int> ResolvePorts(
            CsrfTokenSource source, IReadOnlyList<int> listeningPorts, HubDiscoveryEntry? hubEntry)
        {
            if (source != CsrfTokenSource.HubDiscovery) return listeningPorts;
            return hubEntry is { } hub && hub.TryGetPreferredEndpoint(out var port, out _)
                ? new[] { port }
                : Array.Empty<int>();
        }

        /// <summary>令牌来自发现文件时已知端口协议（true=HTTPS、false=仅 HTTP）；否则为 null，查询时先 HTTPS、TLS 握手失败再退 HTTP。</summary>
        internal static bool? ResolvePreferredUseHttps(CsrfTokenSource source, HubDiscoveryEntry? hubEntry)
        {
            if (source != CsrfTokenSource.HubDiscovery) return null;
            return hubEntry is { } hub && hub.TryGetPreferredEndpoint(out _, out var useHttps)
                ? useHttps
                : null;
        }

        internal static string DescribeTokenSource(CsrfTokenSource source) => source switch
        {
            CsrfTokenSource.Argv => "argv",
            CsrfTokenSource.Environment => "环境变量",
            CsrfTokenSource.HubDiscovery => "hub 发现文件",
            _ => "无",
        };

        // lsVersion 只进日志（「令牌来源=hub 发现文件，lsVersion=2.38.0」），不参与任何决策
        private static string DescribeLsVersion(string? lsVersion) => string.IsNullOrEmpty(lsVersion) ? "" : $"，lsVersion={lsVersion}";

        /// <summary>netstat -ano 里该 pid 监听的 TCP 端口。令牌来自命令行或环境变量时用它找 Connect-RPC 端口。</summary>
        private static List<int> ListListeningPorts(int pid)
        {
            var ports = new List<int>();
            try
            {
                using var p = new System.Diagnostics.Process();
                p.StartInfo.FileName = "netstat";
                p.StartInfo.Arguments = "-ano -p tcp";
                p.StartInfo.UseShellExecute = false;
                p.StartInfo.RedirectStandardOutput = true;
                p.StartInfo.CreateNoWindow = true;
                p.Start();
                var output = p.StandardOutput.ReadToEnd();
                p.WaitForExit(1500);

                foreach (var line in output.Split('\n'))
                {
                    if (line.Contains("LISTENING") && line.TrimEnd().EndsWith($" {pid}"))
                    {
                        var parts = System.Text.RegularExpressions.Regex.Split(line.Trim(), @"\s+");
                        if (parts.Length >= 2)
                        {
                            var addr = parts[1];
                            var lastColon = addr.LastIndexOf(':');
                            if (lastColon >= 0 && int.TryParse(addr[(lastColon + 1)..], out var port) && !ports.Contains(port))
                            {
                                ports.Add(port);
                            }
                        }
                    }
                }
            }
            catch { }
            return ports;
        }

        private static string ReadProcessCommandLine(int pid)
        {
            using var p = new System.Diagnostics.Process();
            p.StartInfo.FileName = "powershell";
            p.StartInfo.Arguments = $"-NoProfile -NonInteractive -Command \"(Get-CimInstance Win32_Process -Filter 'ProcessId = {pid}').CommandLine\"";
            p.StartInfo.UseShellExecute = false;
            p.StartInfo.RedirectStandardOutput = true;
            p.StartInfo.CreateNoWindow = true;
            p.Start();
            var cmdLine = p.StandardOutput.ReadToEnd();
            p.WaitForExit(1000);
            return cmdLine;
        }

        /// <summary>`--flag value` 与 `--flag=value` 两种写法都认；值须匹配 <paramref name="valuePattern"/>，
        /// `--flag_xxx` 这类更长的参数名不算命中。</summary>
        internal static string? MatchCommandFlag(string? commandLine, string flag, string valuePattern)
        {
            if (string.IsNullOrEmpty(commandLine)) return null;
            var match = System.Text.RegularExpressions.Regex.Match(
                commandLine, System.Text.RegularExpressions.Regex.Escape(flag) + @"(?:[=\s]+)(" + valuePattern + ")");
            return match.Success ? match.Groups[1].Value : null;
        }

        // ---- 读另一个进程的环境变量 ----
        // 新版 language_server 不再从命令行读 CSRF token（WMI 对所有用户可见），改读环境变量。
        // 环境块在目标进程的 PEB 里：NtQueryInformationProcess 取 PEB → ProcessParameters →
        // Environment 指针，再 ReadProcessMemory。只支持 64 位目标（Antigravity 的
        // language_server 没有 32 位版本）；任何一步失败都返回 null，调用方照常退回远程链路。
        internal const string LanguageServerCsrfEnvironmentKey = "ANTIGRAVITY_SERVER_CSRF_TOKEN";

        private const uint PROCESS_QUERY_INFORMATION = 0x0400;
        private const uint PROCESS_VM_READ = 0x0010;
        // x64 与 ARM64 在这两处的布局一致
        private const int ProcessParametersOffset = 0x20;
        private const int EnvironmentOffset = 0x80;

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_BASIC_INFORMATION
        {
            public IntPtr Reserved1;
            public IntPtr PebBaseAddress;
            public IntPtr Reserved2_0;
            public IntPtr Reserved2_1;
            public IntPtr UniqueProcessId;
            public IntPtr Reserved3;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint desiredAccess, bool inheritHandle, int processId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr lpBaseAddress, [Out] byte[] lpBuffer, IntPtr nSize, out IntPtr lpNumberOfBytesRead);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool IsWow64Process(IntPtr hProcess, [MarshalAs(UnmanagedType.Bool)] out bool wow64Process);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseHandle(IntPtr hObject);

        [DllImport("ntdll.dll")]
        private static extern int NtQueryInformationProcess(IntPtr processHandle, int processInformationClass,
            ref PROCESS_BASIC_INFORMATION processInformation, int processInformationLength, out int returnLength);

        /// <summary>读另一个进程的环境变量；拿不到就返回 null。</summary>
        internal static string? ReadProcessEnvironmentVariable(int pid, string key)
        {
            // 下面的偏移量只对「64 位进程读 64 位目标」这一种布局成立
            if (!Environment.Is64BitProcess) return null;

            var handle = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, false, pid);
            if (handle == IntPtr.Zero) return null;
            try
            {
                if (!IsWow64Process(handle, out var wow64) || wow64) return null;

                var info = new PROCESS_BASIC_INFORMATION();
                var status = NtQueryInformationProcess(handle, 0, ref info, Marshal.SizeOf<PROCESS_BASIC_INFORMATION>(), out _);
                if (status != 0 || !TryReadPointer(handle, info.PebBaseAddress + ProcessParametersOffset, out var parameters)) return null;
                if (!TryReadPointer(handle, parameters + EnvironmentOffset, out var environment) || environment == IntPtr.Zero) return null;
                if (!TryReadEnvironmentBlock(handle, environment, out var block)) return null;
                return FindEnvironmentVariable(block, key);
            }
            finally
            {
                CloseHandle(handle);
            }
        }

        private static bool TryReadPointer(IntPtr handle, IntPtr address, out IntPtr value)
        {
            var buffer = new byte[IntPtr.Size];
            value = IntPtr.Zero;
            if (!ReadProcessMemory(handle, address, buffer, (IntPtr)buffer.Length, out var read) || read != (IntPtr)buffer.Length) return false;
            value = IntPtr.Size == 8 ? (IntPtr)BitConverter.ToInt64(buffer, 0) : (IntPtr)BitConverter.ToInt32(buffer, 0);
            return true;
        }

        /// <summary>按块读环境块（UTF-16，以连续两个 NUL 结尾），最多读 64KB，读到结尾或不可读的页为止。</summary>
        private static bool TryReadEnvironmentBlock(IntPtr handle, IntPtr address, out string block)
        {
            const int maxBytes = 64 * 1024;
            var bytes = new byte[maxBytes];
            var total = 0;
            while (total < bytes.Length)
            {
                if (!TryReadChunk(handle, address + total, Math.Min(4096, bytes.Length - total), out var chunk) || chunk.Length == 0) break;
                Buffer.BlockCopy(chunk, 0, bytes, total, chunk.Length);
                var from = total;
                total += chunk.Length;
                if (HasBlockTerminator(bytes, from, total)) break;
            }

            block = total > 0 ? Encoding.Unicode.GetString(bytes, 0, total) : "";
            return total > 0;
        }

        /// <summary>读一块；整块跨到不可读的页会整块失败，那就对半缩小再试，最小 16 字节。</summary>
        private static bool TryReadChunk(IntPtr handle, IntPtr address, int size, out byte[] chunk)
        {
            for (var attempt = size; attempt >= 16; attempt /= 2)
            {
                var buffer = new byte[attempt];
                if (ReadProcessMemory(handle, address, buffer, (IntPtr)attempt, out var read) && read.ToInt64() > 0)
                {
                    var count = (int)Math.Min(read.ToInt64(), attempt);
                    chunk = count == attempt ? buffer : buffer[..count];
                    return true;
                }
            }
            chunk = Array.Empty<byte>();
            return false;
        }

        /// <summary>环境块末尾的连续两个 NUL（UTF-16 下是 4 个零字节）。</summary>
        internal static bool HasBlockTerminator(byte[] bytes, int from, int to)
        {
            for (var i = Math.Max(0, from) & ~1; i + 4 <= to; i += 2)
            {
                if (bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 0) return true;
            }
            return false;
        }

        /// <summary>环境块按 NUL 分条、每条 KEY=VALUE；变量名不分大小写。</summary>
        internal static string? FindEnvironmentVariable(string block, string key)
        {
            var prefix = key + "=";
            foreach (var entry in block.Split('\0'))
            {
                if (entry.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) return entry[prefix.Length..];
            }
            return null;
        }

        /// <summary>
        /// 凭证优先级：**TokenBar 自己的 Google 登录**（`geminiOwnRefreshToken`）> 凭据管理器
        /// `gemini:antigravity` 条目 > `~/.gemini` 文件 > 设置里的快照 refresh_token。
        /// 自有登录走通时完全不碰外来凭证——Antigravity 重登轮换 token 与它无关。
        /// 返回值带上本轮用到的 refresh_token，调用方据此落快照；自有路径恒为 null
        /// （自有 token 已在自己的凭据条目里，交出去只会覆盖掉 Antigravity 的快照）。
        /// </summary>
        /// <returns>末尾的 WeeklyUnavailable：这一轮没拿到周额度（返回的周窗为 null），不分数据来自本地通道还是远程链路。
        /// 调用方据此在卡片上提示，免得「只有 5 小时窗」的结果冒充完整结果。</returns>
        public async Task<(TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly, string? Account, string? RefreshToken, bool WeeklyUnavailable)> FetchQuotaAsync(
            string? token, string? storedRefreshToken = null, CancellationToken ct = default)
        {
            // 优先尝试本地正在运行的 Antigravity LanguageServer：
            // 当用户打开 Antigravity IDE 时，本地服务直接持有最全且权威的实时额度（含 Gemini 4 Argon），
            // 且无需消耗网络与令牌刷新，零延迟。
            var localQuota = await FetchLocalAntigravityQuotaAsync(ct);
            if (localQuota != null)
            {
                foreach (var line in localQuota.Warnings) Log.Warn("provider", line);
                var localCfg = ReadLocalGeminiConfig(storedRefreshToken);
                var acc = localCfg.Account ?? (LocalizationManager.Instance.IsChinese ? "Antigravity 本地" : "Antigravity Local");
                return (localQuota.FiveHour, localQuota.Weekly, localQuota.ScopedWeekly, acc, localCfg.RefreshToken ?? storedRefreshToken, localQuota.Weekly == null);
            }

            var own = await LoadOwnRefreshTokenAsync();
            if (!string.IsNullOrEmpty(own))
            {
                try
                {
                    var (outcome, account) = await FetchQuotaWithOwnCredentialAsync(own!, ct);
                    return (outcome.FiveHour, outcome.Weekly, outcome.ScopedWeekly, account, null, outcome.WeeklyMissing);
                }
                catch (GeminiCredentialException ex) when (ex.Stage == GeminiCredentialStage.OwnLoginRevoked)
                {
                    ClearOwnRefreshToken();
                    // 落到下面的本地链路；若本地链路也失败，最终错误按它的阶段报
                }
            }

            var local = ReadLocalGeminiConfig(storedRefreshToken);
            var refreshToken = local.RefreshToken;
            var detectedAccount = local.Account;

            // Resolve an access token: cached refresh result > valid local token > explicit setting (if valid) > refreshed.
            string accessToken;
            string? cached;
            lock (_staticStateLock)
            {
                // token 与 expiry 必须成对读，否则并发刷新时可能拿到「旧 token 配新 expiry」
                cached = (_cachedAccessToken != null && DateTime.UtcNow < _cachedAccessTokenExpiryUtc) ? _cachedAccessToken : null;
            }
            if (cached != null)
            {
                accessToken = cached;
            }
            else if (!string.IsNullOrWhiteSpace(local.Token) && local.Expiry != null && local.Expiry > DateTime.Now.AddMinutes(2))
            {
                accessToken = local.Token!;
            }
            else if (!string.IsNullOrWhiteSpace(token) && (local.Expiry == null || local.Expiry > DateTime.Now.AddMinutes(2)))
            {
                accessToken = token!;
            }
            else if (!string.IsNullOrWhiteSpace(refreshToken))
            {
                accessToken = await RequireRefreshedTokenAsync(refreshToken!, GeminiCredentialStage.RefreshTokenDead, ct);
            }
            else if (!string.IsNullOrWhiteSpace(token ?? local.Token))
            {
                // No expiry info and no refresh token: try it, auth errors surface a clear message below.
                accessToken = (token ?? local.Token)!;
            }
            else
            {
                throw new GeminiCredentialException(GeminiCredentialStage.NoCredentials);
            }

            var remote = await FetchQuotaWithAuthRetryAsync(accessToken, refreshToken, ct);

            if (string.IsNullOrEmpty(detectedAccount))
            {
                detectedAccount = await FetchUserInfoAsync(accessToken, ct);
            }

            return (remote.FiveHour, remote.Weekly, remote.ScopedWeekly, detectedAccount ?? (LocalizationManager.Instance.IsChinese ? "Google 账号" : "Google Account"), refreshToken, remote.WeeklyMissing);
        }

        /// <summary>
        /// 自有登录凭证的完整路径：刷新 → 配额 → 账号。invalid_grant 抛 OwnLoginRevoked，
        /// 由 FetchQuotaAsync 捕获后清掉自有凭证并当场落到旧链路。
        /// </summary>
        private async Task<(RemoteQuotaOutcome Outcome, string? Account)> FetchQuotaWithOwnCredentialAsync(string refreshToken, CancellationToken ct)
        {
            string accessToken;
            string? cached;
            lock (_staticStateLock)
            {
                cached = (_cachedAccessToken != null && DateTime.UtcNow < _cachedAccessTokenExpiryUtc) ? _cachedAccessToken : null;
            }
            accessToken = cached ?? await RequireRefreshedTokenAsync(refreshToken, GeminiCredentialStage.OwnLoginRevoked, ct);

            try
            {
                var outcome = await FetchAntigravityQuotaCoreAsync(accessToken, ct);
                return (outcome, await OwnAccountDisplayAsync(accessToken, ct));
            }
            catch (QuotaAuthException)
            {
                // 缓存的 token 刚好跨过过期线：强制刷新一次再试；仍被拒才判 quotaRejected。
                lock (_staticStateLock)
                {
                    _cachedAccessToken = null;
                    _cachedAccessTokenExpiryUtc = DateTime.MinValue;
                }
                var refreshed = await RequireRefreshedTokenAsync(refreshToken, GeminiCredentialStage.OwnLoginRevoked, ct);
                try
                {
                    var outcome = await FetchAntigravityQuotaCoreAsync(refreshed, ct);
                    return (outcome, await OwnAccountDisplayAsync(refreshed, ct));
                }
                catch (QuotaAuthException)
                {
                    throw new GeminiCredentialException(GeminiCredentialStage.QuotaRejected);
                }
            }
        }

        private async Task<string> OwnAccountDisplayAsync(string accessToken, CancellationToken ct)
        {
            if (string.IsNullOrEmpty(_ownAccountHint))
            {
                var fetched = await FetchUserInfoAsync(accessToken, ct);
                if (!string.IsNullOrEmpty(fetched)) _ownAccountHint = fetched;
            }
            return !string.IsNullOrEmpty(_ownAccountHint)
                ? _ownAccountHint!
                : (LocalizationManager.Instance.IsChinese ? "Google 账号" : "Google Account");
        }

        /// <summary>Fetches quota; on auth rejection refreshes the token (when possible) and retries once.</summary>
        private async Task<RemoteQuotaOutcome> FetchQuotaWithAuthRetryAsync(string accessToken, string? refreshToken, CancellationToken ct)
        {
            try
            {
                return await FetchAntigravityQuotaCoreAsync(accessToken, ct);
            }
            catch (QuotaAuthException)
            {
                if (string.IsNullOrWhiteSpace(refreshToken))
                    throw new GeminiCredentialException(GeminiCredentialStage.QuotaRejected);
                var refreshed = await RequireRefreshedTokenAsync(refreshToken!, GeminiCredentialStage.RefreshTokenDead, ct);
                try
                {
                    return await FetchAntigravityQuotaCoreAsync(refreshed, ct);
                }
                catch (QuotaAuthException)
                {
                    throw new GeminiCredentialException(GeminiCredentialStage.QuotaRejected);
                }
            }
        }

        /// <summary>
        /// Exchanges the stored refresh_token for a fresh access token. Tries every discovered
        /// OAuth client pair until one is accepted (the binaries contain more than one client),
        /// then caches the working pair for the session.
        /// </summary>
        private async Task<TokenRefreshResult> RefreshAntigravityTokenResultAsync(string refreshToken, CancellationToken ct)
        {
            // 设置页「测试连接」与定时轮次可能并发进入（前者绕过刷新闸门），
            // 串行化整个刷新流程，防止两个线程同时跑候选循环、互相踩踏静态缓存。
            await _tokenRefreshSemaphore.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                lock (_staticStateLock)
                {
                    // 双重检查：等锁期间另一个线程可能刚刚刷新成功
                    if (_cachedAccessToken != null && DateTime.UtcNow < _cachedAccessTokenExpiryUtc)
                        return new TokenRefreshResult(TokenRefreshOutcomeKind.Success, _cachedAccessToken);

                    if (_lastTokenRefreshFailureUtc is DateTime lastFailure
                        && DateTime.UtcNow - lastFailure < TokenRefreshCooldown)
                    {
                        Log.Info("provider", "gemini token 刷新处于冷却期，跳过本轮");
                        return new TokenRefreshResult(TokenRefreshOutcomeKind.Cooldown);
                    }
                }

                var candidates = GetAntigravityClientCandidates();
                // ToList 物化成快照：循环体内成功时会 Remove/Insert 修改 _antigravityClientCandidates
                // （candidates 就是它的同一个引用），而 Take 是延迟求值、包装原 List 的迭代器。
                var trialList = candidates.Take(TokenClientCandidateLimit).ToList();
                if (trialList.Count == 0)
                    return new TokenRefreshResult(TokenRefreshOutcomeKind.NoCandidates);

                var sawInvalidGrant = false;
                var sawClientRejection = false;
                var sawTransportError = false;
                string? lastDetail = null;

                // 整个候选循环的硬预算：任何一个候选慢下来都不能让整轮刷新失控
                var budget = System.Diagnostics.Stopwatch.StartNew();

                foreach (var client in trialList)
                {
                    if (budget.Elapsed > TokenRefreshBudget)
                    {
                        Log.Error("provider", $"gemini token 刷新超出 {TokenRefreshBudget.TotalSeconds:F0}s 预算，放弃剩余候选");
                        break;
                    }

                    string body;
                    int status;
                    try
                    {
                        using var resp = await Http.Shared.PostAsync("https://oauth2.googleapis.com/token",
                            new FormUrlEncodedContent(new[]
                            {
                                new System.Collections.Generic.KeyValuePair<string, string>("client_id", client.Id),
                                new System.Collections.Generic.KeyValuePair<string, string>("client_secret", client.Secret),
                                new System.Collections.Generic.KeyValuePair<string, string>("grant_type", "refresh_token"),
                                new System.Collections.Generic.KeyValuePair<string, string>("refresh_token", refreshToken)
                            }), ct).ConfigureAwait(false);
                        body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                        status = (int)resp.StatusCode;
                    }
                    catch (OperationCanceledException) when (ct.IsCancellationRequested)
                    {
                        throw;
                    }
                    catch (Exception ex)
                    {
                        sawTransportError = true;
                        lastDetail = ex.Message;
                        continue;
                    }

                    if (status == 200)
                    {
                        string? newToken;
                        int expiresIn;
                        try
                        {
                            using var doc = JsonDocument.Parse(body);
                            newToken = doc.RootElement.TryGetProperty("access_token", out var at) ? at.GetString() : null;
                            expiresIn = doc.RootElement.TryGetProperty("expires_in", out var ei) && ei.ValueKind == JsonValueKind.Number && ei.TryGetInt32(out var secs)
                                ? secs : 3600;
                        }
                        catch (JsonException)
                        {
                            newToken = null;
                            expiresIn = 3600;
                        }
                        if (!string.IsNullOrEmpty(newToken))
                        {
                            // Cache the working pair first so later refreshes skip the trial-and-error.
                            lock (_staticStateLock)
                            {
                                _antigravityClientCandidates?.Remove(client);
                                _antigravityClientCandidates?.Insert(0, client);
                                _cachedAccessToken = newToken;
                                _cachedAccessTokenExpiryUtc = DateTime.UtcNow.AddSeconds(Math.Max(60, expiresIn - 120));
                                _lastTokenRefreshFailureUtc = null;
                            }
                            return new TokenRefreshResult(TokenRefreshOutcomeKind.Success, newToken);
                        }
                        lastDetail = LocalizationManager.Instance.IsChinese ? "响应缺少 access_token" : "missing access_token";
                        continue;
                    }

                    // 非 200：解析错误体区分「凭证死了」「配对错了」。invalid_grant 是 refresh_token
                    // 级的判决（已被轮换/吊销），换候选也救不回来，但仍让循环跑完——万一有别的
                    // client 真的认它；invalid_client / unauthorized_client 只是当前配对不对。
                    var code = ParseTokenErrorCode(body);
                    lastDetail = code == null ? $"{status}" : $"{status} {code}";
                    if (code == "invalid_grant") sawInvalidGrant = true;
                    if (code == "invalid_client" || code == "unauthorized_client") sawClientRejection = true;
                    Log.Error("provider", $"gemini token 刷新候选被拒 status={status} code={code ?? "unknown"}");
                }

                lock (_staticStateLock)
                {
                    _lastTokenRefreshFailureUtc = DateTime.UtcNow;
                }

                if (sawInvalidGrant)
                {
                    Log.Error("provider", "gemini token 刷新失败：refresh_token 已被判 invalid_grant（被轮换或吊销）");
                    return new TokenRefreshResult(TokenRefreshOutcomeKind.InvalidGrant);
                }
                if (sawClientRejection && !sawTransportError)
                {
                    Log.Error("provider", "gemini token 刷新失败：全部候选的 id/secret 配不上（Antigravity 组件更新过）");
                    return new TokenRefreshResult(TokenRefreshOutcomeKind.ClientMismatch);
                }
                Log.Error("provider", $"gemini token 刷新失败：所有候选都没能换到 access token（最后细节：{lastDetail ?? "无"}）");
                return new TokenRefreshResult(TokenRefreshOutcomeKind.Unreachable);
            }
            finally
            {
                _tokenRefreshSemaphore.Release();
            }
        }

        /// <summary>从 Google token 端点的错误响应体里取 OAuth error code。纯函数，供单测。</summary>
        internal static string? ParseTokenErrorCode(string body)
        {
            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.TryGetProperty("error", out var err))
                {
                    if (err.ValueKind == JsonValueKind.String)
                        return err.GetString();
                    if (err.ValueKind == JsonValueKind.Object &&
                        err.TryGetProperty("code", out var codeProp) && codeProp.ValueKind == JsonValueKind.String)
                        return codeProp.GetString();
                }
            }
            catch (JsonException)
            {
            }
            return null;
        }

        /// <summary>
        /// 刷新并保证拿到 access token；失败按阶段抛 <see cref="GeminiCredentialException"/>。
        /// invalid_grant 对外来凭证与自有登录的意义不同（前者=建议自有登录，后者=清掉回退），由调用方指定。
        /// </summary>
        private async Task<string> RequireRefreshedTokenAsync(string refreshToken, GeminiCredentialStage invalidGrantStage, CancellationToken ct)
        {
            var result = await RefreshAntigravityTokenResultAsync(refreshToken, ct);
            return result.Kind switch
            {
                TokenRefreshOutcomeKind.Success => result.AccessToken!,
                TokenRefreshOutcomeKind.InvalidGrant => throw new GeminiCredentialException(invalidGrantStage),
                TokenRefreshOutcomeKind.ClientMismatch => throw new GeminiCredentialException(GeminiCredentialStage.ClientMismatch),
                TokenRefreshOutcomeKind.Cooldown => throw new GeminiCredentialException(GeminiCredentialStage.RefreshTokenCooldown),
                TokenRefreshOutcomeKind.NoCandidates => throw new GeminiCredentialException(GeminiCredentialStage.NoCredentials),
                _ => throw new GeminiCredentialException(GeminiCredentialStage.TokenRefreshUnreachable),
            };
        }

        // MARK: - 自有 Google 登录实现

        /// <summary>读取自有登录凭证。凭据管理器暂时读不到时不置 loaded——下一轮刷新自然重试。</summary>
        public async Task<string?> LoadOwnRefreshTokenAsync()
        {
            lock (_ownStateLock)
            {
                if (_ownRefreshTokenLoaded) return _ownRefreshTokenCache;
            }
            var lookup = await Task.Run(() => CredentialSecretStore.Instance.Lookup(OwnRefreshTokenKey));
            lock (_ownStateLock)
            {
                switch (lookup.Kind)
                {
                    case SecretLookupKind.Found:
                        _ownRefreshTokenCache = lookup.Value;
                        _ownRefreshTokenLoaded = true;
                        break;
                    case SecretLookupKind.Absent:
                        _ownRefreshTokenCache = null;
                        _ownRefreshTokenLoaded = true;
                        break;
                        // Unavailable：不置 loaded，本轮按「没有」处理，下轮重试
                }
                return _ownRefreshTokenCache;
            }
        }

        /// <summary>自有登录是否处于有效状态（设置页展示 / 失效后自愈用）</summary>
        public async Task<bool> HasOwnLoginAsync() => !string.IsNullOrEmpty(await LoadOwnRefreshTokenAsync());

        /// <summary>自有凭证被 Google 判失效时就地清掉；条目删除失败只记日志（内存已清，下次登录会覆盖）。</summary>
        private void ClearOwnRefreshToken()
        {
            lock (_ownStateLock)
            {
                _ownRefreshTokenCache = null;
                _ownRefreshTokenLoaded = true;
            }
            _ = Task.Run(() =>
            {
                try
                {
                    if (!CredentialSecretStore.Instance.Delete(OwnRefreshTokenKey))
                        Log.Warn("provider", "gemini 自有登录凭据条目删除失败");
                }
                catch (Exception ex)
                {
                    Log.Warn("provider", $"gemini 自有登录凭据条目删除异常: {ex.Message}");
                }
            });
        }

        /// <summary>「退出登录」：清自有凭证与账号提示，回到本地 Antigravity 凭证链路。</summary>
        public async Task ClearOwnLoginAsync()
        {
            lock (_ownStateLock)
            {
                _ownRefreshTokenCache = null;
                _ownRefreshTokenLoaded = true;
                _ownAccountHint = null;
            }
            await Task.Run(() => CredentialSecretStore.Instance.Delete(OwnRefreshTokenKey));
        }

        public sealed record GoogleLoginPlan(string AuthorizeUrl, int RedirectPort);

        /// <summary>与 Antigravity 凭证完全相同的 scope 集合（从 agy 刷出的 token 实测得到），
        /// 保证自有登录换出的 access token 对配额接口有同等权限。</summary>
        internal static readonly string[] LoginScopes =
        {
            "openid",
            "https://www.googleapis.com/auth/userinfo.email",
            "https://www.googleapis.com/auth/userinfo.profile",
            "https://www.googleapis.com/auth/cloud-platform",
            "https://www.googleapis.com/auth/cclog",
            "https://www.googleapis.com/auth/aicode",
            "https://www.googleapis.com/auth/experimentsandconfigs",
        };

        /// <summary>探测专用：禁用自动重定向，只看授权端点 302 的 Location 头（几百字节）。
        /// Http.Shared 会自动跟随到 ~800KB 的登录页/错误页，探测用它太浪费。</summary>
        private static readonly HttpClient ProbeClient = new(new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            ConnectTimeout = TimeSpan.FromSeconds(10),
        })
        { Timeout = TimeSpan.FromSeconds(15) };

        /// <summary>拼授权页 URL。探测与真实登录必须用完全相同的参数（含端口），行为才一致。</summary>
        internal static string BuildGoogleAuthorizeUrl(string clientId, int port)
        {
            var items = new System.Collections.Generic.Dictionary<string, string>
            {
                ["client_id"] = clientId,
                ["redirect_uri"] = $"http://localhost:{port}",
                ["response_type"] = "code",
                ["scope"] = string.Join(" ", LoginScopes),
                // access_type=offline + prompt=consent 确保 Google 一定下发 refresh_token
                ["access_type"] = "offline",
                ["prompt"] = "consent",
            };
            var query = string.Join("&", items.Select(kv => $"{Uri.EscapeDataString(kv.Key)}={Uri.EscapeDataString(kv.Value)}"));
            return $"https://accounts.google.com/o/oauth2/v2/auth?{query}";
        }

        /// <summary>探测某个 client_id 请求 <see cref="LoginScopes"/> 时 Google 是否放行。
        /// restricted_client（scope 未在该 client 注册）时 Google 302 到 signin/oauth/error——
        /// 这正是「点登录弹 403 禁止访问」的页面；正常则 302 到 v3/signin/identifier 登录页。
        /// 返回 true=可用 / false=明确被拒；网络异常等判不了的情况按可用处理（保持旧行为，交给浏览器兜底）。</summary>
        private static async Task<bool> AuthorizeScopeAcceptedAsync(string clientId, int port, CancellationToken ct)
        {
            try
            {
                using var resp = await ProbeClient.GetAsync(BuildGoogleAuthorizeUrl(clientId, port), ct).ConfigureAwait(false);
                if ((int)resp.StatusCode is 301 or 302 or 303 or 307)
                {
                    var location = resp.Headers.Location?.ToString();
                    if (!string.IsNullOrEmpty(location))
                    {
                        var rejected = location.Contains("/signin/oauth/error", StringComparison.OrdinalIgnoreCase);
                        if (rejected)
                            Log.Info("provider", $"gemini 登录探测：client {clientId[..13]}… 被拒(重定向到错误页)");
                        return !rejected;
                    }
                    return true;
                }
                // 200 等其他状态：无 cookie 的裸请求理论上拿不到，按不拒绝处理
                return true;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                Log.Warn("provider", $"gemini 登录探测失败（按可用处理）: {ex.Message}");
                return true;
            }
        }

        /// <summary>构造授权页 URL（loopback 重定向，随机端口）。
        /// 候选按序探测：agy 二进制里嵌的多个 client 未必都注册了 aicode 这类受限 scope，
        /// 盲取第一个会在授权页弹 403 restricted_client（v1.7.5 实测）。全被拒/探测不了时退回第一个候选。
        /// 本地找不到任何 OAuth client 时返回 null。</summary>
        public async Task<GoogleLoginPlan?> PrepareGoogleLoginAsync(CancellationToken ct = default)
        {
            var candidates = GetAntigravityClientCandidates();
            if (candidates.Count == 0)
                return null;

            int port;
            lock (LoginPortRandom)
                port = LoginPortRandom.Next(21000, 60001);

            var client = candidates[0];
            var probedIds = new HashSet<string>();
            foreach (var c in candidates)
            {
                if (!probedIds.Add(c.Id))
                    continue; // 同 ID 只探一次（secret 不影响授权页）
                if (await AuthorizeScopeAcceptedAsync(c.Id, port, ct).ConfigureAwait(false))
                {
                    client = c;
                    break;
                }
            }
            _pendingLoginClient = client;
            return new GoogleLoginPlan(BuildGoogleAuthorizeUrl(client.Id, port), port);
        }

        /// <summary>用授权码换 token 并落库。`redirectPort` 必须与 <see cref="PrepareGoogleLoginAsync"/> 返回的一致。</summary>
        public async Task<(string Account, string RefreshToken)> ExchangeGoogleLoginCodeAsync(string code, int redirectPort, CancellationToken ct = default)
        {
            var client = _pendingLoginClient;
            if (client == null)
            {
                var candidates = GetAntigravityClientCandidates();
                if (candidates.Count > 0)
                    client = candidates[0];
            }
            if (client == null)
                throw new GeminiCredentialException(GeminiCredentialStage.NoCredentials);

            // 授权码只绑定 client_id，secret 不对时换同 ID 的其他候选重试即可：
            // 候选表是扫描出的 ID×secret 交叉乘积，排在真实配对前面的组合 secret 未必匹配。
            var trials = new List<(string Id, string Secret)> { client.Value };
            foreach (var c in GetAntigravityClientCandidates())
            {
                if (trials.Count >= 4)
                    break;
                if (c.Id == client.Value.Id && trials.All(t => t.Secret != c.Secret))
                    trials.Add(c);
            }
            var usedClient = client.Value;

            string body = "";
            var exchangeOk = false;
            foreach (var trial in trials)
            {
                using var resp = await Http.Shared.PostAsync("https://oauth2.googleapis.com/token",
                    new FormUrlEncodedContent(new[]
                    {
                        new System.Collections.Generic.KeyValuePair<string, string>("client_id", trial.Id),
                        new System.Collections.Generic.KeyValuePair<string, string>("client_secret", trial.Secret),
                        new System.Collections.Generic.KeyValuePair<string, string>("grant_type", "authorization_code"),
                        new System.Collections.Generic.KeyValuePair<string, string>("code", code),
                        new System.Collections.Generic.KeyValuePair<string, string>("redirect_uri", $"http://localhost:{redirectPort}")
                    }), ct).ConfigureAwait(false);
                body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                if (resp.IsSuccessStatusCode)
                {
                    exchangeOk = true;
                    usedClient = trial;
                    break;
                }
                var err = ParseTokenErrorCode(body);
                if (err != "invalid_client" && err != "unauthorized_client")
                    break; // invalid_grant 等其他错误换 secret 救不回来
                Log.Info("provider", $"gemini 登录 code 交换被拒({err})，同 ID 换 secret 重试");
            }

            string? refreshToken = null;
            string? accessToken = null;
            string? idToken = null;
            var expiresIn = 3600;
            if (exchangeOk)
            {
                try
                {
                    using var doc = JsonDocument.Parse(body);
                    if (doc.RootElement.TryGetProperty("refresh_token", out var rt) && rt.ValueKind == JsonValueKind.String)
                        refreshToken = rt.GetString();
                    if (doc.RootElement.TryGetProperty("access_token", out var at) && at.ValueKind == JsonValueKind.String)
                        accessToken = at.GetString();
                    if (doc.RootElement.TryGetProperty("id_token", out var idt) && idt.ValueKind == JsonValueKind.String)
                        idToken = idt.GetString();
                    if (doc.RootElement.TryGetProperty("expires_in", out var ei) && ei.ValueKind == JsonValueKind.Number && ei.TryGetInt32(out var secs))
                        expiresIn = secs;
                }
                catch (JsonException)
                {
                }
            }
            if (string.IsNullOrEmpty(refreshToken))
            {
                var detail = ParseTokenErrorCode(body) ?? "HTTP error";
                Log.Error("provider", $"provider=gemini Google 登录 code 交换失败: {detail}");
                throw new Exception(LocalizationManager.Instance.IsChinese
                    ? $"Google 登录 code 交换失败：{detail}，请重试"
                    : $"Google login code exchange failed: {detail}. Please retry");
            }

            _pendingLoginClient = null;
            lock (_staticStateLock)
            {
                // 交换成功说明这套配对可用，置顶让后续刷新跳过试错
                _antigravityClientCandidates?.Remove(usedClient);
                if (_antigravityClientCandidates != null)
                    _antigravityClientCandidates.Insert(0, usedClient);
                if (!string.IsNullOrEmpty(accessToken))
                {
                    _cachedAccessToken = accessToken;
                    _cachedAccessTokenExpiryUtc = DateTime.UtcNow.AddSeconds(Math.Max(60, expiresIn - 120));
                    _lastTokenRefreshFailureUtc = null;
                }
            }
            // 落自有凭据条目：以前只放内存，App 一重启自有登录就丢，又退回 Antigravity 链路。
            // 写失败也保留内存值（本次运行照常可用），只记 error，别为此让整个登录失败。
            var persisted = await Task.Run(() => CredentialSecretStore.Instance.Set(OwnRefreshTokenKey, refreshToken!));
            if (!persisted)
                Log.Error("provider", "provider=gemini 自有登录 refresh_token 写入凭据管理器失败，重启后需重新登录");
            lock (_ownStateLock)
            {
                _ownRefreshTokenCache = refreshToken;
                _ownRefreshTokenLoaded = true;
            }

            _ownAccountHint = EmailFromIdToken(idToken);
            if (string.IsNullOrEmpty(_ownAccountHint) && !string.IsNullOrEmpty(accessToken))
                _ownAccountHint = await FetchUserInfoAsync(accessToken!, ct);
            var account = !string.IsNullOrEmpty(_ownAccountHint)
                ? _ownAccountHint!
                : (LocalizationManager.Instance.IsChinese ? "Google 账号" : "Google Account");
            return (account, refreshToken!);
        }

        /// <summary>从 Google id_token（JWT）里解出 email。不做签名校验：token 是刚从 Google 的
        /// TLS 响应体里拿到的，这里只是展示账号，不是鉴权依据。纯函数，供单测。</summary>
        internal static string? EmailFromIdToken(string? idToken)
        {
            if (string.IsNullOrWhiteSpace(idToken))
                return null;
            var parts = idToken.Split('.');
            if (parts.Length != 3)
                return null;
            var b64 = parts[1].Replace('-', '+').Replace('_', '/');
            b64 = b64.PadRight(b64.Length + (4 - b64.Length % 4) % 4, '=');
            try
            {
                var json = System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(b64));
                using var doc = JsonDocument.Parse(json);
                return doc.RootElement.TryGetProperty("email", out var email) && email.ValueKind == JsonValueKind.String
                    ? email.GetString()
                    : null;
            }
            catch (Exception ex)
            {
                Log.Warn("provider", $"解析 id_token 失败: {ex.Message}");
                return null;
            }
        }

        /// <summary>等待 Google 重定向回 localhost 拿授权码（一次性监听，5 分钟预算）。
        /// 超时抛带本地化消息的异常；用户在浏览器取消/拒绝时同样抛异常。</summary>
        public static async Task<string> WaitForGoogleLoginCodeAsync(int port, CancellationToken ct = default)
        {
            var zh = LocalizationManager.Instance.IsChinese;
            System.Net.HttpListener listener;
            try
            {
                listener = new System.Net.HttpListener();
                listener.Prefixes.Add($"http://localhost:{port}/");
                listener.Start();
            }
            catch (Exception ex)
            {
                throw new Exception(zh
                    ? $"无法启动本地登录回调监听（端口 {port}）：{ex.Message}"
                    : $"Cannot start the local sign-in callback listener (port {port}): {ex.Message}");
            }
            try
            {
                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(LoginCallbackBudget);
                System.Net.HttpListenerContext context;
                try
                {
                    context = await listener.GetContextAsync().WaitAsync(timeoutCts.Token);
                }
                catch (OperationCanceledException)
                {
                    throw new Exception(zh
                        ? "等待 Google 登录超时（5 分钟），请重新发起登录"
                        : "Timed out waiting for Google sign-in (5 minutes). Please start the login again");
                }

                var code = context.Request.QueryString["code"];
                var error = context.Request.QueryString["error"];

                var html = (zh
                    ? (string.IsNullOrEmpty(code)
                        ? "<meta charset=\"utf-8\"><h2>授权未成功，请关闭此页返回 TokenBar 重试</h2>"
                        : "<meta charset=\"utf-8\"><h2>授权完成！可以关闭此页返回 TokenBar</h2>")
                    : (string.IsNullOrEmpty(code)
                        ? "<meta charset=\"utf-8\"><h2>Authorization failed. Close this page and retry in TokenBar</h2>"
                        : "<meta charset=\"utf-8\"><h2>Authorized! Close this page and return to TokenBar</h2>"));
                var bytes = System.Text.Encoding.UTF8.GetBytes(html);
                context.Response.ContentType = "text/html; charset=utf-8";
                context.Response.ContentLength64 = bytes.Length;
                await context.Response.OutputStream.WriteAsync(bytes, 0, bytes.Length);
                context.Response.Close();

                if (!string.IsNullOrEmpty(code))
                    return code!;
                throw new Exception(zh
                    ? $"Google 登录未完成：{error ?? "未收到授权码"}"
                    : $"Google sign-in did not complete: {error ?? "no authorization code received"}");
            }
            finally
            {
                listener.Stop();
                listener.Close();
            }
        }

        internal const string QuotaSummaryPath = "/v1internal:retrieveUserQuotaSummary";
        internal const string AvailableModelsPath = "/v1internal:fetchAvailableModels";

        /// <summary>
        /// 远程链路一轮的结果。WeeklyMissing = 这一轮没拿到周额度（Weekly 为 null）；Warnings 是告警行——
        /// 核心不直接写日志，由调用方按级别落盘（退化行稳态时降为 INFO，见 ClassifyRemoteWarning），测试据此断言「退化必留痕」。
        /// </summary>
        internal sealed record RemoteQuotaOutcome(
            TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly,
            bool WeeklyMissing,
            bool UsedModelFallback,
            string Diagnostics,
            IReadOnlyList<string> Warnings);

        // 退化告警行的开头；从开头到「。各端点：」之前是去重键（后面的逐端点诊断带耗时，每轮都不同，不能进键）
        internal const string RemoteDegradationPrefix = "gemini 远程链路退化：";
        internal const string RemoteDegradationDiagnosticsSeparator = "。各端点：";

        // 上一次打成 WARN 的远程链路退化原因（RemoteDegradationKey 的返回值）；null = 上一轮没有退化。
        // 稳态退化（Antigravity 没开时每轮都走按模型回退）只在原因变化时再打 WARN，见 ClassifyRemoteWarning。
        // 只在带 provider 锁的刷新路径里读写；并发下最坏是多打一条 WARN，不加锁。
        private string? _lastRemoteDegradation;

        /// <summary>退化告警的去重键：「没拿到周额度。原因=…」，不含其后的逐端点诊断。</summary>
        internal static string RemoteDegradationKey(string degradationLine)
        {
            var cut = degradationLine.IndexOf(RemoteDegradationDiagnosticsSeparator, StringComparison.Ordinal);
            return cut >= 0 ? degradationLine[..cut] : degradationLine;
        }

        /// <summary>
        /// 远程链路的一条告警该用什么级别落日志，返回 (是否 WARN, 要记住的退化原因)。
        /// 退化行按原因去重：与上一次告警的原因相同即为稳态，降为 INFO（逐端点诊断仍随每轮的 INFO 行留痕）；
        /// 原因变化才再打 WARN。不是退化的告警（判据自检）少见且指向解析器可能失效，每轮都是 WARN，也不动去重状态。
        /// 恢复（某一轮拿到了周额度）由调用方把状态清空，见 FetchAntigravityQuotaCoreAsync。
        /// </summary>
        internal static (bool Warn, string? Remembered) ClassifyRemoteWarning(string line, string? lastDegradation)
        {
            if (!line.StartsWith(RemoteDegradationPrefix, StringComparison.Ordinal)) return (true, lastDegradation);
            var key = RemoteDegradationKey(line);
            return key == lastDegradation ? (false, lastDegradation) : (true, key);
        }

        /// <summary>
        /// Fetches the real Antigravity quota (same source as the IDE's usage panel) and maps the
        /// "Gemini Models" group's weekly / 5-hour buckets to TokenWindows, alongside any "Gemini 4 Argon" scoped quota bucket.
        /// Throws QuotaAuthException on 401/403 so the caller can refresh and retry.
        ///
        /// 决策在 ResolveRemoteQuotaAsync（网络经委托注入，可用真实响应驱动）；这里只负责接上真实的 HTTP、
        /// 把告警行按级别落日志、记一条带每端点诊断的 INFO。
        /// </summary>
        private async Task<RemoteQuotaOutcome> FetchAntigravityQuotaCoreAsync(string accessToken, CancellationToken ct)
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            var outcome = await ResolveRemoteQuotaAsync(OrderedCloudCodeQuotaBases,
                (baseUrl, token) => PostCloudCodeOnceAsync(accessToken, QuotaSummaryPath, baseUrl, token),
                (baseUrl, token) => PostCloudCodeOnceAsync(accessToken, AvailableModelsPath, baseUrl, token),
                ct);
            foreach (var line in outcome.Warnings)
            {
                // 稳态退化：原因没变就降为 INFO，免得 Antigravity 没开时每 15 分钟重复一条相同的告警
                var (warn, remembered) = ClassifyRemoteWarning(line, _lastRemoteDegradation);
                if (warn) Log.Warn("provider", line);
                else Log.Info("provider", line);
                _lastRemoteDegradation = remembered;
            }
            if (!outcome.WeeklyMissing) _lastRemoteDegradation = null;   // 恢复后再次退化要重新告警
            Log.Info("provider", $"provider=gemini 远程链路 done in {sw.ElapsedMilliseconds}ms（模型回退={YesNo(outcome.UsedModelFallback)}，周窗缺失={YesNo(outcome.WeeklyMissing)}）{outcome.Diagnostics}");
            return outcome;
        }

        /// <summary>
        /// Gemini 远程链路的决策部分：逐端点取汇总、解析、必要时退到按模型回退。网络经委托注入，单测用真实响应驱动。
        ///
        /// 两个配额端点不能「第一个 2xx 就用」，逐个端点解析，直到某个响应里解析出 Gemini 组；全部没有再走按模型
        /// 聚合的回退。此前 daily 排第一且首个 2xx 即返回，Gemini 组永远匹配不上，静默退化到只产 5h 窗口的回退。
        ///
        /// **端点级原子**：首个解析出目标窗口的端点被整体采纳，缺的槽位就空着，不从后面的端点补。两套后端各自记账，
        /// 非首选端点上同名的 Gemini 桶可能恒为满额（v1.7.10 修的「永远 100%」），跨端点拼出来的窗口会在界面上
        /// 冒充完整结果。首端点一个窗口都没有（或抛了非鉴权异常）时才继续问下一个端点。
        ///
        /// 端点顺序必须是官方客户端在用的那个优先（OrderedCloudCodeQuotaBases）。
        /// </summary>
        internal static async Task<RemoteQuotaOutcome> ResolveRemoteQuotaAsync(
            IReadOnlyList<string> bases,
            Func<string, CancellationToken, Task<string>> postSummary,
            Func<string, CancellationToken, Task<string>> postModels,
            CancellationToken ct)
        {
            var diagnostics = new List<string>();
            var warnings = new List<string>();
            Exception? lastError = null;
            var sawSuccessfulSummary = false;

            foreach (var baseUrl in bases)
            {
                var host = HostOf(baseUrl);
                var sw = System.Diagnostics.Stopwatch.StartNew();
                try
                {
                    var summaryBody = await postSummary(baseUrl, ct);
                    var (fiveHour, weekly, scopedWeekly) = ParseGeminiGroupWindows(summaryBody);
                    // JSON 合法才算「拿到过汇总」：200 但内容不是 JSON 的响应按异常处理，不能触发模型回退
                    sawSuccessfulSummary = true;
                    var groups = DescribeSummaryGroups(summaryBody);
                    diagnostics.Add($"{host}: 200 {sw.ElapsedMilliseconds}ms groups=[{groups}] 解析=5h:{YesNo(fiveHour != null)}, weekly:{YesNo(weekly != null)}, scoped:{YesNo(scopedWeekly != null)}");
                    if (weekly == null && LooksLikeGeminiWeeklyPresent(summaryBody))
                        warnings.Add($"gemini 端点 {host} 的响应含周额度特征，但采纳的组里解析不出周桶（桶字段名可能已变，或周桶在别的组里）：groups=[{groups}]");

                    if (fiveHour != null || weekly != null || scopedWeekly != null)
                    {
                        if (weekly == null)
                        {
                            // 周窗缺失指账户级的 Gemini 组周桶；按模型圈定的额度（如 Gemini 4 Argon）另计，可与缺失同时存在
                            var cause = scopedWeekly != null
                                ? $"端点 {host} 的响应里没有账户级的周桶（按模型圈定的额度另计）"
                                : $"端点 {host} 的响应里没有可解析的周桶";
                            warnings.Add($"{RemoteDegradationPrefix}没拿到周额度。原因={cause}{RemoteDegradationDiagnosticsSeparator}{string.Join("；", diagnostics)}");
                        }
                        return new RemoteQuotaOutcome(fiveHour, weekly, scopedWeekly, weekly == null, false,
                            string.Join("；", diagnostics), warnings);
                    }
                }
                catch (QuotaAuthException)
                {
                    // 401/403 是令牌级问题，换端点无意义——抛给上层走刷新重试
                    throw;
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested)
                {
                    // 只有调用方预算取消才需要立即中止。连接/请求超时同样以 OperationCanceledException
                    // 抛出但与预算无关——落进下面的 catch，换下一个端点，而不是把整轮刷新判死
                    throw;
                }
                catch (Exception ex)
                {
                    // 超时、连接失败、非 2xx、JSON 不合法：记下被吞掉的异常，继续下一个端点
                    lastError = ex;
                    diagnostics.Add($"{host}: 异常 {ex.GetType().Name}（已吞掉）{sw.ElapsedMilliseconds}ms");
                }
            }

            if (!sawSuccessfulSummary)
                throw lastError ?? new Exception("Antigravity request failed");

            // Older/alternative response shape: fall back to per-model quota and aggregate the gemini family.
            // 回退只产 5 小时窗，周窗恒为 null（fetchAvailableModels 的 quotaInfo 是 5 小时口径）——必须留痕。
            warnings.Add($"{RemoteDegradationPrefix}没拿到周额度。原因=各端点均无 Gemini 组，进入按模型回退{RemoteDegradationDiagnosticsSeparator}{string.Join("；", diagnostics)}");

            // 回退逐端点、首个 2xx 即用（响应形状与端点无关的接口不必逐个解析）
            TokenWindow? fallbackFiveHour = null;
            string? modelsFrom = null;
            var modelsMs = 0L;
            foreach (var baseUrl in bases)
            {
                var host = HostOf(baseUrl);
                var sw = System.Diagnostics.Stopwatch.StartNew();
                try
                {
                    var modelsBody = await postModels(baseUrl, ct);
                    fallbackFiveHour = ParseAntigravityModelsFallback(modelsBody);
                    modelsFrom = host;
                    modelsMs = sw.ElapsedMilliseconds;
                    break;
                }
                catch (QuotaAuthException)
                {
                    throw;
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    lastError = ex;
                    diagnostics.Add($"{host}: fetchAvailableModels 异常 {ex.GetType().Name}（已吞掉）{sw.ElapsedMilliseconds}ms");
                }
            }

            if (modelsFrom == null)
                throw lastError ?? new Exception("Antigravity request failed");
            diagnostics.Add($"{modelsFrom}: fetchAvailableModels 200 {modelsMs}ms");
            if (fallbackFiveHour == null)
            {
                throw new Exception(LocalizationManager.Instance.IsChinese
                    ? "Antigravity 额度响应中未找到 Gemini 配额数据"
                    : "No Gemini quota data found in the Antigravity response");
            }
            return new RemoteQuotaOutcome(fallbackFiveHour, null, null, true, true,
                string.Join("；", diagnostics), warnings);
        }

        private static string HostOf(string baseUrl)
        {
            try { return new Uri(baseUrl).Host; }
            catch { return baseUrl; }
        }

        private static string YesNo(bool value) => value ? "是" : "否";

        /// <summary>
        /// 把汇总响应压成一行，例如 <c>Claude and GPT models[3p-weekly=1, 3p-5h=1]</c>。只取组名、桶 ID（或 window）
        /// 与 remainingFraction，供诊断日志使用；不含账号标识。响应不是合法 JSON 时返回占位符而不是抛异常。
        /// </summary>
        internal static string DescribeSummaryGroups(string summaryBody)
        {
            try
            {
                using var doc = JsonDocument.Parse(summaryBody);
                var root = QuotaSummaryRoot(doc.RootElement);
                if (root.ValueKind != JsonValueKind.Object
                    || !root.TryGetProperty("groups", out var groups)
                    || groups.ValueKind != JsonValueKind.Array)
                    return "<无 groups>";

                var parts = new List<string>();
                foreach (var group in groups.EnumerateArray())
                {
                    if (group.ValueKind != JsonValueKind.Object) continue;
                    var name = group.TryGetProperty("displayName", out var n) && n.ValueKind == JsonValueKind.String
                        ? n.GetString() ?? ""
                        : "(未命名)";
                    var buckets = new List<string>();
                    if (group.TryGetProperty("buckets", out var bucketArray) && bucketArray.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var bucket in bucketArray.EnumerateArray())
                        {
                            if (bucket.ValueKind != JsonValueKind.Object) continue;
                            var id = bucket.TryGetProperty("bucketId", out var bid) && bid.ValueKind == JsonValueKind.String ? bid.GetString()
                                : bucket.TryGetProperty("window", out var w) && w.ValueKind == JsonValueKind.String ? w.GetString()
                                : "?";
                            var fraction = bucket.TryGetProperty("remainingFraction", out var rf) && rf.ValueKind == JsonValueKind.Number
                                ? rf.GetDouble().ToString("0.####", CultureInfo.InvariantCulture)
                                : "?";
                            buckets.Add($"{id}={fraction}");
                        }
                    }
                    parts.Add($"{name}[{string.Join(", ", buckets)}]");
                }
                return string.Join("; ", parts);
            }
            catch (JsonException)
            {
                return "<非 JSON>";
            }
        }

        /// <summary>
        /// 独立于解析器的判据：这份汇总响应里有没有 Gemini 的周额度。只看结构——名字含 gemini 且不含 argon 的组里，
        /// 是否有一个子对象（桶，不看键名）的整棵子树同时含数值与含 "week" 的字符串（键或值）。
        ///
        /// 故意不复用 ParseQuotaBucket 认的那几个字段名：后端改字段名时，解析器给不出周窗而它仍然报「有」，
        /// 运行期据此告警，单测据此做无条件断言。递归是为了认得 {"remaining":{"remainingFraction":…}}
        /// 这种解析器本来就支持的嵌套形态。局限：桶的 ID、显示名、窗口名全都不含 week 时它也认不出。
        ///
        /// 另一处与解析器的分叉：它看所有 Gemini 组，解析器只采纳 Gemini Models 组（或首个 Gemini 组）。
        /// 周桶落在别的组时它报「有」而解析器合法地报「无」——运行期的 WARN 文案把这两种可能都写出来了。
        /// </summary>
        internal static bool LooksLikeGeminiWeeklyPresent(string summaryBody)
        {
            try
            {
                using var doc = JsonDocument.Parse(summaryBody);
                var root = QuotaSummaryRoot(doc.RootElement);
                if (root.ValueKind != JsonValueKind.Object
                    || !root.TryGetProperty("groups", out var groups)
                    || groups.ValueKind != JsonValueKind.Array)
                    return false;

                foreach (var group in groups.EnumerateArray())
                {
                    if (group.ValueKind != JsonValueKind.Object) continue;
                    var name = group.TryGetProperty("displayName", out var n) && n.ValueKind == JsonValueKind.String
                        ? (n.GetString() ?? "").ToLowerInvariant()
                        : "";
                    if (!name.Contains("gemini") || name.Contains("argon")) continue;

                    // 组自己的字符串属性（如 description）不看，只看桶这类子对象
                    foreach (var property in group.EnumerateObject())
                    {
                        if (property.Value.ValueKind == JsonValueKind.Object)
                        {
                            if (SubtreeHasNumericAndWeek(property.Value)) return true;
                        }
                        else if (property.Value.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var item in property.Value.EnumerateArray())
                            {
                                if (item.ValueKind == JsonValueKind.Object && SubtreeHasNumericAndWeek(item)) return true;
                            }
                        }
                    }
                }
            }
            catch (JsonException)
            {
            }
            return false;
        }

        /// <summary>汇总响应的根：带 response 包装的取 response，否则就是文档根。</summary>
        private static JsonElement QuotaSummaryRoot(JsonElement documentRoot) =>
            documentRoot.ValueKind == JsonValueKind.Object
            && documentRoot.TryGetProperty("response", out var resp)
            && resp.ValueKind == JsonValueKind.Object ? resp : documentRoot;

        private static bool SubtreeHasNumericAndWeek(JsonElement node)
        {
            var (hasNumeric, hasWeek) = Scan(node);
            return hasNumeric && hasWeek;

            static (bool HasNumeric, bool HasWeek) Scan(JsonElement element)
            {
                switch (element.ValueKind)
                {
                    case JsonValueKind.Number:
                        return (true, false);
                    case JsonValueKind.String:
                        return (false, (element.GetString() ?? "").Contains("week", StringComparison.OrdinalIgnoreCase));
                    case JsonValueKind.Object:
                        var numeric = false;
                        var week = false;
                        foreach (var property in element.EnumerateObject())
                        {
                            if (property.Name.Contains("week", StringComparison.OrdinalIgnoreCase)) week = true;
                            var (childNumeric, childWeek) = Scan(property.Value);
                            numeric |= childNumeric;
                            week |= childWeek;
                        }
                        return (numeric, week);
                    case JsonValueKind.Array:
                        var arrayNumeric = false;
                        var arrayWeek = false;
                        foreach (var item in element.EnumerateArray())
                        {
                            var (childNumeric, childWeek) = Scan(item);
                            arrayNumeric |= childNumeric;
                            arrayWeek |= childWeek;
                        }
                        return (arrayNumeric, arrayWeek);
                    default:
                        return (false, false);
                }
            }
        }

        /// <summary>
        /// 从 retrieveUserQuotaSummary 响应里挑 Gemini 组并映射成 weekly/5h 窗口，同时提取 Gemini 4 Argon 额度。
        /// 组选择：
        /// - 正主 Gemini Models 组：优先名字含 "gemini models" 的组；没有时退回第一个名字含 gemini 且不含 argon 的组。
        /// - Gemini 4 Argon 组：优先名字含 "gemini 4 argon" 的组；没有时退回第一个名字含 argon 的组。
        /// 返回 (fiveHour, weekly, scopedWeekly)，当该响应里没有任何可用的 Gemini 相关组时返回 (null, null, null)。
        /// 必须在 doc 存活期间调用；TokenWindow 当场物化，返回后 doc 可释放。
        /// </summary>
        internal static (TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly) ParseGeminiGroupWindows(string summaryBody)
        {
            using var doc = JsonDocument.Parse(summaryBody);
            var root = doc.RootElement.TryGetProperty("response", out var resp) && resp.ValueKind == JsonValueKind.Object
                ? resp
                : doc.RootElement;
            if (!root.TryGetProperty("groups", out var groups) || groups.ValueKind != JsonValueKind.Array)
                return (null, null, null);

            JsonElement targetGroup = default;
            JsonElement firstGeminiGroup = default;
            JsonElement targetArgonGroup = default;
            JsonElement firstArgonGroup = default;
            var haveTarget = false;
            var haveFirstGemini = false;
            var haveTargetArgon = false;
            var haveFirstArgon = false;

            foreach (var group in groups.EnumerateArray())
            {
                if (!group.TryGetProperty("displayName", out var gName) || gName.ValueKind != JsonValueKind.String)
                    continue;
                var rawName = gName.GetString() ?? "";
                var name = rawName.ToLowerInvariant();

                if (name.Contains("argon"))
                {
                    if (name.Contains("gemini 4 argon"))
                    {
                        targetArgonGroup = group;
                        haveTargetArgon = true;
                    }
                    else if (!haveFirstArgon)
                    {
                        firstArgonGroup = group;
                        haveFirstArgon = true;
                    }
                    continue;
                }

                if (!name.Contains("gemini"))
                    continue;
                if (name.Contains("gemini models"))
                {
                    targetGroup = group;
                    haveTarget = true;
                }
                else if (!haveFirstGemini)
                {
                    firstGeminiGroup = group;
                    haveFirstGemini = true;
                }
            }

            TokenWindow? fiveHour = null;
            TokenWindow? weekly = null;
            if (haveTarget || haveFirstGemini)
            {
                var chosen = haveTarget ? targetGroup : firstGeminiGroup;
                if (chosen.TryGetProperty("buckets", out var buckets) && buckets.ValueKind == JsonValueKind.Array)
                {
                    foreach (var bucket in buckets.EnumerateArray())
                    {
                        var window = ParseQuotaBucket(bucket, out var isWeekly);
                        if (window == null)
                            continue;
                        if (isWeekly)
                            weekly = window;
                        else
                            fiveHour = window;
                    }
                }
            }

            TokenWindow? scopedWeekly = null;
            if (haveTargetArgon || haveFirstArgon)
            {
                var argon = haveTargetArgon ? targetArgonGroup : firstArgonGroup;
                string titleText = "Gemini 4 Argon";
                if (argon.TryGetProperty("displayName", out var dName) && dName.ValueKind == JsonValueKind.String)
                {
                    var s = (dName.GetString() ?? "").Trim();
                    if (!string.IsNullOrEmpty(s)) titleText = s;
                }

                if (argon.TryGetProperty("buckets", out var aBuckets) && aBuckets.ValueKind == JsonValueKind.Array)
                {
                    foreach (var bucket in aBuckets.EnumerateArray())
                    {
                        var window = ParseQuotaBucket(bucket, out var isWeekly);
                        if (window == null)
                            continue;
                        window.Title = WindowTitle.Custom(titleText);
                        if (isWeekly)
                        {
                            scopedWeekly = window;
                            break;
                        }
                        else if (scopedWeekly == null)
                        {
                            scopedWeekly = window;
                        }
                    }
                }
            }

            return (fiveHour, weekly, scopedWeekly);
        }

        /// <summary>
        /// Single-base POST to a Cloud Code quota endpoint.
        /// 401/403 抛 QuotaAuthException（令牌级问题，换端点救不了）；非 2xx 与解析失败抛
        /// 普通错误，由调用方决定是否换下一个端点。
        /// </summary>
        private static async Task<string> PostCloudCodeOnceAsync(string accessToken, string path, string baseUrl, CancellationToken ct)
        {
            using var req = new HttpRequestMessage(HttpMethod.Post, baseUrl + path);
            req.Headers.TryAddWithoutValidation("Authorization", $"Bearer {accessToken}");
            req.Headers.TryAddWithoutValidation("User-Agent", CloudCodeUserAgent);
            req.Content = new StringContent("{}", System.Text.Encoding.UTF8, "application/json");

            using var resp = await Http.Shared.SendAsync(req, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);

            if ((int)resp.StatusCode == 401 || (int)resp.StatusCode == 403)
            {
                throw new QuotaAuthException();
            }
            if (!resp.IsSuccessStatusCode)
            {
                var trimmed = body.Length > 300 ? body[..300] : body;
                throw new Exception(LocalizationManager.Instance.IsChinese
                    ? $"Antigravity 额度接口响应异常 ({(int)resp.StatusCode}): {trimmed}"
                    : $"Antigravity quota API error ({(int)resp.StatusCode}): {trimmed}");
            }
            return body;
        }

        /// <summary>Maps one quota bucket ({window/bucketId, remainingFraction, resetTime}) to a TokenWindow.</summary>
        internal static TokenWindow? ParseQuotaBucket(JsonElement bucket, out bool isWeekly)
        {
            isWeekly = false;

            string kind = "";
            if (bucket.TryGetProperty("window", out var w) && w.ValueKind == JsonValueKind.String)
                kind = w.GetString() ?? "";
            if (string.IsNullOrEmpty(kind) && bucket.TryGetProperty("bucketId", out var bid) && bid.ValueKind == JsonValueKind.String)
                kind = bid.GetString() ?? "";
            if (string.IsNullOrEmpty(kind) && bucket.TryGetProperty("displayName", out var dn) && dn.ValueKind == JsonValueKind.String)
                kind = dn.GetString() ?? "";
            kind = kind.ToLowerInvariant();

            isWeekly = kind.Contains("week");
            var isFiveHour = !isWeekly && (kind.Contains("5h") || kind.Contains("five") || kind.Contains("hour"));
            if (!isWeekly && !isFiveHour)
                return null;

            double? remainingFraction = null;
            if (bucket.TryGetProperty("remainingFraction", out var rf) && rf.ValueKind == JsonValueKind.Number)
            {
                remainingFraction = rf.GetDouble();
            }
            else if (bucket.TryGetProperty("remaining", out var rem) && rem.ValueKind == JsonValueKind.Object &&
                     rem.TryGetProperty("remainingFraction", out var rf2) && rf2.ValueKind == JsonValueKind.Number)
            {
                remainingFraction = rf2.GetDouble();
            }
            if (remainingFraction == null)
                return null;

            DateTime? reset = null;
            if (bucket.TryGetProperty("resetTime", out var rt))
            {
                if (rt.ValueKind == JsonValueKind.String && DateTimeOffset.TryParse(rt.GetString(),
                        CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var parsed))
                {
                    reset = parsed.LocalDateTime;
                }
                else if (rt.ValueKind == JsonValueKind.Number && rt.TryGetInt64(out var epochSeconds))
                {
                    reset = DateTimeOffset.FromUnixTimeSeconds(epochSeconds).LocalDateTime;
                }
            }

            var span = isWeekly ? TimeSpan.FromDays(7) : TimeSpan.FromHours(5);
            // While idle the API keeps the last reset anchor; roll forward so the countdown stays positive.
            var end = reset ?? DateTime.Now.Add(span);
            while (end <= DateTime.Now)
                end = end.Add(span);
            var start = end.Subtract(span);

            var usedPct = Math.Clamp((1.0 - remainingFraction.Value) * 100.0, 0.0, 100.0);
            return new TokenWindow
            {
                Title = isWeekly ? WindowTitle.Weekly : WindowTitle.FiveHour,
                UsedPercentage = usedPct,
                StartTime = start,
                EndTime = end,
                Unit = "%",
                IsIdle = remainingFraction.Value >= 0.999
            };
        }

        /// <summary>
        /// fetchAvailableModels 的按模型回退：取 gemini* 模型里最紧的 quotaInfo，造一个 5 小时窗。周窗恒为 null。
        /// 2026-12-05 实测这个接口的 quotaInfo 只有 remainingFraction 与 resetTime 两个字段，是 5 小时口径，
        /// 整个响应里没有周额度可取——所以走到这里的轮次一定缺周额度，由 ResolveRemoteQuotaAsync 留痕。
        /// 响应不是合法 JSON 时抛 JsonException。
        /// </summary>
        internal static TokenWindow? ParseAntigravityModelsFallback(string modelsBody)
        {
            double? minRemaining = null;
            DateTime? reset = null;
            using var doc = JsonDocument.Parse(modelsBody);
            if (doc.RootElement.TryGetProperty("models", out var models) && models.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in models.EnumerateObject())
                {
                    if (!prop.Name.StartsWith("gemini", StringComparison.OrdinalIgnoreCase))
                        continue;
                    if (!prop.Value.TryGetProperty("quotaInfo", out var qi) || qi.ValueKind != JsonValueKind.Object)
                        continue;
                    if (qi.TryGetProperty("remainingFraction", out var rf) && rf.ValueKind == JsonValueKind.Number)
                    {
                        var fraction = rf.GetDouble();
                        if (minRemaining == null || fraction < minRemaining)
                        {
                            minRemaining = fraction;
                            if (qi.TryGetProperty("resetTime", out var rt) && rt.ValueKind == JsonValueKind.String &&
                                DateTimeOffset.TryParse(rt.GetString(), CultureInfo.InvariantCulture,
                                    DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var parsed))
                            {
                                reset = parsed.LocalDateTime;
                            }
                        }
                    }
                }
            }

            if (minRemaining == null)
                return null;

            var span = TimeSpan.FromHours(5);
            var end = reset ?? DateTime.Now.Add(span);
            while (end <= DateTime.Now)
                end = end.Add(span);

            return new TokenWindow
            {
                Title = WindowTitle.FiveHour,
                UsedPercentage = Math.Clamp((1.0 - minRemaining.Value) * 100.0, 0.0, 100.0),
                StartTime = end.Subtract(span),
                EndTime = end,
                Unit = "%",
                IsIdle = minRemaining.Value >= 0.999
            };
        }

        public async Task<string?> FetchUserInfoAsync(string token, CancellationToken ct = default)
        {
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, "https://www.googleapis.com/oauth2/v2/userinfo");
                req.Headers.Add("Authorization", $"Bearer {token}");
                req.Headers.Add("Accept", "application/json");

                using var resp = await Http.Shared.SendAsync(req, ct);
                if (resp.IsSuccessStatusCode)
                {
                    var json = await resp.Content.ReadAsStringAsync(ct);
                    using var doc = JsonDocument.Parse(json);
                    if (doc.RootElement.TryGetProperty("email", out var emailProp) && emailProp.ValueKind == JsonValueKind.String)
                    {
                        return emailProp.GetString();
                    }
                    if (doc.RootElement.TryGetProperty("name", out var nameProp) && nameProp.ValueKind == JsonValueKind.String)
                    {
                        return nameProp.GetString();
                    }
                }
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception ex)
            {
                Log.Warn("provider", $"gemini userinfo 查询失败: {ex.Message}");
            }
            return null;
        }
    }
}
