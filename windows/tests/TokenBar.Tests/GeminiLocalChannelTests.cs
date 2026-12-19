using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Threading;
using System.Threading.Tasks;
using TokenBar.Models;
using TokenBar.Services;
using Xunit;

namespace TokenBar.Tests
{
    /// <summary>
    /// Gemini 本地通道的回归用例（R3 的日志半截、R4 端点跟随、R5 令牌来源、R8 超时读缓存）。
    /// 守的是「IDE 升级到 2.38.0 后 CSRF token 只写进 hub 发现文件、旧代码不读，本地通道静默未命中」。
    /// </summary>
    public class GeminiLocalChannelTests
    {
        // 与本机 hub_54544.json 同形的样本；令牌是一眼可辨的固定占位串，不是真实值
        private const string HubCsrf = "fixture-csrf";
        private const int LanguageServerPid = 84392;
        private const int HttpsPort = 54543;

        private static GeminiService.HubDiscoveryEntry Entry(
            int pid = LanguageServerPid, int httpsPort = HttpsPort, int httpPort = 54544, string? token = HubCsrf,
            string? lsVersion = "2.38.0", DateTime? lastWriteUtc = null) =>
            new(pid, httpsPort, httpPort, lsVersion, token, lastWriteUtc ?? new DateTime(2026, 12, 4, 22, 20, 0, DateTimeKind.Utc));

        private static bool IsLiveLanguageServer(int pid) => pid == LanguageServerPid;

        // 旧版客户端的命令行：令牌与额度端点都在启动参数里
        private const string LegacyCommandLine =
            "\"C:\\Users\\u\\AppData\\Local\\Programs\\Antigravity\\resources\\app\\extensions\\antigravity\\language_server.exe\" " +
            "--csrf_token=legacy-argv --cloud_code_endpoint https://daily-cloudcode-pa.googleapis.com --csrf_port 43991";

        // ---- hub 发现文件的解析、选择、加载（R4） ----

        [Fact]
        public void HubEntry_ParsesLsVersionForDiagnostics()
        {
            var json = $"{{\"pid\":{LanguageServerPid},\"httpsPort\":{HttpsPort},\"httpPort\":54544,\"lsVersion\":\"2.38.0\",\"csrfToken\":\"{HubCsrf}\"}}";
            var written = new DateTime(2026, 12, 4, 22, 20, 0, DateTimeKind.Utc);

            var entry = GeminiService.ParseHubDiscoveryJson(json, written);

            Assert.NotNull(entry);
            Assert.Equal(LanguageServerPid, entry!.Value.Pid);
            Assert.Equal(HttpsPort, entry.Value.HttpsPort);
            Assert.Equal(54544, entry.Value.HttpPort);
            Assert.Equal("2.38.0", entry.Value.LsVersion);
            Assert.Equal(HubCsrf, entry.Value.CsrfToken);
            Assert.Equal(written, entry.Value.LastWriteUtc);
        }

        [Fact]
        public void HubEntry_InvalidOrIncompleteJson_ReturnsNull()
        {
            var written = new DateTime(2026, 12, 4, 22, 20, 0, DateTimeKind.Utc);
            string Valid(string fields) => "{" + fields + "}";

            Assert.Null(GeminiService.ParseHubDiscoveryJson("not json at all", written));
            Assert.Null(GeminiService.ParseHubDiscoveryJson("[1,2,3]", written));
            // 缺令牌 / 缺端口 / 缺 pid
            Assert.Null(GeminiService.ParseHubDiscoveryJson(Valid($"\"pid\":{LanguageServerPid},\"httpsPort\":{HttpsPort}"), written));
            Assert.Null(GeminiService.ParseHubDiscoveryJson(Valid($"\"pid\":{LanguageServerPid},\"csrfToken\":\"{HubCsrf}\""), written));
            Assert.Null(GeminiService.ParseHubDiscoveryJson(Valid($"\"httpsPort\":{HttpsPort},\"csrfToken\":\"{HubCsrf}\""), written));
        }

        [Fact]
        public void HubEntry_LiveLanguageServerPid_IsSelected()
        {
            var selected = GeminiService.SelectHubDiscoveryEntry(new[] { Entry() }, LanguageServerPid, IsLiveLanguageServer);

            Assert.NotNull(selected);
            Assert.Equal(HttpsPort, selected!.Value.HttpsPort);
            Assert.Equal(HubCsrf, selected.Value.CsrfToken);
        }

        [Fact]
        public void HubEntry_DeadPid_IsIgnored()
        {
            var selected = GeminiService.SelectHubDiscoveryEntry(new[] { Entry() }, LanguageServerPid, _ => false);

            Assert.Null(selected);
        }

        [Fact]
        public void HubEntry_LivePidOfAnotherProcess_IsIgnored()
        {
            // 本机 81 份发现文件里，7 个 pid 仍存活，但只有 1 个真是 language_server；
            // 其余被 svchost / Code / agy 这类进程复用。存活集合按进程名取（GetProcessesByName 的结果），
            // pid 活着但不在集合里，就不选。
            var entries = new[] { Entry(pid: 4548), Entry(pid: 14100), Entry(pid: 92304) };
            var liveLanguageServers = new HashSet<int> { LanguageServerPid };

            foreach (var stale in entries)
            {
                var selected = GeminiService.SelectHubDiscoveryEntry(entries, stale.Pid, liveLanguageServers.Contains);
                Assert.Null(selected);
            }
        }

        [Fact]
        public void HubEntry_MultipleFilesForSamePid_NewestWins()
        {
            var older = Entry(httpsPort: 40001, lastWriteUtc: new DateTime(2026, 12, 3, 8, 0, 0, DateTimeKind.Utc));
            var newer = Entry(httpsPort: HttpsPort, lastWriteUtc: new DateTime(2026, 12, 4, 22, 20, 0, DateTimeKind.Utc));
            var otherPid = Entry(pid: 999, httpsPort: 40002);

            var selected = GeminiService.SelectHubDiscoveryEntry(new[] { newer, otherPid, older }, LanguageServerPid, IsLiveLanguageServer);

            Assert.NotNull(selected);
            Assert.Equal(HttpsPort, selected!.Value.HttpsPort);
        }

        [Fact]
        public void HubEntry_MissingTokenOrPort_IsIgnored()
        {
            var entries = new[]
            {
                Entry(token: "   "),                       // 令牌是空白
                Entry(token: null),                        // 没有令牌
                Entry(httpsPort: 0, httpPort: 0),          // 两个端口都无效
                Entry(httpsPort: 70000, httpPort: 0),      // 端口越界
                Entry(httpsPort: HttpsPort),              // 唯一有效的一条
            };

            var selected = GeminiService.SelectHubDiscoveryEntry(entries, LanguageServerPid, IsLiveLanguageServer);

            Assert.NotNull(selected);
            Assert.Equal(HttpsPort, selected!.Value.HttpsPort);
        }

        [Fact]
        public void HubEntries_LoadFromDirectory_SkipsCorruptFiles()
        {
            // 读文件那一层：按真实命名 hub_<httpPort>.json 放 4 份——正常、同 pid 的旧文件、
            // 内容不是 JSON 的坏文件、csrfToken 为空的文件
            var dir = Path.Combine(Path.GetTempPath(), "tokenbar-tests-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(dir);
            try
            {
                string Hub(int httpPort) => Path.Combine(dir, $"hub_{httpPort}.json");
                var valid = $"{{\"pid\":{LanguageServerPid},\"httpsPort\":{HttpsPort},\"httpPort\":54544,\"lsVersion\":\"2.38.0\",\"csrfToken\":\"{HubCsrf}\"}}";
                var stale = $"{{\"pid\":{LanguageServerPid},\"httpsPort\":40001,\"httpPort\":40001,\"lsVersion\":\"2.37.0\",\"csrfToken\":\"stale-token\"}}";
                var emptyToken = $"{{\"pid\":{LanguageServerPid},\"httpsPort\":40002,\"httpPort\":40002,\"lsVersion\":\"2.38.0\",\"csrfToken\":\"\"}}";
                Write(Hub(54544), valid, new DateTime(2026, 12, 4, 22, 20, 0, DateTimeKind.Utc));
                Write(Hub(40001), stale, new DateTime(2026, 12, 3, 8, 0, 0, DateTimeKind.Utc));
                Write(Hub(40002), emptyToken, new DateTime(2026, 12, 4, 23, 0, 0, DateTimeKind.Utc));
                Write(Hub(40003), "{ this is not json", new DateTime(2026, 12, 4, 23, 1, 0, DateTimeKind.Utc));
                // 不按 hub_*.json 命名的不读
                Write(Path.Combine(dir, "notes.json"), valid, new DateTime(2026, 12, 5, 0, 0, 0, DateTimeKind.Utc));

                var entries = GeminiService.ReadHubDiscoveryEntries(dir);

                Assert.Equal(2, entries.Count);
                var selected = GeminiService.SelectHubDiscoveryEntry(entries, LanguageServerPid, IsLiveLanguageServer);
                Assert.NotNull(selected);
                Assert.Equal(HttpsPort, selected!.Value.HttpsPort);
                Assert.Equal(HubCsrf, selected.Value.CsrfToken);
            }
            finally
            {
                try { Directory.Delete(dir, recursive: true); } catch { }
            }

            static void Write(string path, string body, DateTime lastWriteUtc)
            {
                File.WriteAllText(path, body);
                File.SetLastWriteTimeUtc(path, lastWriteUtc);
            }
        }

        [Fact]
        public void HubEntries_MissingDirectory_ReturnsEmpty()
        {
            var missing = Path.Combine(Path.GetTempPath(), "tokenbar-tests-missing-" + Guid.NewGuid().ToString("N"));

            Assert.Empty(GeminiService.ReadHubDiscoveryEntries(missing));
        }

        // ---- 令牌来源与端口来源（R5） ----

        [Fact]
        public void TokenSource_ArgvOverEnvironmentOverHub_R5()
        {
            var hub = Entry();

            var (token, source) = GeminiService.ResolveCsrfToken("argv-token", "env-token", hub);
            Assert.Equal("argv-token", token);
            Assert.Equal(GeminiService.CsrfTokenSource.Argv, source);

            (token, source) = GeminiService.ResolveCsrfToken(null, "env-token", hub);
            Assert.Equal("env-token", token);
            Assert.Equal(GeminiService.CsrfTokenSource.Environment, source);

            (token, source) = GeminiService.ResolveCsrfToken(null, null, hub);
            Assert.Equal(HubCsrf, token);
            Assert.Equal(GeminiService.CsrfTokenSource.HubDiscovery, source);

            (token, source) = GeminiService.ResolveCsrfToken(null, null, null);
            Assert.Null(token);
            Assert.Equal(GeminiService.CsrfTokenSource.None, source);
        }

        [Fact]
        public void TokenSource_EmptyEnvironmentValueFallsThroughToHub()
        {
            // ReadProcessEnvironmentVariable 对空值变量返回的是空串而不是 null：只判 null 会让空串挡住发现文件
            var (token, source) = GeminiService.ResolveCsrfToken("  ", "", Entry());

            Assert.Equal(HubCsrf, token);
            Assert.Equal(GeminiService.CsrfTokenSource.HubDiscovery, source);
        }

        [Fact]
        public void Ports_HubSourceSkipsNetstat_R5()
        {
            var listening = new[] { 43121, 43991 };

            Assert.Equal(new[] { HttpsPort }, GeminiService.ResolvePorts(GeminiService.CsrfTokenSource.HubDiscovery, listening, Entry()));
            Assert.Equal(listening, GeminiService.ResolvePorts(GeminiService.CsrfTokenSource.Argv, listening, Entry()));
            Assert.Equal(listening, GeminiService.ResolvePorts(GeminiService.CsrfTokenSource.Environment, listening, null));
        }

        // ---- 每个进程只读一次命令行（保住 v1.7.10 的端点跟随） ----

        private static readonly DateTime Started = new(2026, 12, 4, 22, 19, 30, DateTimeKind.Utc);

        [Fact]
        public void Tracker_ReadsCommandLineOncePerProcess()
        {
            var tracker = new GeminiService.LanguageServerProcessTracker();
            var reads = 0;

            for (var round = 1; round <= 4; round++)
            {
                if (!tracker.TryGetKnown(LanguageServerPid, Started, out var argvToken, out var cloudCodeEndpoint))
                {
                    reads++;
                    tracker.Remember(LanguageServerPid, Started, LegacyCommandLine, out argvToken, out cloudCodeEndpoint);
                }
                Assert.Equal("legacy-argv", argvToken);
                Assert.Equal("https://daily-cloudcode-pa.googleapis.com", cloudCodeEndpoint);
            }

            Assert.Equal(1, reads);
        }

        [Fact]
        public void Tracker_RereadsWhenPidIsReused()
        {
            // pid 被新的 language_server 复用：启动时刻不同，当作新进程重读
            var tracker = new GeminiService.LanguageServerProcessTracker();
            tracker.Remember(LanguageServerPid, Started, LegacyCommandLine, out _, out _);
            var restarted = Started.AddHours(3);

            Assert.False(tracker.TryGetKnown(LanguageServerPid, restarted, out _, out _));
            Assert.True(tracker.TryGetKnown(LanguageServerPid, Started, out _, out _));
        }

        [Fact]
        public void Tracker_ForgetsWithoutStartTime()
        {
            // 启动时刻读不到（访问被拒）：不缓存，每轮都读，回到旧行为
            var tracker = new GeminiService.LanguageServerProcessTracker();

            Assert.False(tracker.Remember(LanguageServerPid, null, LegacyCommandLine, out var argvToken, out var cloudCodeEndpoint));
            Assert.Equal("legacy-argv", argvToken);
            Assert.Equal("https://daily-cloudcode-pa.googleapis.com", cloudCodeEndpoint);

            Assert.False(tracker.TryGetKnown(LanguageServerPid, null, out _, out _));
            Assert.False(tracker.TryGetKnown(LanguageServerPid, Started, out _, out _));
        }

        [Fact]
        public void Tracker_DoesNotRememberEmptyCommandLine()
        {
            // 空读（进程刚退出、WMI 查不到）：记成「已知」的话这个进程的端点就永远跟不上了
            var tracker = new GeminiService.LanguageServerProcessTracker();

            Assert.False(tracker.Remember(LanguageServerPid, Started, "", out var argvToken, out var cloudCodeEndpoint));
            Assert.Null(argvToken);
            Assert.Null(cloudCodeEndpoint);

            Assert.False(tracker.TryGetKnown(LanguageServerPid, Started, out _, out _));
        }

        [Fact]
        public void Tracker_RetainOnlyForgetsDeadPids()
        {
            var tracker = new GeminiService.LanguageServerProcessTracker();
            tracker.Remember(LanguageServerPid, Started, LegacyCommandLine, out _, out _);
            tracker.Remember(4242, Started, LegacyCommandLine, out _, out _);

            tracker.RetainOnly(new[] { 4242 });

            Assert.True(tracker.TryGetKnown(4242, Started, out _, out _));
            Assert.False(tracker.TryGetKnown(LanguageServerPid, Started, out _, out _));
        }

        [Fact]
        public void JustTimedOutEndpoint_OnlySkipsTheSamePortAndToken()
        {
            // 缓存探针因超时落空后，扫描阶段只跳过刚才已经问过的那一对；端口或令牌换了就是新端点（进程重启），照常查询
            var timedOut = new GeminiService.CachedLocalServer(HttpsPort, HubCsrf, GeminiService.CsrfTokenSource.HubDiscovery, "2.38.0");

            Assert.True(GeminiService.IsJustTimedOutEndpoint(timedOut, HttpsPort, HubCsrf));
            Assert.False(GeminiService.IsJustTimedOutEndpoint(timedOut, HttpsPort + 1, HubCsrf));
            Assert.False(GeminiService.IsJustTimedOutEndpoint(timedOut, HttpsPort, "rotated-token"));
            // 缓存探针是快速失败（没超时），或这一轮根本没走过缓存探针：不跳过任何端点
            Assert.False(GeminiService.IsJustTimedOutEndpoint(null, HttpsPort, HubCsrf));
        }

        // ---- 强制刷新超时后读缓存（R8） ----

        private static Task<(TokenWindow? FiveHour, TokenWindow? Weekly, TokenWindow? ScopedWeekly,
            IReadOnlyList<string> Warnings, bool FromCache)?>
            Query(Func<string, CancellationToken, Task<string?>> post, CancellationToken ct = default, Action<string>? noteMiss = null) =>
            GeminiService.QueryLocalLanguageServerAsync(HttpsPort, HubCsrf, post, ct, noteMiss);

        [Fact]
        public async Task ForceRefreshTimeout_ReadsCacheInstead_R8()
        {
            var bodies = new List<string>();

            var result = await Query(async (body, ct) =>
            {
                bodies.Add(body);
                await Task.Yield();
                // HttpClient.Timeout 到点抛的就是 TaskCanceledException，调用方的 ct 并没有取消
                if (body.Contains("\"force_refresh\": true", StringComparison.Ordinal))
                    throw new TaskCanceledException("The request was canceled due to the configured HttpClient.Timeout of 2 seconds elapsing.");
                return GeminiQuotaFixtures.RealSummaryWithGeminiGroup;
            });

            Assert.NotNull(result);
            Assert.Equal(new[] { "{\"force_refresh\": true}", "{\"force_refresh\": false}" }, bodies);
            Assert.True(result!.Value.FromCache);
            Assert.NotNull(result.Value.FiveHour);
            Assert.NotNull(result.Value.Weekly);
            Assert.Empty(result.Value.Warnings);
        }

        [Fact]
        public async Task Non2xx_DoesNotReadCache()
        {
            var bodies = new List<string>();

            var result = await Query((body, ct) =>
            {
                bodies.Add(body);
                return Task.FromResult<string?>(null);   // 生产包装对非 2xx 返回 null
            });

            Assert.Null(result);
            Assert.Equal(new[] { "{\"force_refresh\": true}" }, bodies);
        }

        [Fact]
        public async Task EmptyWindows_DoesNotReadCache()
        {
            var bodies = new List<string>();

            var result = await Query((body, ct) =>
            {
                bodies.Add(body);
                return Task.FromResult<string?>("""{"response":{"groups":[]}}""");
            });

            Assert.Null(result);
            Assert.Equal(new[] { "{\"force_refresh\": true}" }, bodies);
        }

        [Fact]
        public async Task InvalidJson_DoesNotReadCache()
        {
            var bodies = new List<string>();

            var result = await Query((body, ct) =>
            {
                bodies.Add(body);
                return Task.FromResult<string?>("<html>not the language server</html>");
            });

            Assert.Null(result);
            Assert.Equal(new[] { "{\"force_refresh\": true}" }, bodies);
        }

        [Fact]
        public async Task ConnectionFailure_DoesNotReadCache()
        {
            var bodies = new List<string>();

            var result = await Query((body, ct) =>
            {
                bodies.Add(body);
                throw new HttpRequestException("connection refused");
            });

            Assert.Null(result);
            Assert.Equal(new[] { "{\"force_refresh\": true}" }, bodies);
        }

        [Fact]
        public async Task CallerCancellation_IsNotRetried()
        {
            using var cts = new CancellationTokenSource();
            cts.Cancel();
            var bodies = new List<string>();

            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => Query((body, ct) =>
            {
                bodies.Add(body);
                return Task.FromCanceled<string?>(ct);
            }, cts.Token));

            Assert.Equal(new[] { "{\"force_refresh\": true}" }, bodies);
        }

        [Theory]
        [InlineData(GeminiQuotaFixtures.SyntheticRenamedWeeklyWindowKind)]
        [InlineData(GeminiQuotaFixtures.SyntheticRenamedWeeklyGemini7d)]
        public async Task LocalResponse_LooksLikeWeeklyButWeeklyMissing_ProducesWarning(string renamedWeeklySummary)
        {
            // 本地响应与远程响应过同一个解析器：官方客户端的响应若缺周桶，同样不能静默少一行
            var result = await Query((body, ct) => Task.FromResult<string?>(renamedWeeklySummary));

            Assert.NotNull(result);
            Assert.NotNull(result!.Value.FiveHour);
            Assert.Null(result.Value.Weekly);
            var warning = Assert.Single(result.Value.Warnings);
            Assert.Contains("含周额度特征，但采纳的组里解析不出周桶", warning);
            Assert.DoesNotContain(HubCsrf, warning);
        }

        [Fact]
        public async Task LocalResponse_WithoutWeeklyBucket_HasNoSelfCheckWarning()
        {
            // 这份响应本来就没有周额度：判据与解析器一致，不报警
            var result = await Query((body, ct) => Task.FromResult<string?>(GeminiQuotaFixtures.SyntheticFiveHourOnly));

            Assert.NotNull(result);
            Assert.Null(result!.Value.Weekly);
            Assert.Empty(result.Value.Warnings);
        }

        [Fact]
        public async Task BlankToken_DoesNotSendAnything()
        {
            var bodies = new List<string>();

            var result = await GeminiService.QueryLocalLanguageServerAsync(HttpsPort, "   ", (body, ct) =>
            {
                bodies.Add(body);
                return Task.FromResult<string?>(GeminiQuotaFixtures.RealSummaryWithGeminiGroup);
            }, CancellationToken.None);

            Assert.Null(result);
            Assert.Empty(bodies);
        }

        [Fact]
        public async Task LocalCore_ReportsWhyItMissed()
        {
            // 未命中原因取自最后一次请求，与 mac 的 testQueryLanguageServerQuotaReportsWhyItMissed 同一套说法，R6 手工验收靠它分诊
            var notes = new List<string>();

            var invalidJson = await Query((body, ct) => Task.FromResult<string?>("<html>not the language server</html>"), noteMiss: notes.Add);
            Assert.Null(invalidJson);
            Assert.Equal(new[] { "响应不是 JSON" }, notes);

            notes.Clear();
            var emptyWindows = await Query((body, ct) => Task.FromResult<string?>("""{"response":{"groups":[]}}"""), noteMiss: notes.Add);
            Assert.Null(emptyWindows);
            Assert.Empty(notes);   // 「查询无窗口」是调用方的默认值，核心不另报

            notes.Clear();
            var doubleTimeout = await Query((body, ct) =>
                Task.FromException<string?>(new TaskCanceledException("The request was canceled due to the configured HttpClient.Timeout")),
                noteMiss: notes.Add);
            Assert.Null(doubleTimeout);
            Assert.Equal(new[] { "查询超时，读缓存也失败" }, notes);

            notes.Clear();
            var blankToken = await GeminiService.QueryLocalLanguageServerAsync(HttpsPort, "   ", (body, ct) =>
                Task.FromResult<string?>(GeminiQuotaFixtures.RealSummaryWithGeminiGroup), CancellationToken.None, noteMiss: notes.Add);
            Assert.Null(blankToken);
            Assert.Equal(new[] { "令牌为空白" }, notes);

            notes.Clear();
            var hit = await Query((body, ct) => Task.FromResult<string?>(GeminiQuotaFixtures.RealSummaryWithGeminiGroup), noteMiss: notes.Add);
            Assert.NotNull(hit);
            Assert.NotNull(hit!.Value.Weekly);
            Assert.Empty(notes);
        }

        // ---- 2.42.0 本地明文 HTTP 端口与 HTTPS→HTTP 回退 ----

        [Fact]
        public void HubEntry_HttpOnly2420_IsAcceptedAndSelectsHttpPort()
        {
            var written = new DateTime(2026, 12, 19, 7, 37, 0, DateTimeKind.Utc);
            var json = $"{{\"pid\":77090,\"httpsPort\":0,\"httpPort\":53575,\"lsVersion\":\"2.42.0\",\"csrfToken\":\"{HubCsrf}\",\"subclientType\":\"hub\"}}";

            var entry = GeminiService.ParseHubDiscoveryJson(json, written);

            Assert.NotNull(entry);
            Assert.Equal(77090, entry!.Value.Pid);
            Assert.Equal(0, entry.Value.HttpsPort);
            Assert.Equal(53575, entry.Value.HttpPort);
            Assert.Equal("2.42.0", entry.Value.LsVersion);
            Assert.Equal(new[] { 53575 }, GeminiService.ResolvePorts(GeminiService.CsrfTokenSource.HubDiscovery, new[] { 99999 }, entry));
            Assert.Equal(false, GeminiService.ResolvePreferredUseHttps(GeminiService.CsrfTokenSource.HubDiscovery, entry));
            Assert.StartsWith("http://127.0.0.1:53575/", GeminiService.LocalLanguageServerUrl(53575, useHttps: false));

            // 两个端口都为 0 或任一越界：整份作废
            Assert.Null(GeminiService.ParseHubDiscoveryJson($"{{\"pid\":77090,\"httpsPort\":0,\"httpPort\":0,\"csrfToken\":\"{HubCsrf}\"}}", written));
            Assert.Null(GeminiService.ParseHubDiscoveryJson($"{{\"pid\":77090,\"httpsPort\":70000,\"httpPort\":53575,\"csrfToken\":\"{HubCsrf}\"}}", written));
            Assert.Null(GeminiService.ParseHubDiscoveryJson($"{{\"pid\":77090,\"httpsPort\":0,\"httpPort\":70000,\"csrfToken\":\"{HubCsrf}\"}}", written));
        }

        [Fact]
        public async Task SchemeFallback_TlsFailure_FallsBackToHttpAndSupportsCacheRead()
        {
            // 1. HTTPS 报 TLS 握手异常 → 回退到 HTTP 并拿到周额度
            var schemes = new List<bool>();
            var fallback = await GeminiService.QueryLocalLanguageServerWithSchemeFallbackAsync(
                53575, HubCsrf, useHttps: true, allowHttpFallback: true,
                (https, body, ct) =>
                {
                    schemes.Add(https);
                    if (https)
                        throw new HttpRequestException("The SSL connection could not be established.", new AuthenticationException("Cannot determine the frame size"));
                    return Task.FromResult<string?>(GeminiQuotaFixtures.RealSummaryWithGeminiGroup);
                }, CancellationToken.None);

            Assert.NotNull(fallback);
            Assert.Equal(new[] { true, false }, schemes);
            Assert.False(fallback!.Value.UsedHttps);
            Assert.False(fallback.Value.FromCache);
            Assert.NotNull(fallback.Value.Weekly);

            // 2. HTTPS 握手失败 → HTTP 强制刷新超时 → HTTP 读缓存命中
            var calls = new List<(bool Https, string Body)>();
            var httpCache = await GeminiService.QueryLocalLanguageServerWithSchemeFallbackAsync(
                53575, HubCsrf, useHttps: true, allowHttpFallback: true,
                (https, body, ct) =>
                {
                    calls.Add((https, body));
                    if (https)
                        throw new HttpRequestException(HttpRequestError.SecureConnectionError, "TLS failed");
                    if (body.Contains("true", StringComparison.Ordinal))
                        throw new TaskCanceledException("timeout");
                    return Task.FromResult<string?>(GeminiQuotaFixtures.RealSummaryWithGeminiGroup);
                }, CancellationToken.None);

            Assert.NotNull(httpCache);
            Assert.Equal(new[] { (true, "{\"force_refresh\": true}"), (false, "{\"force_refresh\": true}"), (false, "{\"force_refresh\": false}") }, calls);
            Assert.False(httpCache!.Value.UsedHttps);
            Assert.True(httpCache.Value.FromCache);
            Assert.NotNull(httpCache.Value.Weekly);
        }

        [Fact]
        public async Task SchemeFallback_NonTlsFailureOrPinnedHttps_DoesNotFallBackToHttp()
        {
            // 连接被拒（非 TLS）：不回退到 HTTP
            var refusedSchemes = new List<bool>();
            var refused = await GeminiService.QueryLocalLanguageServerWithSchemeFallbackAsync(
                53575, HubCsrf, useHttps: true, allowHttpFallback: true,
                (https, body, ct) =>
                {
                    refusedSchemes.Add(https);
                    throw new HttpRequestException("Connection refused", new SocketException((int)SocketError.ConnectionRefused));
                }, CancellationToken.None);
            Assert.Null(refused);
            Assert.Equal(new[] { true }, refusedSchemes);

            // 明确锁定 HTTPS（allowHttpFallback=false）：TLS 失败也不回退到 HTTP
            var pinnedSchemes = new List<bool>();
            var pinned = await GeminiService.QueryLocalLanguageServerWithSchemeFallbackAsync(
                53575, HubCsrf, useHttps: true, allowHttpFallback: false,
                (https, body, ct) =>
                {
                    pinnedSchemes.Add(https);
                    throw new HttpRequestException(HttpRequestError.SecureConnectionError, "TLS failed");
                }, CancellationToken.None);
            Assert.Null(pinned);
            Assert.Equal(new[] { true }, pinnedSchemes);
        }
    }
}
