using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using TokenBar.Services;
using Xunit;

namespace TokenBar.Tests
{
    /// <summary>
    /// Gemini 远程链路与本地通道用例共用的响应样本。
    /// 「真实」的响应来自 2026-12-05 的只读探针（账号标识已脱敏），与修复计划 r2 的附录 A 逐字一致；
    /// 「合成」的响应在名字与注释里标明。
    /// </summary>
    internal static class GeminiQuotaFixtures
    {
        public const string Daily = "https://daily-cloudcode-pa.googleapis.com";
        public const string Prod = "https://cloudcode-pa.googleapis.com";

        /// <summary>
        /// 真实（附录 A.1）：两个端点在 2.25.0 / 2.38.0 / 裸 UA 下返回的都是这一份——只有 Claude/GPT 组，
        /// 没有 Gemini 组。顶层直接是 groups，没有 response 包装。
        /// </summary>
        public const string RealSummaryWithoutGeminiGroup =
            "{\"groups\":[{\"buckets\":[{\"bucketId\":\"3p-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":1},{\"bucketId\":\"3p-5h\",\"displayName\":\"Five Hour Limit Remaining\",\"window\":\"5h\",\"remainingFraction\":1}],\"displayName\":\"Claude and GPT models\",\"description\":\"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5\"}],\"description\":\"Within each group, models share a weekly limit and a 5-hour limit. Quota is consumed proportionally to the cost of the tokens. Thus, limits will last longer with shorter tasks or using more cost-effective models. The 5-hour limit smooths out aggregate demand to fairly distribute global capacity across all users, while your weekly limit is tied directly to your individual tier.\"}";

        /// <summary>
        /// 真实（附录 A.3）：本地 language_server 2.38.0 的响应，Gemini Models 组带 weekly 与 5h 两个桶。
        /// 目前唯一一份「真实响应含周额度」的样本，R2 与 R7 的正向断言都用它。
        /// </summary>
        public const string RealSummaryWithGeminiGroup =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini Models\",\"description\":\"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon), Orchestrator (Argon)\",\"buckets\":[{\"bucketId\":\"gemini-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":0.6210005,\"resetTime\":\"2026-12-08T13:17:58Z\"},{\"bucketId\":\"gemini-5h\",\"displayName\":\"Five Hour Limit Remaining\",\"window\":\"5h\",\"remainingFraction\":0.9641071,\"resetTime\":\"2026-12-04T20:10:36Z\"}]},{\"displayName\":\"Claude and GPT models\",\"description\":\"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5\",\"buckets\":[{\"bucketId\":\"3p-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":1},{\"bucketId\":\"3p-5h\",\"displayName\":\"Five Hour Limit Remaining\",\"window\":\"5h\",\"remainingFraction\":1}]}]}}";

        /// <summary>
        /// 真实（附录 A.2）：fetchAvailableModels 里与额度有关的部分。17 个模型的 quotaInfo 逐字保留，
        /// 裁掉了 supportedMimeTypes、modelExperiments 等与额度无关的长字段。
        /// gemini* 条目是 5 小时口径：0.9154256 / 05:40:46Z。
        /// </summary>
        public const string RealModels = """
            {
              "models": {
                "gemini-3.8-flash-tiered": {"displayName": "Gemini 3.8 Flash (tiered)", "model": "gemini-3.8-flash-tiered", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-3.1-flash-lite": {"displayName": "Gemini 3.1 Flash-Lite", "model": "gemini-3.1-flash-lite", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-3.5-flash-lite": {"displayName": "Gemini 3.5 Flash-Lite", "model": "gemini-3.5-flash-lite", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-4-hydrogen-sonar": {"displayName": "Gemini 4 Hydrogen Sonar", "model": "gemini-4-hydrogen-sonar", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-3.1-flash-image": {"displayName": "Gemini 3.1 Flash Image", "model": "gemini-3.1-flash-image", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-2.5-flash-lite": {"displayName": "Gemini 2.5 Flash-Lite", "model": "gemini-2.5-flash-lite", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-3-flash": {"displayName": "Gemini 3 Flash", "model": "gemini-3-flash", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-2.5-flash": {"displayName": "Gemini 2.5 Flash", "model": "gemini-2.5-flash", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "gemini-2.5-flash-thinking": {"displayName": "Gemini 2.5 Flash Thinking", "model": "gemini-2.5-flash-thinking", "quotaInfo": {"remainingFraction": 0.9154256, "resetTime": "2026-12-05T05:40:46Z"}},
                "claude-opus-5-5-high": {"displayName": "Claude Opus 5.5 (high)", "model": "claude-opus-5-5-high", "quotaInfo": {"remainingFraction": 1, "resetTime": "2026-12-06T06:46:27Z"}},
                "claude-opus-5-5-medium": {"displayName": "Claude Opus 5.5 (medium)", "model": "claude-opus-5-5-medium", "quotaInfo": {"remainingFraction": 1, "resetTime": "2026-12-06T06:46:27Z"}},
                "claude-opus-5-5-low": {"displayName": "Claude Opus 5.5 (low)", "model": "claude-opus-5-5-low", "quotaInfo": {"remainingFraction": 1, "resetTime": "2026-12-06T06:46:27Z"}},
                "claude-sonnet-5-5-high": {"displayName": "Claude Sonnet 5.5 (high)", "model": "claude-sonnet-5-5-high", "quotaInfo": {"remainingFraction": 1, "resetTime": "2026-12-06T06:46:27Z"}},
                "claude-sonnet-5-5-medium": {"displayName": "Claude Sonnet 5.5 (medium)", "model": "claude-sonnet-5-5-medium", "quotaInfo": {"remainingFraction": 1, "resetTime": "2026-12-06T06:46:27Z"}},
                "claude-sonnet-5-5-low": {"displayName": "Claude Sonnet 5.5 (low)", "model": "claude-sonnet-5-5-low", "quotaInfo": {"remainingFraction": 1, "resetTime": "2026-12-06T06:46:27Z"}},
                "tab_flash_lite_preview": {"displayName": "Tab Flash Lite", "model": "tab_flash_lite_preview", "quotaInfo": {"remainingFraction": 1}},
                "tab_jump_flash_lite_preview": {"displayName": "Tab Jump Flash Lite", "model": "tab_jump_flash_lite_preview", "quotaInfo": {"remainingFraction": 1}}
              }
            }
            """;

        private const string ClaudeAndGptGroup =
            "{\"displayName\":\"Claude and GPT models\",\"description\":\"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5\",\"buckets\":[{\"bucketId\":\"3p-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":1},{\"bucketId\":\"3p-5h\",\"displayName\":\"Five Hour Limit Remaining\",\"window\":\"5h\",\"remainingFraction\":1}]}";

        private const string GeminiFiveHourBucket =
            "{\"bucketId\":\"gemini-5h\",\"displayName\":\"Five Hour Limit Remaining\",\"window\":\"5h\",\"remainingFraction\":0.9641071,\"resetTime\":\"2026-12-04T20:10:36Z\"}";

        /// <summary>合成（附录 A.4）：附录 A.3 的 Gemini 组去掉 gemini-weekly 桶，只剩 5h 桶。</summary>
        public const string SyntheticFiveHourOnly =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini Models\",\"buckets\":[" + GeminiFiveHourBucket + "]}," + ClaudeAndGptGroup + "]}}";

        /// <summary>合成（附录 A.4）：附录 A.3 的 Gemini 组去掉 gemini-5h 桶，只剩周桶。</summary>
        public const string SyntheticWeeklyOnly =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini Models\",\"buckets\":[{\"bucketId\":\"gemini-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":0.6210005,\"resetTime\":\"2026-12-08T13:17:58Z\"}]}," + ClaudeAndGptGroup + "]}}";

        /// <summary>合成（附录 A.4）：周桶的字段名全换了——解析器认不出，判据必须仍然报「有周额度」。</summary>
        public const string SyntheticRenamedWeeklyWindowKind =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini Models\",\"buckets\":[{\"windowKind\":\"weekly\",\"remainingFractionValue\":0.6210005,\"resetTime\":\"2026-12-08T13:17:58Z\"}," + GeminiFiveHourBucket + "]}," + ClaudeAndGptGroup + "]}}";

        /// <summary>合成（附录 A.4）：周桶只剩显示名里带 Weekly、数值换了字段名。</summary>
        public const string SyntheticRenamedWeeklyGemini7d =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini Models\",\"buckets\":[{\"bucketId\":\"gemini-7d\",\"displayName\":\"Weekly Limit Remaining\",\"remainingFractionValue\":0.6210005}," + GeminiFiveHourBucket + "]}," + ClaudeAndGptGroup + "]}}";

        /// <summary>合成（附录 A.4）：周桶的数值嵌在 remaining 对象里——解析器本来就支持的形态，判据要认得。</summary>
        public const string SyntheticNestedRemaining =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini Models\",\"buckets\":[{\"window\":\"weekly\",\"remaining\":{\"remainingFraction\":0.6210005},\"resetTime\":\"2026-12-08T13:17:58Z\"}," + GeminiFiveHourBucket + "]}," + ClaudeAndGptGroup + "]}}";

        /// <summary>合成：只有 Argon 组——裁决件 §2.6 记载的已知形态，scoped 窗口有，账户级的 5h 与周窗都没有。</summary>
        public const string SyntheticArgonOnly =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini 4 Argon\",\"buckets\":[{\"bucketId\":\"argon-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":0.2859,\"resetTime\":\"2030-01-01T00:00:00Z\"}]}]}}";

        /// <summary>合成：两个非 Argon 的 Gemini 组，周桶在第二个组里。解析器只采纳 Gemini Models 组，判据却看所有组——
        /// 两者在这里有意分叉（判据保持独立），运行期的 WARN 文案要把两种可能都写出来。</summary>
        public const string SyntheticWeeklyInSecondGeminiGroup =
            "{\"response\":{\"groups\":[{\"displayName\":\"Gemini Models\",\"buckets\":[" + GeminiFiveHourBucket + "]},{\"displayName\":\"Gemini 4 Pro\",\"buckets\":[{\"bucketId\":\"pro-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":0.5,\"resetTime\":\"2030-01-01T00:00:00Z\"}]}," + ClaudeAndGptGroup + "]}}";

        public static string[] RenamedWeeklySummaries() =>
            new[] { SyntheticRenamedWeeklyWindowKind, SyntheticRenamedWeeklyGemini7d };
    }

    /// <summary>
    /// 假的配额后端：按端点回响应，记下请求序列。没配置的端点视为用例写错，直接抛。
    /// </summary>
    internal sealed class FakeQuotaBackend
    {
        private readonly List<(string Kind, string BaseUrl)> _requests = new();
        private readonly Dictionary<string, Func<Task<string>>> _summary = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, Func<Task<string>>> _models = new(StringComparer.OrdinalIgnoreCase);

        public IReadOnlyList<(string Kind, string BaseUrl)> Requests => _requests;

        public void SummaryReturns(string baseUrl, string body) => _summary[baseUrl] = () => Task.FromResult(body);
        public void SummaryThrows(string baseUrl, Exception exception) => _summary[baseUrl] = () => Task.FromException<string>(exception);
        public void ModelsReturns(string baseUrl, string body) => _models[baseUrl] = () => Task.FromResult(body);

        public Task<string> PostSummary(string baseUrl, CancellationToken ct) => Send("summary", _summary, baseUrl);
        public Task<string> PostModels(string baseUrl, CancellationToken ct) => Send("models", _models, baseUrl);

        private Task<string> Send(string kind, Dictionary<string, Func<Task<string>>> routes, string baseUrl)
        {
            _requests.Add((kind, baseUrl));
            return routes.TryGetValue(baseUrl, out var handler)
                ? handler()
                : Task.FromException<string>(new InvalidOperationException($"{kind} stub missing for {baseUrl}"));
        }
    }

    /// <summary>
    /// Gemini 远程链路的逐端点规则（R1、R7）。守的是「Gemini 卡片缺周额度」那次静默退化：
    /// 两个端点都不再返回 Gemini 组时，旧代码一声不响地退到按模型回退，只产 5 小时窗，
    /// 卡片上看起来和正常结果一模一样。
    /// </summary>
    public class GeminiQuotaRemoteChainTests
    {
        private static Task<GeminiService.RemoteQuotaOutcome> Resolve(FakeQuotaBackend backend) =>
            GeminiService.ResolveRemoteQuotaAsync(
                new[] { GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.Prod },
                backend.PostSummary, backend.PostModels, CancellationToken.None);

        [Fact]
        public async Task RealCapturedResponses_ProduceDegradedOutcomeAndWarn_R1()
        {
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.ModelsReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealModels);

            var outcome = await Resolve(backend);

            Assert.True(outcome.UsedModelFallback);
            Assert.True(outcome.WeeklyMissing);
            Assert.Null(outcome.Weekly);
            Assert.Null(outcome.ScopedWeekly);
            Assert.Equal(8.457, outcome.FiveHour!.UsedPercentage, 3);
            Assert.Contains("Claude and GPT models", outcome.Diagnostics);
            var warning = Assert.Single(outcome.Warnings);
            Assert.Contains("daily-cloudcode-pa.googleapis.com", warning);
            Assert.Contains("cloudcode-pa.googleapis.com", warning);
            Assert.Contains("Claude and GPT models", warning);
            Assert.Equal(
                new[]
                {
                    ("summary", GeminiQuotaFixtures.Daily),
                    ("summary", GeminiQuotaFixtures.Prod),
                    ("models", GeminiQuotaFixtures.Daily),
                },
                backend.Requests);
        }

        [Fact]
        public async Task RealCapturedResponses_MatchWhatTheCardShowed()
        {
            // 把「卡片数据来自回退」这条推断变成可执行断言：回退推算的剩余 91.54% 四舍五入为 92，
            // 与浮窗 09:40 的直读一致
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.ModelsReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealModels);

            var outcome = await Resolve(backend);

            Assert.Equal(92, Math.Round(outcome.FiveHour!.RemainingPercentage));
            Assert.False(outcome.FiveHour.IsIdle);
        }

        [Fact]
        public async Task FirstEndpointWithoutTargetGroup_SecondWithFullGroup_RestoresBothWindows()
        {
            // 「周额度回来了」的正向用例，与 R1 的「已经报警」是两回事
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithGeminiGroup);

            var outcome = await Resolve(backend);

            Assert.Equal(3.589, outcome.FiveHour!.UsedPercentage, 3);
            Assert.Equal(37.900, outcome.Weekly!.UsedPercentage, 3);
            Assert.False(outcome.WeeklyMissing);
            Assert.False(outcome.UsedModelFallback);
            Assert.Empty(outcome.Warnings);
            // 次端点给了完整组：没有走模型回退
            Assert.Equal(
                new[] { ("summary", GeminiQuotaFixtures.Daily), ("summary", GeminiQuotaFixtures.Prod) },
                backend.Requests);
        }

        [Fact]
        public async Task FirstEndpointFiveHourOnly_LaterEndpointWeeklyIsNotAdopted_AndDegradationIsFlagged()
        {
            // 端点级原子：首端点只有 5h 桶时不拿后端点的周窗来补（它可能来自另一套恒满的账本），
            // 周窗留空，但必须留痕
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.SyntheticFiveHourOnly);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithGeminiGroup);

            var outcome = await Resolve(backend);

            Assert.Equal(new[] { ("summary", GeminiQuotaFixtures.Daily) }, backend.Requests);
            Assert.NotNull(outcome.FiveHour);
            Assert.Null(outcome.Weekly);
            Assert.True(outcome.WeeklyMissing);
            Assert.DoesNotContain(outcome.Warnings, w => w.Contains("含周额度特征", StringComparison.Ordinal));
            var warning = Assert.Single(outcome.Warnings);
            Assert.Contains("gemini 远程链路退化", warning);
        }

        [Fact]
        public async Task FirstEndpointWeeklyOnly_NoFiveHourFromLaterEndpoint()
        {
            // 对称方向：首端点只有周桶时同样不补 5 小时窗
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.SyntheticWeeklyOnly);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithGeminiGroup);

            var outcome = await Resolve(backend);

            Assert.Equal(new[] { ("summary", GeminiQuotaFixtures.Daily) }, backend.Requests);
            Assert.Null(outcome.FiveHour);
            Assert.NotNull(outcome.Weekly);
            Assert.False(outcome.WeeklyMissing);
            Assert.Empty(outcome.Warnings);
        }

        [Fact]
        public async Task FirstEndpointThrows_SwallowedExceptionIsRecordedAndSecondEndpointUsed()
        {
            // 第一遍：超时。HttpClient 超时抛的是 TaskCanceledException，而调用方的 ct 并没有取消
            var backend = new FakeQuotaBackend();
            backend.SummaryThrows(GeminiQuotaFixtures.Daily, new TaskCanceledException("simulated timeout"));
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithGeminiGroup);

            var outcome = await Resolve(backend);

            Assert.NotNull(outcome.Weekly);
            Assert.Contains("daily-cloudcode-pa.googleapis.com: 异常 TaskCanceledException（已吞掉）", outcome.Diagnostics);

            // 第二遍：200，但内容不是 JSON。诊断行记的是异常的实际类型名——JsonDocument.Parse 抛的是
            // JsonException 的派生类，那个类型在 .NET 8 的引用程序集里不可按名引用，从一次真实解析失败里取
            string invalidJsonTypeName;
            try
            {
                JsonDocument.Parse("<html>upstream error</html>");
                invalidJsonTypeName = nameof(JsonException);
            }
            catch (JsonException ex)
            {
                invalidJsonTypeName = ex.GetType().Name;
            }

            backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, "<html>upstream error</html>");
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithGeminiGroup);

            outcome = await Resolve(backend);

            Assert.NotNull(outcome.Weekly);
            Assert.Contains($"daily-cloudcode-pa.googleapis.com: 异常 {invalidJsonTypeName}（已吞掉）", outcome.Diagnostics);
        }

        [Fact]
        public async Task AllEndpointsReturnInvalidJson_ThrowsLastError()
        {
            // 全部端点都是「200 但不是 JSON」：按异常处理，抛最后一个异常，不进模型回退
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, "<html>bad gateway</html>");
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, "{not json");

            var exception = await Assert.ThrowsAnyAsync<Exception>(() => Resolve(backend));

            // JsonDocument.Parse 抛的是 JsonException 的派生类（JsonReaderException）
            Assert.IsAssignableFrom<JsonException>(exception);
            Assert.DoesNotContain(backend.Requests, r => r.Kind == "models");
        }

        [Theory]
        [InlineData(GeminiQuotaFixtures.SyntheticRenamedWeeklyWindowKind)]
        [InlineData(GeminiQuotaFixtures.SyntheticRenamedWeeklyGemini7d)]
        public async Task ResponseLooksLikeWeeklyButParserMisses_SelfCheckWarning(string renamedWeeklySummary)
        {
            // R2 的运行期落点：后端改了桶字段名，判据报有、解析器报无
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, renamedWeeklySummary);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, renamedWeeklySummary);

            var outcome = await Resolve(backend);

            Assert.NotNull(outcome.FiveHour);
            Assert.Null(outcome.Weekly);
            Assert.Contains(outcome.Warnings, w => w.Contains("含周额度特征，但采纳的组里解析不出周桶", StringComparison.Ordinal));
            Assert.Contains(outcome.Warnings, w => w.StartsWith("gemini 远程链路退化", StringComparison.Ordinal));
        }

        [Fact]
        public async Task ArgonOnlyResponse_FlagsMissingAccountWeekly_AndSaysArgonIsSeparate()
        {
            // 已知形态（裁决件 §2.6）：只有按模型圈定的 Argon 额度，账户级的 5h 与周窗都没有。
            // 周窗缺失照样要标记（卡片提示与 Argon 行并存），WARN 里说明 Argon 另计，不误报成字段名变更
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.SyntheticArgonOnly);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.SyntheticArgonOnly);

            var outcome = await Resolve(backend);

            Assert.Null(outcome.FiveHour);
            Assert.Null(outcome.Weekly);
            Assert.Equal(71.41, outcome.ScopedWeekly!.UsedPercentage, 2);
            Assert.True(outcome.WeeklyMissing);
            var warning = Assert.Single(outcome.Warnings);
            Assert.Contains("gemini 远程链路退化", warning);
            Assert.Contains("没有账户级的周桶（按模型圈定的额度另计）", warning);
        }

        [Fact]
        public async Task WeeklyBucketInAnotherGeminiGroup_SelfCheckWarningNamesBothPossibilities()
        {
            // 判据看所有 Gemini 组、解析器只采纳 Gemini Models 组：周桶落在第二个组时两者有意分叉。
            // WARN 不能一口咬定「字段名变了」，要把「周桶在别的组里」也写出来
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.SyntheticWeeklyInSecondGeminiGroup);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.SyntheticWeeklyInSecondGeminiGroup);

            var outcome = await Resolve(backend);

            Assert.NotNull(outcome.FiveHour);
            Assert.Null(outcome.Weekly);
            Assert.Contains(outcome.Warnings, w => w.Contains("含周额度特征，但采纳的组里解析不出周桶", StringComparison.Ordinal));
            Assert.Contains(outcome.Warnings, w => w.Contains("或周桶在别的组里", StringComparison.Ordinal));
        }

        public static TheoryData<string, string> AdoptedResponseCombos()
        {
            return new TheoryData<string, string>
            {
                { "真实-无组", "真实-无组" },
                { "真实-无组", "真实-完整组" },
                { "真实-无组", "合成-仅5h桶" },
                { "真实-无组", "合成-仅周桶" },
                { "真实-完整组", "真实-无组" },
                { "合成-仅5h桶", "真实-完整组" },
                { "合成-仅5h桶", "真实-无组" },
                { "合成-仅周桶", "真实-完整组" },
                { "合成-仅周桶", "合成-仅5h桶" },
            };
        }

        private static string ResponseNamed(string name) => name switch
        {
            "真实-无组" => GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup,
            "真实-完整组" => GeminiQuotaFixtures.RealSummaryWithGeminiGroup,
            "合成-仅5h桶" => GeminiQuotaFixtures.SyntheticFiveHourOnly,
            "合成-仅周桶" => GeminiQuotaFixtures.SyntheticWeeklyOnly,
            _ => throw new ArgumentOutOfRangeException(nameof(name), name, "unknown fixture"),
        };

        [Theory]
        [MemberData(nameof(AdoptedResponseCombos))]
        public async Task WeeklyInAdoptedResponse_AlwaysYieldsWeeklyWindow_R7(string firstName, string secondName)
        {
            var first = ResponseNamed(firstName);
            var second = ResponseNamed(secondName);
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, first);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, second);
            backend.ModelsReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealModels);

            var outcome = await Resolve(backend);

            // 预期被采纳的端点由输入静态决定，不从被测代码的请求记录反推：首端点给出任一目标窗口就采纳首端点，
            // 只有首端点一个窗口都没有（「真实-无组」）才轮到次端点。先核对实际请求序列与预期一致——
            // 否则解析或采纳逻辑退化成「跳过首端点」时，按请求记录反推会跟着错、照样放行
            var firstIsAdopted = firstName != "真实-无组";
            var expectedSummaryHosts = firstIsAdopted
                ? new[] { GeminiQuotaFixtures.Daily }
                : new[] { GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.Prod };
            Assert.Equal(expectedSummaryHosts, backend.Requests.Where(r => r.Kind == "summary").Select(r => r.BaseUrl));

            var adopted = firstIsAdopted ? first : second;
            // 判据直接看响应，不经过被测的解析器
            var hasWeekly = GeminiService.LooksLikeGeminiWeeklyPresent(adopted);

            // U1 / U2：没有「解析不出就跳过」的分支
            if (hasWeekly) Assert.NotNull(outcome.Weekly);
            else Assert.Null(outcome.Weekly);

            // U3：缺周窗必留痕
            if (outcome.Weekly == null)
            {
                Assert.True(outcome.WeeklyMissing);
                Assert.NotEmpty(outcome.Warnings);
            }
        }

        [Fact]
        public async Task BothEndpointsThrow_ThrowsLastError()
        {
            var last = new HttpRequestException("connection refused (second)");
            var backend = new FakeQuotaBackend();
            backend.SummaryThrows(GeminiQuotaFixtures.Daily, new HttpRequestException("connection refused (first)"));
            backend.SummaryThrows(GeminiQuotaFixtures.Prod, last);

            var exception = await Assert.ThrowsAsync<HttpRequestException>(() => Resolve(backend));

            Assert.Same(last, exception);
            Assert.Equal(2, backend.Requests.Count);
        }

        [Fact]
        public async Task FirstEndpointAuthRejected_DoesNotTrySecond()
        {
            // 401/403 是令牌级问题，换端点救不了：立即上抛，交给上层刷新重试
            var backend = new FakeQuotaBackend();
            backend.SummaryThrows(GeminiQuotaFixtures.Daily, new GeminiService.QuotaAuthException());
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithGeminiGroup);

            await Assert.ThrowsAsync<GeminiService.QuotaAuthException>(() => Resolve(backend));

            Assert.Equal(new[] { ("summary", GeminiQuotaFixtures.Daily) }, backend.Requests);
        }

        [Fact]
        public async Task CallerCancellation_IsNotSwallowed()
        {
            using var cts = new CancellationTokenSource();
            cts.Cancel();
            var backend = new FakeQuotaBackend();
            backend.SummaryThrows(GeminiQuotaFixtures.Daily, new OperationCanceledException(cts.Token));
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithGeminiGroup);

            await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
                GeminiService.ResolveRemoteQuotaAsync(
                    new[] { GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.Prod },
                    backend.PostSummary, backend.PostModels, cts.Token));

            Assert.Equal(new[] { ("summary", GeminiQuotaFixtures.Daily) }, backend.Requests);
        }

        [Fact]
        public async Task FallbackWithoutGeminiModels_ThrowsInsteadOfReturningEmptyResult()
        {
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.ModelsReturns(GeminiQuotaFixtures.Daily, """{"models":{"claude-opus-5-5-high":{"quotaInfo":{"remainingFraction":1}}}}""");

            await Assert.ThrowsAsync<Exception>(() => Resolve(backend));
        }

        [Fact]
        public async Task ModelsFallback_SkipsNonGeminiModels_AndTakesTheTightestGeminiQuota()
        {
            // 模型键以 gemini 开头才会被采纳，claude 与 tab 条目必须被跳过；多个 gemini 取最紧的
            var models = """
                {"models":{
                  "gemini-2.5-flash":{"quotaInfo":{"remainingFraction":0.9154256,"resetTime":"2026-12-05T05:40:46Z"}},
                  "gemini-3-flash":{"quotaInfo":{"remainingFraction":0.5,"resetTime":"2026-12-05T05:40:46Z"}},
                  "gemini-no-quota":{"displayName":"no quotaInfo here"},
                  "claude-opus-5-5-high":{"quotaInfo":{"remainingFraction":0.1,"resetTime":"2026-12-05T05:40:46Z"}},
                  "tab_flash_lite_preview":{"quotaInfo":{"remainingFraction":0}}
                }}
                """;

            var window = GeminiService.ParseAntigravityModelsFallback(models);

            Assert.NotNull(window);
            Assert.Equal(50.0, window!.UsedPercentage, 3);
        }

        // ---- 退化告警的级别：稳态降为 INFO，原因变化才再 WARN ----

        private static async Task<string> ResolveRealDegradationWarning()
        {
            var backend = new FakeQuotaBackend();
            backend.SummaryReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.SummaryReturns(GeminiQuotaFixtures.Prod, GeminiQuotaFixtures.RealSummaryWithoutGeminiGroup);
            backend.ModelsReturns(GeminiQuotaFixtures.Daily, GeminiQuotaFixtures.RealModels);
            return Assert.Single((await Resolve(backend)).Warnings);
        }

        [Fact]
        public async Task RemoteWarning_RealDegradationLine_IsKeyedByCauseNotByDiagnostics()
        {
            // 真实响应解出来的退化行必须能被识别：带前缀，去重键只含原因、不含逐端点诊断（那里的耗时每轮都变）
            var warning = await ResolveRealDegradationWarning();

            Assert.StartsWith(GeminiService.RemoteDegradationPrefix, warning);
            Assert.Contains(GeminiService.RemoteDegradationDiagnosticsSeparator, warning);
            // 键 = 行首到「。各端点：」之前，原因连前缀一起记
            Assert.Equal(
                $"{GeminiService.RemoteDegradationPrefix}没拿到周额度。原因=各端点均无 Gemini 组，进入按模型回退",
                GeminiService.RemoteDegradationKey(warning));
        }

        [Fact]
        public async Task RemoteWarning_SteadyDegradationIsDemotedToInfo_UntilCauseChanges()
        {
            // Antigravity 没开时每轮都走按模型回退：同一原因只 WARN 一次，之后降为 INFO，逐端点诊断仍随每轮的 INFO 行留痕
            var warning = await ResolveRealDegradationWarning();

            // 第一次退化：WARN，记住原因
            var (warn, remembered) = GeminiService.ClassifyRemoteWarning(warning, lastDegradation: null);
            Assert.True(warn);
            Assert.Equal(GeminiService.RemoteDegradationKey(warning), remembered);

            // 下一轮原因相同：降为 INFO，记住的原因不变
            var (steadyWarn, steadyRemembered) = GeminiService.ClassifyRemoteWarning(warning, lastDegradation: remembered);
            Assert.False(steadyWarn);
            Assert.Equal(remembered, steadyRemembered);

            // 原因变了（比如某个端点回了只有 5h 桶的 Gemini 组）：重新 WARN
            var newCause = $"{GeminiService.RemoteDegradationPrefix}没拿到周额度。原因=端点 {GeminiQuotaFixtures.Daily} 的响应里没有可解析的周桶{GeminiService.RemoteDegradationDiagnosticsSeparator}…";
            var (changedWarn, changedRemembered) = GeminiService.ClassifyRemoteWarning(newCause, lastDegradation: remembered);
            Assert.True(changedWarn);
            Assert.NotEqual(remembered, changedRemembered);

            // 判据自检不是退化行：每轮都 WARN，也不动去重状态
            const string selfCheck = "gemini 端点 daily-cloudcode-pa.googleapis.com 的响应含周额度特征，但采纳的组里解析不出周桶（桶字段名可能已变，或周桶在别的组里）：groups=[…]";
            var (selfCheckWarn, selfCheckRemembered) = GeminiService.ClassifyRemoteWarning(selfCheck, lastDegradation: changedRemembered);
            Assert.True(selfCheckWarn);
            Assert.Equal(changedRemembered, selfCheckRemembered);
        }
    }
}
