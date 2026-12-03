import XCTest
import SQLite3
@testable import AIQuotaWidget

final class CursorDashboardTests: XCTestCase {
    @MainActor
    func testAuthenticatedCountsTakePriorityOverBalance() async throws {
        var dashboard = CursorDashboardUsage()
        dashboard.read = { url in
            switch url.path {
            case "/api/dashboard/v2/query-billing-items":
                return Data(#"{"data":[{"billingItemId":"r","eventTime":"2026-12-02T13:30:00Z","displayExtras":{"model":"fixture"},"usage":{"completion-text-tokens":"12"}}]}"#.utf8)
            case "/api/auth/me": return Data(#"{"sub":"current-account"}"#.utf8)
            case "/api/usage":
                XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                               [URLQueryItem(name: "user", value: "current-account")])
                return Data(#"{"gpt-4":{"numRequests":262,"maxRequestUsage":500}}"#.utf8)
            case "/api/usage-summary":
                return Data(#"{"membershipType":"pro","individualUsage":{"plan":{"limit":2000,"remaining":1708}}}"#.utf8)
            default: throw QuotaError.unsupported
            }
        }
        let (snapshot, account) = try await dashboard.fetchQuota(mode: .auto)
        XCTAssertEqual(account, "current-account")
        let history = try await dashboard.recentRequests()
        XCTAssertEqual(snapshot.cursorRequestCount, .limited(used: 262, total: 500))
        XCTAssertEqual(history.first?.totalTokens, 12)
        XCTAssertEqual(snapshot.mode, .legacy)
        XCTAssertEqual(snapshot.planName, "PRO")
    }

    @MainActor
    func testHistoryFailureRecoveryAndAccountSwitch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', 'cursor-safe-storage:v1:test');
            """, nil, nil, nil), SQLITE_OK)

        let settings = AppSettings(defaults: defaults)
        settings.enabledTabs = [.cursor]
        settings.selectedTab = .cursor
        settings.cursorDashboardEnabled = true
        var account = "A"
        var delayedPage: CheckedContinuation<Data, Never>?
        var holdNextPage = false
        var pauseHistory = true
        var failHistory = false
        var empty = false
        var dashboard = CursorDashboardUsage()
        dashboard.read = { url in
            switch url.path {
            case "/api/auth/me": return Data("{\"sub\":\"\(account)\"}".utf8)
            case "/api/usage": return Data(#"{"gpt-4":{"numRequests":73,"maxRequestUsage":500}}"#.utf8)
            case "/api/usage-summary": return Data(#"{"membershipType":"pro"}"#.utf8)
            case "/api/dashboard/v2/query-billing-items":
                if holdNextPage {
                    holdNextPage = false
                    return await withCheckedContinuation { delayedPage = $0 }
                }
                while pauseHistory { try await Task.sleep(nanoseconds: 5_000_000) }
                if failHistory { throw QuotaError.timeout }
                if empty { return Data(#"{"data":[]}"#.utf8) }
                return Data(#"{"data":[{"billingItemId":"r","eventTime":"2026-12-02T13:30:00Z","displayExtras":{"model":"fixture"},"totalTokens":"123"}]}"#.utf8)
            default: throw QuotaError.unsupported
            }
        }
        dashboard.legacyHistory = {
            if failHistory { throw QuotaError.timeout }
            return []
        }
        let service = QuotaService(settings: settings, credentialStore: CredentialStore(dbURL: url), dashboard: dashboard)
        defer { service.stop() }
        func waitFor(_ matches: (QuotaSnapshot) -> Bool) async throws -> QuotaSnapshot {
            for _ in 0..<300 {
                if case .loaded(let snapshot) = service.cursorState, matches(snapshot) { return snapshot }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw QuotaError.timeout
        }
        service.start()
        let early = try await waitFor { $0.cursorRequestCount == .limited(used: 73, total: 500) }
        XCTAssertNil(early.recentRequests)
        pauseHistory = false
        let first = try await waitFor { $0.recentRequests?.first?.totalTokens == 123 }
        XCTAssertNil(first.recentRequests?.first?.inputTokens)
        failHistory = true
        service.refreshNow()
        let stale = try await waitFor { $0.historyRefreshFailed }
        XCTAssertEqual(stale.recentRequests, first.recentRequests)
        XCTAssertEqual(stale.historyUpdatedAt, first.historyUpdatedAt)
        empty = true
        failHistory = false
        service.refreshNow()
        _ = try await waitFor { $0.recentRequests == [] && !$0.historyRefreshFailed }
        empty = false
        service.refreshNow()
        _ = try await waitFor { $0.recentRequests?.first?.totalTokens == 123 }
        account = "B"
        failHistory = true
        service.refreshNow()
        let switched = try await waitFor { $0.historyRefreshFailed && $0.recentRequests == nil }
        XCTAssertNil(switched.historyUpdatedAt)

        // A cancelled page from B finishes after the new A snapshot has already loaded.
        holdNextPage = true
        failHistory = false
        service.refreshNow()
        _ = try await waitFor { _ in delayedPage != nil }
        account = "A"
        service.refreshNow()
        _ = try await waitFor { $0.recentRequests?.first?.totalTokens == 123 }
        let pending = try XCTUnwrap(delayedPage)
        pending.resume(returning: Data(#"{"data":[{"billingItemId":"stale-B","eventTime":"2026-12-02T13:30:00Z","displayExtras":{"model":"B"},"totalTokens":"999"}]}"#.utf8))
        try await Task.sleep(nanoseconds: 30_000_000)
        guard case .loaded(let latest) = service.cursorState else { throw QuotaError.unsupported }
        XCTAssertEqual(latest.recentRequests?.first?.id, "r")
    }

    @MainActor
    func testMalformedHistoryCannotClearCachedRows() throws {
        XCTAssertThrowsError(try QuotaService.cursorUsageEvents(Data(#"{"usageEventsDisplay":[{}]}"#.utf8)))
        XCTAssertThrowsError(try QuotaService.cursorUsageEvents(Data("{}".utf8)))
        let empty = try QuotaService.cursorUsageEvents(Data(#"{"usageEventsDisplay":[]}"#.utf8))
        XCTAssertEqual(empty, [])
    }

    @MainActor
    func testDashboardRedirectClassification() throws {
        let endpoint = URL(string: "https://cursor.com/api/usage-summary")!
        for (address, status, auth) in [(endpoint.absoluteString, 401, true),
                                        ("https://cursor.com/api/auth/login", 200, true),
                                        ("https://authenticator.cursor.sh/sign-in", 200, true),
                                        ("https://cursor.com/unavailable", 200, false),
                                        ("https://example.invalid/login", 401, false)] {
            let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: address)!, statusCode: status,
                                                         httpVersion: nil, headerFields: nil))
            let error = try XCTUnwrap(CursorDashboardRequest.responseError(response, endpoint: endpoint))
            XCTAssertEqual((error as? CredentialError) == .protectedToken, auth)
        }
    }

    func testMissingUsageDoesNotFabricateRemainingCount() throws {
        let json = JSONDigger(["gpt-4": ["maxRequestUsage": 500]])
        XCTAssertNil(CursorLegacyProvider.snapshot(json, planName: nil))
    }

    func testSelectedPoolAndAccountBalanceAreIndependent() throws {
        let data = Data(#"{"individualUsage":{"plan":{"enabled":true,"limit":2000,"remaining":484,"apiPercentUsed":1,"autoPercentUsed":3}},"membershipType":"pro","billingCycleEnd":"2026-12-18T00:00:00Z"}"#.utf8)
        let api = try CursorDashboardUsage.snapshot(data, mode: .api)
        let auto = try CursorDashboardUsage.snapshot(data, mode: .auto)
        XCTAssertEqual(api.remainingPercent, 99)
        XCTAssertEqual(auto.remainingPercent, 97)
        XCTAssertEqual(api.primaryText, "$4.84 left")
        XCTAssertNotNil(api.resetAt)
    }

    func testMissingOrDisabledUsageDoesNotProduceZeroPercent() {
        for json in ["{}", #"{"individualUsage":{"plan":{"limit":2000}}}"#,
                     #"{"individualUsage":{"plan":{"enabled":false,"remaining":0,"limit":2000}}}"#] {
            XCTAssertThrowsError(try CursorDashboardUsage.snapshot(Data(json.utf8), mode: .auto))
        }
    }
}
