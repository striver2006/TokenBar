import XCTest
@testable import TokenBar

/// 与 Windows 端 GeminiQuotaFixtures 同一批响应样本。「真实」的来自 2026-12-05 的只读探针
/// （账号标识已脱敏），与修复计划 r2 的附录 A 逐字一致；「合成」的在名字与注释里标明。
enum GeminiWeeklyQuotaFixtures {
    static let dailyHost = "daily-cloudcode-pa.googleapis.com"
    static let prodHost = "cloudcode-pa.googleapis.com"

    /// 真实（附录 A.1）：两个端点在 2.25.0 / 2.38.0 / 裸 UA 下返回的都是这一份——只有 Claude/GPT 组。
    /// 顶层直接是 groups，没有 response 包装。
    static let realSummaryWithoutGeminiGroup = """
    {"groups":[{"buckets":[{"bucketId":"3p-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":1},{"bucketId":"3p-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":1}],"displayName":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5"}],"description":"Within each group, models share a weekly limit and a 5-hour limit. Quota is consumed proportionally to the cost of the tokens. Thus, limits will last longer with shorter tasks or using more cost-effective models. The 5-hour limit smooths out aggregate demand to fairly distribute global capacity across all users, while your weekly limit is tied directly to your individual tier."}
    """

    /// 真实（附录 A.3）：本地 language_server 2.38.0 的响应，Gemini Models 组带 weekly 与 5h 两个桶。
    /// 目前唯一一份「真实响应含周额度」的样本，R2 与 R7 的正向断言都用它。
    static let realSummaryWithGeminiGroup = """
    {"response":{"groups":[{"displayName":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon), Orchestrator (Argon)","buckets":[{"bucketId":"gemini-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.6210005,"resetTime":"2026-12-08T13:17:58Z"},{"bucketId":"gemini-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":0.9641071,"resetTime":"2026-12-04T20:10:36Z"}]},{"displayName":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5","buckets":[{"bucketId":"3p-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":1},{"bucketId":"3p-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":1}]}]}}
    """

    /// 真实（附录 A.2）：fetchAvailableModels 里与额度有关的部分。17 个模型的 quotaInfo 逐字保留，
    /// 裁掉了 supportedMimeTypes、modelExperiments 等与额度无关的长字段。
    /// gemini* 条目是 5 小时口径：0.9154256 / 05:40:46Z。
    static let realModels = """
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
    """

    private static let claudeAndGptGroup = "{\"displayName\":\"Claude and GPT models\",\"description\":\"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5\",\"buckets\":[{\"bucketId\":\"3p-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":1},{\"bucketId\":\"3p-5h\",\"displayName\":\"Five Hour Limit Remaining\",\"window\":\"5h\",\"remainingFraction\":1}]}"

    private static let geminiFiveHourBucket = "{\"bucketId\":\"gemini-5h\",\"displayName\":\"Five Hour Limit Remaining\",\"window\":\"5h\",\"remainingFraction\":0.9641071,\"resetTime\":\"2026-12-04T20:10:36Z\"}"

    private static let geminiGroup = "{\"displayName\":\"Gemini Models\",\"buckets\":["
    static let wrappedGroups = "{\"response\":{\"groups\":["

    /// 合成（附录 A.4）：附录 A.3 的 Gemini 组去掉 gemini-weekly 桶，只剩 5h 桶。
    static let syntheticFiveHourOnly = wrappedGroups + geminiGroup + geminiFiveHourBucket + "]}," + claudeAndGptGroup + "]}}"

    /// 合成（附录 A.4）：附录 A.3 的 Gemini 组去掉 gemini-5h 桶，只剩周桶。
    static let syntheticWeeklyOnly = wrappedGroups + geminiGroup + "{\"bucketId\":\"gemini-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":0.6210005,\"resetTime\":\"2026-12-08T13:17:58Z\"}]}," + claudeAndGptGroup + "]}}"

    /// 合成（附录 A.4）：周桶的字段名全换了——解析器认不出，判据必须仍然报「有周额度」。
    static let syntheticRenamedWeeklyWindowKind = wrappedGroups + geminiGroup + "{\"windowKind\":\"weekly\",\"remainingFractionValue\":0.6210005,\"resetTime\":\"2026-12-08T13:17:58Z\"}," + geminiFiveHourBucket + "]}," + claudeAndGptGroup + "]}}"

    /// 合成（附录 A.4）：周桶只剩显示名里带 Weekly、数值换了字段名。
    static let syntheticRenamedWeeklyGemini7d = wrappedGroups + geminiGroup + "{\"bucketId\":\"gemini-7d\",\"displayName\":\"Weekly Limit Remaining\",\"remainingFractionValue\":0.6210005}," + geminiFiveHourBucket + "]}," + claudeAndGptGroup + "]}}"

    /// 合成（附录 A.4）：周桶的数值嵌在 remaining 对象里——解析器本来就支持的形态，判据要认得。
    static let syntheticNestedRemaining = wrappedGroups + geminiGroup + "{\"window\":\"weekly\",\"remaining\":{\"remainingFraction\":0.6210005},\"resetTime\":\"2026-12-08T13:17:58Z\"}," + geminiFiveHourBucket + "]}," + claudeAndGptGroup + "]}}"

    /// 合成：只有 Argon 组——裁决件 §2.6 记载的已知形态，scoped 窗口有，账户级的 5h 与周窗都没有。
    static let syntheticArgonOnly = wrappedGroups + "{\"displayName\":\"Gemini 4 Argon\",\"buckets\":[{\"bucketId\":\"argon-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":0.2859,\"resetTime\":\"2030-01-01T00:00:00Z\"}]}]}}"

    /// 合成：两个非 Argon 的 Gemini 组，周桶在第二个组里。解析器只采纳 Gemini Models 组，判据却看所有组——
    /// 两者在这里有意分叉（判据保持独立），运行期的 WARN 文案要把两种可能都写出来。
    static let syntheticWeeklyInSecondGeminiGroup = wrappedGroups + geminiGroup + geminiFiveHourBucket + "]},{\"displayName\":\"Gemini 4 Pro\",\"buckets\":[{\"bucketId\":\"pro-weekly\",\"displayName\":\"Weekly Limit Remaining\",\"window\":\"weekly\",\"remainingFraction\":0.5,\"resetTime\":\"2030-01-01T00:00:00Z\"}]}," + claudeAndGptGroup + "]}}"

    static var renamedWeeklySummaries: [String] {
        [syntheticRenamedWeeklyWindowKind, syntheticRenamedWeeklyGemini7d]
    }

    /// hub 发现文件样本（合成）：字段与 Windows 实机 hub_54544.json 同形，令牌是固定的测试串。
    static func hubFile(pid: Int, httpsPort: Int, token: String, lsVersion: String = "2.38.0") -> String {
        "{\"pid\":\(pid),\"httpsPort\":\(httpsPort),\"httpPort\":54544,\"lsVersion\":\"\(lsVersion)\",\"csrfToken\":\"\(token)\"}"
    }

    /// 一眼可辨的固定占位串，不是真实令牌
    static let hubCsrf = "fixture-csrf"
    static let languageServerPid: pid_t = 84392
    static let httpsPort = 54543
}

/// 远程链路的假配额后端：按 host + 接口回响应体，记下请求序列；没登记的当作连不上。
/// 同一个 daily 主机上，汇总与模型两个接口要回不同的体——只按 host 分流的 fixture 不够用。
private actor GeminiRouteFixture {
    private(set) var requests: [(kind: String, host: String)] = []
    private var bodies: [String: String] = [:]
    private var statuses: [String: Int] = [:]
    private var failures: [String: Error] = [:]

    private func key(_ host: String, _ kind: String) -> String {
        host + "|" + kind
    }

    func summary(_ body: String, host: String) { bodies[key(host, "summary")] = body }
    func models(_ body: String, host: String) { bodies[key(host, "models")] = body }
    func summaryStatus(_ code: Int, host: String) { statuses[key(host, "summary")] = code }
    func summaryFails(_ error: Error, host: String) { failures[key(host, "summary")] = error }

    func send(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = request.url!
        let host = url.host ?? ""
        let kind = url.path.contains("fetchAvailableModels") ? "models" : "summary"
        let route = key(host, kind)
        requests.append((kind, host))
        if let error = failures[route] { throw error }
        let code = statuses[route] ?? 200
        // 只登记了状态码（如 401）而没给响应体：按空响应体返回那个状态码，别当成连不上
        let body = bodies[route] ?? (statuses[route] != nil ? "" : nil)
        guard let body else { throw URLError(.cannotConnectToHost) }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}

/// 记录 send 收到的请求体。@unchecked Sendable：只在本用例的串行调用里读写。
private final class RequestRecorder: @unchecked Sendable {
    private(set) var bodies: [String] = []

    func record(_ request: URLRequest) {
        bodies.append(String(data: request.httpBody ?? Data(), encoding: .utf8) ?? "")
    }
}

/// Gemini 周额度缺失的回归用例（R1、R2、R4 的日志半截、R5、R7、R8），与 Windows 端
/// GeminiQuotaRemoteChainTests / GeminiLocalChannelTests 一一对应，方法名以 R 编号结尾。
/// 守的是两次静默退化：远程链路两端点都不再返回 Gemini 组时一声不响地退到按模型回退；
/// IDE 升到 2.38.0 后 CSRF token 只写进 hub 发现文件、旧代码不读，本地通道静默未命中。
final class GeminiWeeklyQuotaRegressionTests: XCTestCase {
    private typealias Fixtures = GeminiWeeklyQuotaFixtures

    override func tearDown() {
        // 官方端点的偏好会落盘；测试进程里不能让用例之间串味
        UserDefaults.standard.removeObject(forKey: GeminiService.preferredCloudCodeEndpointKey)
        super.tearDown()
    }

    private func service(_ fixture: GeminiRouteFixture) -> GeminiService {
        UserDefaults.standard.removeObject(forKey: GeminiService.preferredCloudCodeEndpointKey)
        return GeminiService(tokenRefreshEnvironment: .init(candidates: { [] }, send: { try await fixture.send($0) }))
    }

    private func json(_ body: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
    }

    private func resolve(_ fixture: GeminiRouteFixture) async throws -> GeminiService.RemoteQuotaOutcome {
        try await service(fixture).fetchAntigravityQuotaOutcome(accessToken: "fixture-access")
    }

    // MARK: - 远程链路（R1、R7）

    func testRealCapturedResponsesProduceDegradedOutcomeAndWarn_R1() async throws {
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.realSummaryWithoutGeminiGroup, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.realSummaryWithoutGeminiGroup, host: Fixtures.prodHost)
        await fixture.models(Fixtures.realModels, host: Fixtures.dailyHost)

        let outcome = try await resolve(fixture)

        XCTAssertTrue(outcome.usedModelFallback)
        XCTAssertTrue(outcome.weeklyMissing)
        XCTAssertNil(outcome.weekly)
        XCTAssertEqual(outcome.fiveHour?.usedPercentage ?? 0, 8.457, accuracy: 0.001)
        XCTAssertTrue(outcome.diagnostics.contains("Claude and GPT models"))
        XCTAssertEqual(outcome.warnings.count, 1, "退化必留痕，且不该误报自检")
        let warning = try XCTUnwrap(outcome.warnings.first)
        XCTAssertTrue(warning.contains(Fixtures.dailyHost))
        XCTAssertTrue(warning.contains(Fixtures.prodHost))
        XCTAssertTrue(warning.contains("Claude and GPT models"))

        let requests = await fixture.requests
        XCTAssertEqual(requests.map { $0.kind }, ["summary", "summary", "models"])
        XCTAssertEqual(requests.map { $0.host }, [Fixtures.dailyHost, Fixtures.prodHost, Fixtures.dailyHost])
    }

    func testRealCapturedResponsesMatchWhatTheCardShowed() async throws {
        // 把「卡片数据来自回退」这条推断变成可执行断言：回退推算的剩余 91.54% 四舍五入为 92
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.realSummaryWithoutGeminiGroup, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.realSummaryWithoutGeminiGroup, host: Fixtures.prodHost)
        await fixture.models(Fixtures.realModels, host: Fixtures.dailyHost)

        let outcome = try await resolve(fixture)

        XCTAssertEqual((outcome.fiveHour?.remainingPercentage ?? 0).rounded(), 92, accuracy: 0.001)
        XCTAssertEqual(outcome.fiveHour?.isIdle, false)
    }

    func testFirstEndpointWithoutTargetGroupSecondWithFullGroupRestoresBothWindows() async throws {
        // 「周额度回来了」的正向用例，与 R1 的「已经报警」是两回事
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.realSummaryWithoutGeminiGroup, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.realSummaryWithGeminiGroup, host: Fixtures.prodHost)

        let outcome = try await resolve(fixture)

        XCTAssertEqual(outcome.fiveHour?.usedPercentage ?? 0, 3.589, accuracy: 0.001)
        XCTAssertEqual(outcome.weekly?.usedPercentage ?? 0, 37.900, accuracy: 0.001)
        XCTAssertFalse(outcome.weeklyMissing)
        XCTAssertFalse(outcome.usedModelFallback)
        XCTAssertTrue(outcome.warnings.isEmpty)
        // 次端点给了完整组：没有走模型回退
        let requests = await fixture.requests
        XCTAssertEqual(requests.map { $0.kind }, ["summary", "summary"])
    }

    func testFirstEndpointFiveHourOnlyLaterEndpointWeeklyIsNotAdoptedAndDegradationIsFlagged() async throws {
        // 端点级原子：首端点只有 5h 桶时不拿后端点的周窗来补（它可能来自另一套恒满的账本），
        // 周窗留空，但必须留痕
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.syntheticFiveHourOnly, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.realSummaryWithGeminiGroup, host: Fixtures.prodHost)

        let outcome = try await resolve(fixture)

        let requests = await fixture.requests
        XCTAssertEqual(requests.map { $0.host }, [Fixtures.dailyHost], "次端点没有被请求")
        XCTAssertNotNil(outcome.fiveHour)
        XCTAssertNil(outcome.weekly)
        XCTAssertTrue(outcome.weeklyMissing)
        XCTAssertEqual(outcome.warnings.count, 1, "这份响应本来就没有周额度：只有退化 WARN，没有自检 WARN")
        XCTAssertTrue(outcome.warnings[0].contains("gemini 远程链路退化"))
    }

    func testFirstEndpointWeeklyOnlyNoFiveHourFromLaterEndpoint() async throws {
        // 对称方向：首端点只有周桶时同样不补 5 小时窗
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.syntheticWeeklyOnly, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.realSummaryWithGeminiGroup, host: Fixtures.prodHost)

        let outcome = try await resolve(fixture)

        let requests = await fixture.requests
        XCTAssertEqual(requests.map { $0.host }, [Fixtures.dailyHost], "次端点没有被请求")
        XCTAssertNil(outcome.fiveHour)
        XCTAssertNotNil(outcome.weekly)
        XCTAssertFalse(outcome.weeklyMissing)
        XCTAssertTrue(outcome.warnings.isEmpty)
    }

    func testFirstEndpointThrowsSwallowedExceptionIsRecordedAndSecondEndpointUsed() async throws {
        // 第一遍：超时。调用方的任务并没有取消，异常被吞掉后换下一个端点
        let timeoutFixture = GeminiRouteFixture()
        await timeoutFixture.summaryFails(URLError(.timedOut), host: Fixtures.dailyHost)
        await timeoutFixture.summary(Fixtures.realSummaryWithGeminiGroup, host: Fixtures.prodHost)

        var outcome = try await resolve(timeoutFixture)

        XCTAssertNotNil(outcome.weekly)
        XCTAssertTrue(outcome.diagnostics.contains("异常 URLError（已吞掉）"), outcome.diagnostics)

        // 第二遍：200，但内容不是 JSON。诊断行记的是异常的实际类型名，这里只断言形态
        let invalidJsonFixture = GeminiRouteFixture()
        await invalidJsonFixture.summary("<html>upstream error</html>", host: Fixtures.dailyHost)
        await invalidJsonFixture.summary(Fixtures.realSummaryWithGeminiGroup, host: Fixtures.prodHost)

        outcome = try await resolve(invalidJsonFixture)

        XCTAssertNotNil(outcome.weekly)
        XCTAssertTrue(outcome.diagnostics.contains(Fixtures.dailyHost + ": 异常 "), outcome.diagnostics)
        XCTAssertTrue(outcome.diagnostics.contains("（已吞掉）"), outcome.diagnostics)
    }

    func testAllEndpointsReturnInvalidJsonThrowsLastError() async throws {
        // 全部端点都是「200 但不是 JSON」：按异常处理，抛最后一个异常，不进模型回退
        let fixture = GeminiRouteFixture()
        await fixture.summary("<html>bad gateway</html>", host: Fixtures.dailyHost)
        await fixture.summary("{not json", host: Fixtures.prodHost)

        do {
            _ = try await resolve(fixture)
            XCTFail("应当抛出最后一个异常")
        } catch {
            // Darwin 上任何 Swift Error 都能桥接成 NSError，`is NSError` 恒真；按域与码认「响应解析失败」那个错误
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, "GeminiService", "实际抛出的是 \(nsError.domain) \(nsError.code)")
            XCTAssertEqual(nsError.code, 0)
            XCTAssertFalse(error is URLError)
        }
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.kind == "models" }, "没有合法的汇总响应时不能进模型回退")
    }

    func testResponseLooksLikeWeeklyButParserMissesSelfCheckWarning() async throws {
        // R2 的运行期落点：后端改了桶字段名，判据报有、解析器报无
        for renamed in Fixtures.renamedWeeklySummaries {
            let fixture = GeminiRouteFixture()
            await fixture.summary(renamed, host: Fixtures.dailyHost)
            await fixture.summary(renamed, host: Fixtures.prodHost)

            let outcome = try await resolve(fixture)

            XCTAssertNotNil(outcome.fiveHour, renamed)
            XCTAssertNil(outcome.weekly, renamed)
            XCTAssertTrue(outcome.warnings.contains { $0.contains("含周额度特征，但采纳的组里解析不出周桶") }, renamed)
            XCTAssertTrue(outcome.warnings.contains { $0.hasPrefix("gemini 远程链路退化") }, renamed)
        }
    }

    func testArgonOnlyResponseFlagsMissingAccountWeeklyAndSaysArgonIsSeparate() async throws {
        // 已知形态（裁决件 §2.6）：只有按模型圈定的 Argon 额度，账户级的 5h 与周窗都没有。
        // 周窗缺失照样要标记（卡片提示与 Argon 行并存），WARN 里说明 Argon 另计，不误报成字段名变更
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.syntheticArgonOnly, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.syntheticArgonOnly, host: Fixtures.prodHost)

        let outcome = try await resolve(fixture)

        XCTAssertNil(outcome.fiveHour)
        XCTAssertNil(outcome.weekly)
        XCTAssertEqual(outcome.scopedWeekly?.usedPercentage ?? 0, 71.41, accuracy: 0.01)
        XCTAssertTrue(outcome.weeklyMissing)
        XCTAssertEqual(outcome.warnings.count, 1)
        XCTAssertTrue(outcome.warnings.first?.contains("没有账户级的周桶（按模型圈定的额度另计）") == true)
    }

    func testWeeklyBucketInAnotherGeminiGroupSelfCheckWarningNamesBothPossibilities() async throws {
        // 判据看所有 Gemini 组、解析器只采纳 Gemini Models 组：周桶落在第二个组时两者有意分叉。
        // WARN 不能一口咬定「字段名变了」，要把「周桶在别的组里」也写出来
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.syntheticWeeklyInSecondGeminiGroup, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.syntheticWeeklyInSecondGeminiGroup, host: Fixtures.prodHost)

        let outcome = try await resolve(fixture)

        XCTAssertNotNil(outcome.fiveHour)
        XCTAssertNil(outcome.weekly)
        XCTAssertTrue(outcome.warnings.contains { $0.contains("含周额度特征，但采纳的组里解析不出周桶") })
        XCTAssertTrue(outcome.warnings.contains { $0.contains("或周桶在别的组里") })
    }

    func testWeeklyInAdoptedResponseAlwaysYieldsWeeklyWindow_R7() async throws {
        // 无条件断言：分支条件只取决于「被采纳的响应里有没有周额度」，不取决于解析器解析出了什么
        let real = Fixtures.realSummaryWithGeminiGroup
        let noGroup = Fixtures.realSummaryWithoutGeminiGroup
        let fiveOnly = Fixtures.syntheticFiveHourOnly
        let weeklyOnly = Fixtures.syntheticWeeklyOnly
        let combos: [(first: String, second: String)] = [
            (first: noGroup, second: noGroup),
            (first: noGroup, second: real),
            (first: noGroup, second: fiveOnly),
            (first: noGroup, second: weeklyOnly),
            (first: real, second: noGroup),
            (first: fiveOnly, second: real),
            (first: fiveOnly, second: noGroup),
            (first: weeklyOnly, second: real),
            (first: weeklyOnly, second: fiveOnly),
        ]

        for combo in combos {
            let fixture = GeminiRouteFixture()
            await fixture.summary(combo.first, host: Fixtures.dailyHost)
            await fixture.summary(combo.second, host: Fixtures.prodHost)
            await fixture.models(Fixtures.realModels, host: Fixtures.dailyHost)

            let outcome = try await resolve(fixture)

            // 预期被采纳的端点由输入静态决定，不从被测代码的请求记录反推：首端点给出任一目标窗口就采纳首端点，
            // 只有首端点一个窗口都没有（真实-无组）才轮到次端点。先核对实际请求序列与预期一致——
            // 否则解析或采纳逻辑退化成「跳过首端点」时，按请求记录反推会跟着错、照样放行
            let firstIsAdopted = combo.first != noGroup
            let expectedSummaryHosts = firstIsAdopted ? [Fixtures.dailyHost] : [Fixtures.dailyHost, Fixtures.prodHost]
            let requests = await fixture.requests
            let summaryHosts = requests.filter { $0.kind == "summary" }.map { $0.host }
            let comboLabel = (combo.first == noGroup ? "无组" : "有组") + " / " + (combo.second == noGroup ? "无组" : "有组")
            XCTAssertEqual(summaryHosts, expectedSummaryHosts, comboLabel)

            // 被采纳响应 = 预期被采纳端点的响应。判据直接看响应，不经过被测的解析器
            let adopted = firstIsAdopted ? combo.first : combo.second
            let hasWeekly = GeminiService.looksLikeGeminiWeeklyPresent(try json(adopted))

            // U1 / U2
            if hasWeekly {
                XCTAssertNotNil(outcome.weekly, "响应含周额度，结果必须有周窗：\(summaryHosts)")
            } else {
                XCTAssertNil(outcome.weekly, "响应不含周额度，不能凭空造出周窗：\(summaryHosts)")
            }
            // U3：缺周窗必留痕
            if outcome.weekly == nil {
                XCTAssertTrue(outcome.weeklyMissing)
                XCTAssertFalse(outcome.warnings.isEmpty)
            }
        }
    }

    func testBothEndpointsThrowThrowsLastError() async throws {
        let fixture = GeminiRouteFixture()
        await fixture.summaryFails(URLError(.cannotConnectToHost), host: Fixtures.dailyHost)
        await fixture.summaryFails(URLError(.timedOut), host: Fixtures.prodHost)

        do {
            _ = try await resolve(fixture)
            XCTFail("两个端点都失败时应当抛出异常")
        } catch {
            XCTAssertTrue(error is URLError, "实际抛出的是 \(type(of: error))")
        }
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testFirstEndpointAuthRejectedDoesNotTrySecond() async throws {
        // 401/403 是令牌级问题，换端点救不了：立即上抛，交给上层刷新重试
        let fixture = GeminiRouteFixture()
        await fixture.summaryStatus(401, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.realSummaryWithGeminiGroup, host: Fixtures.prodHost)

        do {
            _ = try await resolve(fixture)
            XCTFail("鉴权被拒时应当上抛")
        } catch {
            XCTAssertTrue(error is GeminiService.QuotaAuthError, "实际抛出的是 \(type(of: error))")
        }
        let requests = await fixture.requests
        XCTAssertEqual(requests.map { $0.host }, [Fixtures.dailyHost], "不换端点")
    }

    func testModelsFallbackSkipsNonGeminiModelsAndTakesTheTightest() throws {
        // 模型键以 gemini 开头才会被采纳，claude 与 tab 条目必须被跳过；多个 gemini 取最紧的
        let models = """
        {"models":{
          "gemini-2.5-flash":{"quotaInfo":{"remainingFraction":0.9154256,"resetTime":"2026-12-05T05:40:46Z"}},
          "gemini-3-flash":{"quotaInfo":{"remainingFraction":0.5,"resetTime":"2026-12-05T05:40:46Z"}},
          "gemini-no-quota":{"displayName":"no quotaInfo here"},
          "claude-opus-5-5-high":{"quotaInfo":{"remainingFraction":0.1,"resetTime":"2026-12-05T05:40:46Z"}},
          "tab_flash_lite_preview":{"quotaInfo":{"remainingFraction":0}}
        }}
        """

        let window = GeminiService.parseAntigravityModelsFallback(try json(models))

        XCTAssertEqual(window?.usedPercentage ?? 0, 50.0, accuracy: 0.001)
    }

    // MARK: - 解析器与判据（R2）

    func testRealSummaryWithGeminiWeeklyAlwaysParsesWeeklyWindow_R2() throws {
        // 先自检 fixture，防止用例失去意义；随后是无条件断言，没有「解析不出就跳过」的分支
        let summary = try json(Fixtures.realSummaryWithGeminiGroup)
        XCTAssertTrue(GeminiService.looksLikeGeminiWeeklyPresent(summary), "fixture 自检失败：真实响应里应当看得出周额度")

        let (fiveHour, weekly, _) = GeminiService.parseGeminiGroupWindows(summary)

        XCTAssertNotNil(fiveHour)
        XCTAssertNotNil(weekly)
        XCTAssertEqual(weekly?.titleKind, .weekly)
        XCTAssertEqual(weekly?.usedPercentage ?? 0, 37.900, accuracy: 0.001)
        XCTAssertEqual(fiveHour?.usedPercentage ?? 0, 3.589, accuracy: 0.001)
    }

    func testWeeklyDetectorIsIndependentOfBucketFieldNames() throws {
        for renamed in Fixtures.renamedWeeklySummaries {
            // 解析器认的是 window / bucketId / displayName 与 remainingFraction，这里一个都没对上
            let summary = try json(renamed)
            let (_, weekly, _) = GeminiService.parseGeminiGroupWindows(summary)
            XCTAssertNil(weekly, renamed)
            XCTAssertTrue(GeminiService.looksLikeGeminiWeeklyPresent(summary), renamed)
        }
        // 真实-无组响应：没有 Gemini 组，判据为假
        XCTAssertFalse(GeminiService.looksLikeGeminiWeeklyPresent(try json(Fixtures.realSummaryWithoutGeminiGroup)))
    }

    func testWeeklyDetectorRecursesIntoNestedRemaining() throws {
        // 嵌套形态解析器本来就认：判据若不递归子树，会报「没有」而解析器给得出周窗，运行期自检就成了假的
        let summary = try json(Fixtures.syntheticNestedRemaining)
        let (_, weekly, _) = GeminiService.parseGeminiGroupWindows(summary)

        XCTAssertNotNil(weekly)
        XCTAssertEqual(weekly?.usedPercentage ?? 0, 37.900, accuracy: 0.001)
        XCTAssertTrue(GeminiService.looksLikeGeminiWeeklyPresent(summary))
    }

    func testDetectorAndParserAgreeOnRealCapturedResponses() throws {
        // 第三份是合成的：只有 Argon 组，scoped 窗口有、周窗没有，判据同样为假
        let argonOnly = Fixtures.wrappedGroups + "{\"displayName\":\"Gemini 4 Argon\",\"buckets\":[{\"window\":\"weekly\",\"remainingFraction\":0.2859,\"resetTime\":\"2030-01-01T00:00:00Z\"}]}]}}"

        for body in [Fixtures.realSummaryWithGeminiGroup, Fixtures.realSummaryWithoutGeminiGroup, argonOnly] {
            let summary = try json(body)
            let (_, weekly, _) = GeminiService.parseGeminiGroupWindows(summary)
            XCTAssertEqual(GeminiService.looksLikeGeminiWeeklyPresent(summary), weekly != nil, body)
        }

        let (_, argonWeekly, argonScoped) = GeminiService.parseGeminiGroupWindows(try json(argonOnly))
        XCTAssertNil(argonWeekly)
        XCTAssertNotNil(argonScoped)
    }

    // MARK: - 本地通道：令牌来源与 hub 发现文件（R4 的日志半截、R5）

    /// 2.38.0 的形态（合成）：argv 里没有 --csrf_token，--cloud_code_endpoint 仍在。
    private static let hubOnlyLanguageServerLine = " 84392 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_version 2.38.0 --cloud_code_endpoint https://daily-cloudcode-pa.googleapis.com\n"
    /// 旧版的形态（合成）：令牌在 argv 里，可执行文件名是 language_server_macos。
    private static let legacyArgvLanguageServerLine = " 4242 /Applications/Antigravity.app/Contents/Resources/app/extensions/language_server_macos --csrf_token=argv-fixture --cloud_code_endpoint https://daily-cloudcode-pa.googleapis.com\n"
    private static let environmentDump = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone HOME=/Users/demo ANTIGRAVITY_SERVER_CSRF_TOKEN=env-fixture\n"
    /// ps eww 对空值变量打印 `KEY= NEXT=…`（合成）：值的后面直接跟着下一个变量。
    private static let environmentDumpEmptyValue = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone ANTIGRAVITY_SERVER_CSRF_TOKEN= HOME=/Users/demo\n"
    /// 值只有空白（合成）。
    private static let environmentDumpBlankValue = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone ANTIGRAVITY_SERVER_CSRF_TOKEN=   HOME=/Users/demo\n"
    /// 可执行文件路径里有空格（合成）：用户目录名含空格时 Antigravity 会装在这种路径下。
    private static let spacedPathLanguageServerLine = " 84392 /Users/John Doe/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone\n"
    private static let spacedPathExecutableList = "  PID COMM\n 84392 /Users/John Doe/Applications/Antigravity.app/Contents/Resources/bin/language_server\n"

    private func hubEntry(
        pid: pid_t = GeminiWeeklyQuotaFixtures.languageServerPid,
        httpsPort: Int = GeminiWeeklyQuotaFixtures.httpsPort,
        token: String? = GeminiWeeklyQuotaFixtures.hubCsrf,
        modifiedAt: Date = Date(timeIntervalSince1970: 1_767_370_800)
    ) -> GeminiService.HubDiscoveryEntry {
        GeminiService.HubDiscoveryEntry(pid: pid, httpsPort: httpsPort, httpPort: 54544, lsVersion: "2.38.0", csrfToken: token, modifiedAt: modifiedAt)
    }

    private func write(_ name: String, into dir: URL, body: String, modified: Date) throws {
        let url = dir.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(body.utf8)))
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    func testScanUsesHubDiscoveryFileWhenArgvAndEnvironmentHaveNoToken() {
        var environmentProbes = 0
        var listeningProbes = 0
        let scan = GeminiService.scanLocalLanguageServers(
            processList: Self.hubOnlyLanguageServerLine,
            environment: { _ in environmentProbes += 1; return nil },
            listeningPorts: { _ in listeningProbes += 1; return [58071] },
            hubEntries: [hubEntry()]
        )

        XCTAssertEqual(scan.candidates.count, 1)
        XCTAssertEqual(scan.candidates.first?.csrfToken, GeminiWeeklyQuotaFixtures.hubCsrf)
        XCTAssertEqual(scan.candidates.first?.ports, [GeminiWeeklyQuotaFixtures.httpsPort], "端口直接取 httpsPort")
        XCTAssertEqual(scan.candidates.first?.tokenSource, .hubDiscovery)
        XCTAssertEqual(scan.candidates.first?.lsVersion, "2.38.0")
        XCTAssertEqual(environmentProbes, 1, "argv 没有令牌时先确认环境变量里也没有，才轮到发现文件")
        XCTAssertEqual(listeningProbes, 0, "令牌来自发现文件时不调 lsof")
        XCTAssertEqual(scan.cloudCodeEndpoint, "https://daily-cloudcode-pa.googleapis.com", "端点跟随不受影响")
    }

    func testScanPrefersEnvironmentOverHubDiscovery() {
        var listeningProbes = 0
        let scan = GeminiService.scanLocalLanguageServers(
            processList: Self.hubOnlyLanguageServerLine,
            environment: { _ in Self.environmentDump },
            listeningPorts: { _ in listeningProbes += 1; return [58071] },
            hubEntries: [hubEntry()]
        )

        XCTAssertEqual(scan.candidates.first?.csrfToken, "env-fixture")
        XCTAssertEqual(scan.candidates.first?.tokenSource, .environment)
        XCTAssertEqual(scan.candidates.first?.ports, [58071], "端口不取自发现文件")
        XCTAssertEqual(scan.candidates.first?.lsVersion, nil)
        XCTAssertEqual(listeningProbes, 1)
    }

    func testScanPrefersArgvOverHubDiscovery() {
        var environmentProbes = 0
        let scan = GeminiService.scanLocalLanguageServers(
            processList: Self.legacyArgvLanguageServerLine,
            environment: { _ in environmentProbes += 1; return nil },
            listeningPorts: { _ in [41234] },
            hubEntries: [hubEntry(pid: 4242)]
        )

        XCTAssertEqual(scan.candidates.first?.csrfToken, "argv-fixture")
        XCTAssertEqual(scan.candidates.first?.tokenSource, .argv)
        XCTAssertEqual(environmentProbes, 0, "argv 里有 token 就不必再读环境")
    }

    func testScanIgnoresHubEntryWhosePidBelongsToAnotherProcess() {
        // pid 会被别的进程复用：进程表里是 tail -f … language_server.log，pid 恰好等于某条发现记录
        let scan = GeminiService.scanLocalLanguageServers(
            processList: " 999 /usr/bin/tail -f /Users/demo/.gemini/antigravity/daemon/language_server.log\n",
            environment: { _ in nil },
            listeningPorts: { _ in [] },
            hubEntries: [hubEntry(pid: 999)]
        )

        XCTAssertTrue(scan.candidates.isEmpty, "pid 不在「存活且真是 language_server」的集合里，发现记录不被选中")
    }

    func testScanFallsThroughToHubWhenEnvironmentValueIsEmptyOrBlank() {
        // 有效性按非空白判定，与 Windows 同口径：空值与空白值都不能挡住发现文件
        let dumps = [Self.environmentDumpEmptyValue, Self.environmentDumpBlankValue]
        for dump in dumps {
            let scan = GeminiService.scanLocalLanguageServers(
                processList: Self.hubOnlyLanguageServerLine,
                environment: { _ in dump },
                listeningPorts: { _ in [58071] },
                hubEntries: [hubEntry()]
            )

            XCTAssertEqual(scan.candidates.first?.csrfToken, GeminiWeeklyQuotaFixtures.hubCsrf, dump)
            XCTAssertEqual(scan.candidates.first?.tokenSource, .hubDiscovery, dump)
            XCTAssertEqual(scan.candidates.first?.ports, [GeminiWeeklyQuotaFixtures.httpsPort], dump)
        }
    }

    func testEnvironmentValueTreatsEmptyValueAsAbsent() {
        // ps eww 对空值变量打印 `KEY= NEXT=…`：不能把下一个变量当成值
        let dump = "/bin/ls --standalone ANTIGRAVITY_SERVER_CSRF_TOKEN= HOME=/Users/demo PATH=/usr/bin"
        XCTAssertNil(GeminiService.environmentValue(dump, key: "ANTIGRAVITY_SERVER_CSRF_TOKEN"))
        XCTAssertNil(GeminiService.environmentValue("/bin/ls --standalone ANTIGRAVITY_SERVER_CSRF_TOKEN=", key: "ANTIGRAVITY_SERVER_CSRF_TOKEN"), "行尾的空值")
        XCTAssertEqual(GeminiService.environmentValue(dump, key: "HOME"), "/Users/demo")
    }

    func testScanReportsNoLanguageServerWhenOnlyUnrelatedProcessesMentionIt() {
        let scan = GeminiService.scanLocalLanguageServers(
            processList: " 999 /usr/bin/tail -f /Users/demo/.gemini/antigravity/daemon/language_server.log\n",
            environment: { _ in nil },
            listeningPorts: { _ in [] }
        )

        XCTAssertFalse(scan.sawLanguageServer, "未命中日志据此报「无 language_server 进程」，而不是「取不到令牌」")
    }

    func testLanguageServerPIDsAcceptExecutablePathsWithSpaces() {
        // 只凭命令行：首个 token 被空格截断成 /Users/John，认不出，但也不会误报
        XCTAssertEqual(GeminiService.languageServerPIDs(in: Self.spacedPathLanguageServerLine), [])
        // 加上 ps -o pid,comm（整行只剩可执行文件路径）就认得
        XCTAssertEqual(GeminiService.languageServerPIDs(in: Self.spacedPathLanguageServerLine, executableList: Self.spacedPathExecutableList), [84392])

        // 发现文件这条路径随之可用
        let scan = GeminiService.scanLocalLanguageServers(
            processList: Self.spacedPathLanguageServerLine,
            environment: { _ in nil },
            listeningPorts: { _ in [] },
            hubEntries: [hubEntry()],
            executableList: Self.spacedPathExecutableList
        )
        XCTAssertEqual(scan.candidates.first?.tokenSource, .hubDiscovery)
        XCTAssertEqual(scan.candidates.first?.csrfToken, GeminiWeeklyQuotaFixtures.hubCsrf)
    }

    func testScanRecordsWhyEachLanguageServerWasSkipped() {
        // 有进程、环境变量里没有令牌、也没有发现记录：记「取不到令牌」
        let noToken = GeminiService.scanLocalLanguageServers(
            processList: Self.hubOnlyLanguageServerLine,
            environment: { _ in nil },
            listeningPorts: { _ in [58071] }
        )
        XCTAssertTrue(noToken.candidates.isEmpty)
        XCTAssertTrue(noToken.sawLanguageServer)
        XCTAssertEqual(noToken.skipReasons.count, 1)
        XCTAssertTrue(noToken.skipReasons[0].contains("取不到令牌"))

        // 有令牌但没有监听端口：记「没有监听端口」
        let noPorts = GeminiService.scanLocalLanguageServers(
            processList: Self.hubOnlyLanguageServerLine,
            environment: { _ in Self.environmentDump },
            listeningPorts: { _ in [] },
            hubEntries: [hubEntry()]
        )
        XCTAssertTrue(noPorts.candidates.isEmpty, "令牌来自环境变量时不拿发现文件的端口")
        XCTAssertEqual(noPorts.skipReasons.count, 1)
        XCTAssertTrue(noPorts.skipReasons[0].contains("没有监听端口"))

        // ps 没有输出：记「进程扫描失败」，而不是「无进程」
        let unavailable = GeminiService.scanLocalLanguageServers(
            processList: nil,
            environment: { _ in nil },
            listeningPorts: { _ in [] }
        )
        XCTAssertTrue(unavailable.processListUnavailable)
        XCTAssertFalse(unavailable.sawLanguageServer)
    }

    func testScanTreatsBlankArgvTokenAsMissing() {
        // --csrf_token= 后面只有空白：视同缺失，继续试环境变量与发现文件（与 Windows 同口径）
        let blankArgvLine = " 84392 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --csrf_token= \t\n"
        var environmentProbes = 0
        let scan = GeminiService.scanLocalLanguageServers(
            processList: blankArgvLine,
            environment: { _ in environmentProbes += 1; return nil },
            listeningPorts: { _ in [] },
            hubEntries: [hubEntry()]
        )

        XCTAssertEqual(scan.candidates.first?.csrfToken, GeminiWeeklyQuotaFixtures.hubCsrf)
        XCTAssertEqual(scan.candidates.first?.tokenSource, .hubDiscovery)
        XCTAssertEqual(environmentProbes, 1, "空白 argv 不挡住后面的来源")
    }

    func testLanguageServerPIDsMatchExecutableNameNotSubstring() {
        let processList = """
        100 /Applications/Safari.app/Contents/MacOS/Safari
        \(Self.hubOnlyLanguageServerLine.trimmingCharacters(in: .whitespacesAndNewlines))
        \(Self.legacyArgvLanguageServerLine.trimmingCharacters(in: .whitespacesAndNewlines))
        999 /usr/bin/tail -f /Users/demo/.gemini/antigravity/daemon/language_server.log
        500 /bin/zsh -c grep language_server /tmp/x.log
        """

        let pids = GeminiService.languageServerPIDs(in: processList)

        XCTAssertEqual(pids, [84392, 4242], "tail / grep 只是提到 language_server，不算；旧版 language_server_macos 算")
    }

    func testParseHubDiscoveryJSON() {
        let modified = Date(timeIntervalSince1970: 1_767_370_800)
        let entry = GeminiService.parseHubDiscoveryJSON(
            GeminiWeeklyQuotaFixtures.hubFile(pid: 84392, httpsPort: 54543, token: "fixture-csrf"), modifiedAt: modified)
        XCTAssertEqual(entry?.pid, 84392)
        XCTAssertEqual(entry?.httpsPort, 54543)
        XCTAssertEqual(entry?.httpPort, 54544)
        XCTAssertEqual(entry?.lsVersion, "2.38.0")
        XCTAssertEqual(entry?.csrfToken, "fixture-csrf")
        XCTAssertEqual(entry?.modifiedAt, modified)

        // 内容不是 JSON、缺字段、类型不对：一律返回 nil
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("not json at all", modifiedAt: modified))
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("[1,2,3]", modifiedAt: modified))
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"pid\":84392,\"httpsPort\":54543}", modifiedAt: modified), "缺令牌")
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"pid\":84392,\"csrfToken\":\"t\"}", modifiedAt: modified), "缺端口")
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"httpsPort\":54543,\"csrfToken\":\"t\"}", modifiedAt: modified), "缺 pid")
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"pid\":84392,\"httpsPort\":70000,\"csrfToken\":\"t\"}", modifiedAt: modified), "端口越界")
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"pid\":true,\"httpsPort\":54543,\"csrfToken\":\"t\"}", modifiedAt: modified), "布尔不是 pid")
    }

    func testSelectHubDiscoveryEntryRequiresLiveLanguageServerPid() {
        let entry = hubEntry()

        XCTAssertNotNil(GeminiService.selectHubDiscoveryEntry([entry], pid: 84392, isLiveLanguageServer: { _ in true }))
        XCTAssertNil(GeminiService.selectHubDiscoveryEntry([entry], pid: 84392, isLiveLanguageServer: { _ in false }), "pid 不在存活集合里就不选")
    }

    func testSelectHubDiscoveryEntryNewestValidFileWins() {
        let older = hubEntry(httpsPort: 40001, modifiedAt: Date(timeIntervalSince1970: 1_767_225_600))
        let newer = hubEntry()
        let blankToken = hubEntry(httpsPort: 40002, token: "   ", modifiedAt: Date(timeIntervalSince1970: 1_767_400_000))
        let otherPid = hubEntry(pid: 999, httpsPort: 40003, modifiedAt: Date(timeIntervalSince1970: 1_767_500_000))
        let live: (pid_t) -> Bool = { _ in true }

        let selected = GeminiService.selectHubDiscoveryEntry([newer, otherPid, older, blankToken], pid: 84392, isLiveLanguageServer: live)
        XCTAssertEqual(selected?.httpsPort, 54543, "同一个 pid 有多份文件时取较新的那份")
        XCTAssertNil(GeminiService.selectHubDiscoveryEntry([blankToken, otherPid], pid: 84392, isLiveLanguageServer: live), "有效条目都没了就选不出")
    }

    func testLoadHubDiscoveryEntriesSkipsCorruptFiles() throws {
        // 读文件那一层：按真实命名 hub_<httpPort>.json 放 4 份——正常、同 pid 的旧文件、csrfToken 为空的文件、内容不是 JSON 的坏文件
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-hub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let older = Date(timeIntervalSince1970: 1_767_225_600)
        let newer = Date(timeIntervalSince1970: 1_767_370_800)
        try write("hub_54544.json", into: dir, body: GeminiWeeklyQuotaFixtures.hubFile(pid: 84392, httpsPort: 54543, token: "fixture-csrf"), modified: newer)
        try write("hub_40001.json", into: dir, body: GeminiWeeklyQuotaFixtures.hubFile(pid: 84392, httpsPort: 40001, token: "stale-token", lsVersion: "2.37.0"), modified: older)
        try write("hub_40002.json", into: dir, body: GeminiWeeklyQuotaFixtures.hubFile(pid: 84392, httpsPort: 40002, token: ""), modified: newer.addingTimeInterval(3600))
        try write("hub_40003.json", into: dir, body: "{ this is not json", modified: newer.addingTimeInterval(7200))
        // 不按 hub_*.json 命名的不读
        try write("notes.json", into: dir, body: GeminiWeeklyQuotaFixtures.hubFile(pid: 84392, httpsPort: 40004, token: "stray"), modified: newer.addingTimeInterval(10800))

        let entries = GeminiService.loadHubDiscoveryEntries(dir: dir)

        XCTAssertEqual(entries.count, 2, "坏文件与空令牌的文件被跳过")
        let selected = GeminiService.selectHubDiscoveryEntry(entries, pid: 84392, isLiveLanguageServer: { _ in true })
        XCTAssertEqual(selected?.httpsPort, 54543, "同一个 pid 有多份文件时取较新的那份")
        XCTAssertEqual(selected?.csrfToken, "fixture-csrf")

        // 目录不存在：返回空，不抛
        XCTAssertEqual(GeminiService.loadHubDiscoveryEntries(dir: dir.appendingPathComponent("missing")).count, 0)
    }

    // MARK: - 强制刷新超时后读缓存（R8）

    func testQueryLanguageServerQuotaForceRefreshTimeoutReadsCache_R8() async {
        let recorder = RequestRecorder()
        let result = await GeminiService.queryLanguageServerQuota(port: 54543, csrfToken: "fixture-csrf") { request in
            recorder.record(request)
            // URLSession 超时抛的是 URLError(.timedOut)，调用方的任务并没有取消
            if recorder.bodies.last == "{\"force_refresh\": true}" {
                throw URLError(.timedOut)
            }
            return (Data(GeminiWeeklyQuotaFixtures.realSummaryWithGeminiGroup.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        XCTAssertEqual(recorder.bodies, ["{\"force_refresh\": true}", "{\"force_refresh\": false}"])
        XCTAssertEqual(result?.fromCache, true)
        XCTAssertNotNil(result?.fiveHour)
        XCTAssertNotNil(result?.weekly)
        XCTAssertTrue(result?.warnings.isEmpty == true)
    }

    func testQueryLanguageServerQuotaNon2xxDoesNotReadCache() async {
        let recorder = RequestRecorder()
        let result = await GeminiService.queryLanguageServerQuota(port: 54543, csrfToken: "fixture-csrf") { request in
            recorder.record(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }

        XCTAssertNil(result)
        XCTAssertEqual(recorder.bodies, ["{\"force_refresh\": true}"])
    }

    func testQueryLanguageServerQuotaEmptyWindowsDoesNotReadCache() async {
        let recorder = RequestRecorder()
        let result = await GeminiService.queryLanguageServerQuota(port: 54543, csrfToken: "fixture-csrf") { request in
            recorder.record(request)
            return (Data("{\"response\":{\"groups\":[]}}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        XCTAssertNil(result)
        XCTAssertEqual(recorder.bodies, ["{\"force_refresh\": true}"])
    }

    func testQueryLanguageServerQuotaConnectionFailureOrCancellationDoesNotReadCache() async {
        let errors: [Error] = [URLError(.cannotConnectToHost), URLError(.cancelled), CancellationError()]
        for error in errors {
            let recorder = RequestRecorder()
            let result = await GeminiService.queryLanguageServerQuota(port: 54543, csrfToken: "fixture-csrf") { request in
                recorder.record(request)
                throw error
            }

            XCTAssertNil(result, "\(error)")
            XCTAssertEqual(recorder.bodies, ["{\"force_refresh\": true}"], "只有超时才重试：\(error)")
        }
    }

    func testQueryLanguageServerQuotaBlankTokenSendsNothing() async {
        let recorder = RequestRecorder()
        let result = await GeminiService.queryLanguageServerQuota(port: 54543, csrfToken: "   ") { request in
            recorder.record(request)
            return (Data(GeminiWeeklyQuotaFixtures.realSummaryWithGeminiGroup.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        XCTAssertNil(result)
        XCTAssertTrue(recorder.bodies.isEmpty)
    }

    func testQueryLanguageServerQuotaReportsWhyItMissed() async {
        // 未命中原因取自最后一次请求，说法与 Windows 的本地通道对齐（连接失败一类两端措辞略有出入），R6 手工验收靠它分诊
        func response(_ body: String, status: Int, to request: URLRequest) -> (Data, URLResponse) {
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)! as URLResponse)
        }

        let non2xx = await GeminiService.queryLanguageServerQuotaWithReason(port: 54543, csrfToken: "fixture-csrf") { request in
            return response("", status: 503, to: request)
        }
        XCTAssertNil(non2xx.result)
        XCTAssertTrue(non2xx.missReason.contains("非 2xx"), non2xx.missReason)

        let emptyWindows = await GeminiService.queryLanguageServerQuotaWithReason(port: 54543, csrfToken: "fixture-csrf") { request in
            return response("{\"response\":{\"groups\":[]}}", status: 200, to: request)
        }
        XCTAssertNil(emptyWindows.result)
        XCTAssertEqual(emptyWindows.missReason, "查询无窗口")

        let invalidJson = await GeminiService.queryLanguageServerQuotaWithReason(port: 54543, csrfToken: "fixture-csrf") { request in
            return response("<html>not the language server</html>", status: 200, to: request)
        }
        XCTAssertEqual(invalidJson.missReason, "响应不是 JSON")

        // 强制刷新与读缓存都超时
        let doubleTimeout = await GeminiService.queryLanguageServerQuotaWithReason(port: 54543, csrfToken: "fixture-csrf") { _ in
            throw URLError(.timedOut)
        }
        XCTAssertNil(doubleTimeout.result)
        XCTAssertTrue(doubleTimeout.missReason.contains("查询超时"), doubleTimeout.missReason)

        let connectionFailure = await GeminiService.queryLanguageServerQuotaWithReason(port: 54543, csrfToken: "fixture-csrf") { _ in
            throw URLError(.cannotConnectToHost)
        }
        XCTAssertTrue(connectionFailure.missReason.hasPrefix("连接失败"), connectionFailure.missReason)

        let cancelled = await GeminiService.queryLanguageServerQuotaWithReason(port: 54543, csrfToken: "fixture-csrf") { _ in
            throw URLError(.cancelled)
        }
        XCTAssertEqual(cancelled.missReason, "调用已取消")

        let hit = await GeminiService.queryLanguageServerQuotaWithReason(port: 54543, csrfToken: "fixture-csrf") { request in
            return response(GeminiWeeklyQuotaFixtures.realSummaryWithGeminiGroup, status: 200, to: request)
        }
        XCTAssertNotNil(hit.result?.weekly)
        XCTAssertEqual(hit.missReason, "")
    }

    func testLocalResponseLooksLikeWeeklyButWeeklyMissingProducesWarning() async {
        // 本地响应与远程响应过同一个解析器：官方客户端的响应若缺周桶，同样不能静默少一行
        for renamed in GeminiWeeklyQuotaFixtures.renamedWeeklySummaries {
            let result = await GeminiService.queryLanguageServerQuota(port: 54543, csrfToken: "fixture-csrf") { request in
                return (Data(renamed.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            XCTAssertNotNil(result?.fiveHour, renamed)
            XCTAssertNil(result?.weekly, renamed)
            XCTAssertEqual(result?.warnings.count, 1, renamed)
            XCTAssertTrue(result?.warnings.first?.contains("含周额度特征，但采纳的组里解析不出周桶") == true, renamed)
        }
    }

    // MARK: - 卡片提示：模型只存语义，文案在渲染期取

    func testWeeklyUnavailableNoteIsSemanticAndLocalizedAtRenderTime() {
        var quota = ProviderQuota(provider: .gemini, isAuthorized: true)
        XCTAssertNil(quota.weeklyUnavailableNote())
        XCTAssertEqual(quota.isWeeklyQuotaUnavailable, false, "默认值：数据完整")
        quota.isWeeklyQuotaUnavailable = true

        // 同一个模型对象，切换界面语言后文案即时跟着变，不用等下一轮刷新。
        // 语言是共享状态：记下原值、无论断言成败都恢复（与 TestHelpers 的 withChineseUI 同一做法）
        let previous = LocalizationManager.shared.currentLanguage
        defer { LocalizationManager.shared.setLanguage(previous) }

        LocalizationManager.shared.setLanguage(.zhHans)
        XCTAssertEqual(quota.weeklyUnavailableNote(), "周额度暂不可用")
        LocalizationManager.shared.setLanguage(.en)
        XCTAssertEqual(quota.weeklyUnavailableNote(), "Weekly quota unavailable")
    }

    // MARK: - 缓存探针超时后不重复查询、退化告警去重

    func testIsJustTimedOutEndpointOnlySkipsSamePortAndToken() {
        // 与 Windows 的 JustTimedOutEndpoint_OnlySkipsTheSamePortAndToken 对应
        let timedOut = GeminiService.CachedLocalServer(
            port: Fixtures.httpsPort, csrfToken: Fixtures.hubCsrf, source: .hubDiscovery, lsVersion: "2.38.0")

        XCTAssertTrue(GeminiService.isJustTimedOutEndpoint(timedOut, port: Fixtures.httpsPort, csrfToken: Fixtures.hubCsrf))
        XCTAssertFalse(GeminiService.isJustTimedOutEndpoint(timedOut, port: Fixtures.httpsPort + 1, csrfToken: Fixtures.hubCsrf))
        XCTAssertFalse(GeminiService.isJustTimedOutEndpoint(timedOut, port: Fixtures.httpsPort, csrfToken: "rotated-token"))
        // 缓存探针是快速失败（没超时），或这一轮根本没走过缓存探针：不跳过任何端点
        XCTAssertFalse(GeminiService.isJustTimedOutEndpoint(nil, port: Fixtures.httpsPort, csrfToken: Fixtures.hubCsrf))
    }

    func testQueryLanguageServerQuotaReportsWhetherItTimedOut() async {
        func response(_ body: String, status: Int = 200, to request: URLRequest) -> (Data, URLResponse) {
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)! as URLResponse)
        }
        let port = Fixtures.httpsPort
        let token = Fixtures.hubCsrf

        // 强制刷新超时、读缓存命中：出现过超时，但结果非空
        let recorder = RequestRecorder()
        let cacheHit = await GeminiService.queryLanguageServerQuotaWithOutcome(port: port, csrfToken: token) { request in
            recorder.record(request)
            if recorder.bodies.last == "{\"force_refresh\": true}" { throw URLError(.timedOut) }
            return response(Fixtures.realSummaryWithGeminiGroup, to: request)
        }
        XCTAssertNotNil(cacheHit.result)
        XCTAssertTrue(cacheHit.timedOut)

        // 强制刷新与读缓存都超时：未命中，且标出超时——扫描阶段据此不再对同一端点问第二遍
        let doubleTimeout = await GeminiService.queryLanguageServerQuotaWithOutcome(port: port, csrfToken: token) { _ in
            throw URLError(.timedOut)
        }
        XCTAssertNil(doubleTimeout.result)
        XCTAssertTrue(doubleTimeout.timedOut)

        // 快速失败（非 2xx、连接被拒）不算超时：重试只要几毫秒，扫描阶段照常再问
        let non2xx = await GeminiService.queryLanguageServerQuotaWithOutcome(port: port, csrfToken: token) { request in
            return response("", status: 503, to: request)
        }
        XCTAssertNil(non2xx.result)
        XCTAssertFalse(non2xx.timedOut)

        let refused = await GeminiService.queryLanguageServerQuotaWithOutcome(port: port, csrfToken: token) { _ in
            throw URLError(.cannotConnectToHost)
        }
        XCTAssertNil(refused.result)
        XCTAssertFalse(refused.timedOut)
    }

    func testClassifyRemoteWarningDemotesSteadyDegradationToInfo() async throws {
        // 与 Windows 的 RemoteWarning_SteadyDegradationIsDemotedToInfo_UntilCauseChanges 对应
        let fixture = GeminiRouteFixture()
        await fixture.summary(Fixtures.realSummaryWithoutGeminiGroup, host: Fixtures.dailyHost)
        await fixture.summary(Fixtures.realSummaryWithoutGeminiGroup, host: Fixtures.prodHost)
        await fixture.models(Fixtures.realModels, host: Fixtures.dailyHost)

        let outcome = try await resolve(fixture)
        let warning = try XCTUnwrap(outcome.warnings.first)
        XCTAssertEqual(outcome.warnings.count, 1)

        // 真实响应解出来的退化行必须能被识别：带前缀，去重键只含原因、不含逐端点诊断（那里的耗时每轮都变）
        XCTAssertTrue(GeminiService.isRemoteDegradation(warning))
        XCTAssertEqual(
            GeminiService.remoteDegradationPrefix + "没拿到周额度。原因=各端点均无 Gemini 组，进入按模型回退",
            GeminiService.remoteDegradationKey(warning))

        // 第一次退化：WARN，记住原因
        let first = GeminiService.classifyRemoteWarning(warning, lastDegradation: nil)
        XCTAssertTrue(first.warn)
        XCTAssertEqual(first.remembered, GeminiService.remoteDegradationKey(warning))

        // 下一轮原因相同：降为 INFO，记住的原因不变
        let steady = GeminiService.classifyRemoteWarning(warning, lastDegradation: first.remembered)
        XCTAssertFalse(steady.warn)
        XCTAssertEqual(steady.remembered, first.remembered)

        // 原因变了（比如某个端点回了只有 5h 桶的 Gemini 组）：重新 WARN
        let newCause = GeminiService.remoteDegradationPrefix + "没拿到周额度。原因=端点 \(Fixtures.dailyHost) 的响应里没有可解析的周桶"
            + GeminiService.remoteDegradationDiagnosticsSeparator + "…"
        let changed = GeminiService.classifyRemoteWarning(newCause, lastDegradation: first.remembered)
        XCTAssertTrue(changed.warn)
        XCTAssertNotEqual(changed.remembered, first.remembered)

        // 判据自检不是退化行：每轮都 WARN，也不动去重状态
        let selfCheck = "gemini 端点 \(Fixtures.dailyHost) 的响应含周额度特征，但采纳的组里解析不出周桶（桶字段名可能已变，或周桶在别的组里）：groups=[]"
        let check = GeminiService.classifyRemoteWarning(selfCheck, lastDegradation: changed.remembered)
        XCTAssertTrue(check.warn)
        XCTAssertEqual(check.remembered, changed.remembered)
    }

    // MARK: - 2.42.0 本地明文 HTTP 端口与 HTTPS→HTTP 回退

    func testParseHubDiscoveryJSONAcceptsHttpOnlyEntryFor2420() {
        let modified = Date(timeIntervalSince1970: 1_767_370_800)
        let httpOnlyJSON = "{\"pid\":77090,\"httpsPort\":0,\"httpPort\":53575,\"lsVersion\":\"2.42.0\",\"csrfToken\":\"fixture-csrf\",\"subclientType\":\"hub\"}"
        let entry = GeminiService.parseHubDiscoveryJSON(httpOnlyJSON, modifiedAt: modified)

        XCTAssertEqual(entry?.pid, 77090)
        XCTAssertEqual(entry?.httpsPort, 0)
        XCTAssertEqual(entry?.httpPort, 53575)
        XCTAssertEqual(entry?.lsVersion, "2.42.0")
        XCTAssertEqual(entry?.preferredEndpoint?.port, 53575)
        XCTAssertEqual(entry?.preferredEndpoint?.useHTTPS, false)

        // 两个端口都为 0 或任一端口越界：整份作废
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"pid\":77090,\"httpsPort\":0,\"httpPort\":0,\"csrfToken\":\"t\"}", modifiedAt: modified))
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"pid\":77090,\"httpsPort\":70000,\"httpPort\":53575,\"csrfToken\":\"t\"}", modifiedAt: modified))
        XCTAssertNil(GeminiService.parseHubDiscoveryJSON("{\"pid\":77090,\"httpsPort\":0,\"httpPort\":70000,\"csrfToken\":\"t\"}", modifiedAt: modified))
    }

    func testScanUsesHttpPortFromHubDiscoveryWhenHttpsPortIsZero() {
        var listeningProbes = 0
        let httpOnly = GeminiService.HubDiscoveryEntry(
            pid: GeminiWeeklyQuotaFixtures.languageServerPid,
            httpsPort: 0,
            httpPort: 53575,
            lsVersion: "2.42.0",
            csrfToken: GeminiWeeklyQuotaFixtures.hubCsrf,
            modifiedAt: Date(timeIntervalSince1970: 1_767_370_800)
        )
        let scan = GeminiService.scanLocalLanguageServers(
            processList: Self.hubOnlyLanguageServerLine,
            environment: { _ in nil },
            listeningPorts: { _ in listeningProbes += 1; return [53575, 53633] },
            hubEntries: [httpOnly]
        )

        XCTAssertEqual(scan.candidates.count, 1)
        XCTAssertEqual(scan.candidates.first?.ports, [53575])
        XCTAssertEqual(scan.candidates.first?.preferredUseHTTPS, false)
        XCTAssertEqual(scan.candidates.first?.tokenSource, .hubDiscovery)
        XCTAssertEqual(scan.candidates.first?.lsVersion, "2.42.0")
        XCTAssertEqual(listeningProbes, 0)
    }

    func testQueryLanguageServerQuotaFallsBackToHttpOnTlsFailure() async {
        final class SchemeRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var schemes: [String] = []
            var bodies: [String] = []
            func record(_ request: URLRequest) {
                lock.lock()
                schemes.append(request.url?.scheme ?? "")
                bodies.append(request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? "")
                lock.unlock()
            }
        }

        // 1. 未知端口协议（allowHTTPFallback: true）：HTTPS 报 URLError -1200 后回退到 HTTP 并拿到周额度
        let recorder = SchemeRecorder()
        let fallback = await GeminiService.queryLanguageServerQuotaWithOutcome(
            port: 53575, csrfToken: "fixture-csrf", useHTTPS: true, allowHTTPFallback: true
        ) { request in
            recorder.record(request)
            if request.url?.scheme == "https" {
                throw URLError(.secureConnectionFailed)
            }
            return (Data(Fixtures.realSummaryWithGeminiGroup.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        XCTAssertEqual(recorder.schemes, ["https", "http"])
        XCTAssertNotNil(fallback.result?.weekly)
        XCTAssertEqual(fallback.result?.usedHTTPS, false)
        XCTAssertEqual(fallback.result?.fromCache, false)
        XCTAssertEqual(fallback.missReason, "")

        // 2. HTTPS 握手失败 → HTTP 强制刷新超时 → HTTP 读缓存命中
        let cacheRecorder = SchemeRecorder()
        let httpCache = await GeminiService.queryLanguageServerQuotaWithOutcome(
            port: 53575, csrfToken: "fixture-csrf", useHTTPS: true, allowHTTPFallback: true
        ) { request in
            cacheRecorder.record(request)
            if request.url?.scheme == "https" {
                throw URLError(.secureConnectionFailed)
            }
            let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if body.contains("true") {
                throw URLError(.timedOut)
            }
            return (Data(Fixtures.realSummaryWithGeminiGroup.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        XCTAssertEqual(cacheRecorder.schemes, ["https", "http", "http"])
        XCTAssertEqual(cacheRecorder.bodies, ["{\"force_refresh\": true}", "{\"force_refresh\": true}", "{\"force_refresh\": false}"])
        XCTAssertNotNil(httpCache.result?.weekly)
        XCTAssertEqual(httpCache.result?.usedHTTPS, false)
        XCTAssertEqual(httpCache.result?.fromCache, true)

        // 3. 连接被拒或明确锁定 HTTPS（allowHTTPFallback: false）：不回退到 HTTP
        let refusedRecorder = SchemeRecorder()
        let refused = await GeminiService.queryLanguageServerQuotaWithOutcome(
            port: 53575, csrfToken: "fixture-csrf", useHTTPS: true, allowHTTPFallback: true
        ) { request in
            refusedRecorder.record(request)
            throw URLError(.cannotConnectToHost)
        }
        XCTAssertNil(refused.result)
        XCTAssertEqual(refusedRecorder.schemes, ["https"])

        let pinnedRecorder = SchemeRecorder()
        let pinned = await GeminiService.queryLanguageServerQuotaWithOutcome(
            port: 53575, csrfToken: "fixture-csrf", useHTTPS: true, allowHTTPFallback: false
        ) { request in
            pinnedRecorder.record(request)
            throw URLError(.secureConnectionFailed)
        }
        XCTAssertNil(pinned.result)
        XCTAssertEqual(pinnedRecorder.schemes, ["https"])
    }
}
