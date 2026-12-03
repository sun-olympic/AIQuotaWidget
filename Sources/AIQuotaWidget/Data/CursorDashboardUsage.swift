import Foundation

@MainActor
struct CursorDashboardUsage {
    var read: @MainActor (URL) async throws -> Data = { try await CursorDashboardRequest(endpoint: $0).read() }
    var legacyHistory: @MainActor () async throws -> [RecentRequest] = { try await CursorDashboardRequest.legacyUsageEvents() }

    func accountID() async throws -> String {
        let profile = try await read(URL(string: "https://cursor.com/api/auth/me")!)
        guard let id = JSONDigger(profile)?.string("sub"), !id.isEmpty else {
            throw QuotaError.decoding("Dashboard account ID missing")
        }
        return id
    }

    func fetchQuota(mode: CursorBillingMode) async throws -> (QuotaSnapshot, String?) {
        async let summary = read(URL(string: "https://cursor.com/api/usage-summary")!)
        let id = try? await accountID()
        var counts: JSONDigger?
        if let id {
            let url = URL(string: "https://cursor.com/api/usage")!.appending(queryItems: [URLQueryItem(name: "user", value: id)])
            counts = try? await JSONDigger(read(url))
        }
        try Task.checkCancellation()
        if let counts, var snapshot = CursorLegacyProvider.snapshot(counts, planName: nil) {
            if let data = try? await summary, let json = JSONDigger(data) {
                snapshot.planName = json.string("membershipType")?.uppercased()
                if snapshot.resetAt == nil {
                    snapshot.resetAt = QuotaNormalizer.dateFromFlexible(json.root["billingCycleEnd"])
                }
            }
            return (snapshot, id)
        }

        var snapshot = try Self.snapshot(try await summary, mode: mode)
        snapshot.cursorRequestCount = counts?.dict("gpt-4")?.root["maxRequestUsage"] is NSNull
            ? .noReportedLimit : .unavailable
        return (snapshot, id)
    }

    func recentRequests() async throws -> [RecentRequest] {
        do {
            let rows = try await billingItems()
            if !rows.isEmpty { return rows }
        } catch is CancellationError { throw CancellationError() }
        catch { /* Older accounts can still expose history through the legacy endpoint. */ }
        try Task.checkCancellation()
        return try await legacyHistory()
    }

    private func billingItems() async throws -> [RecentRequest] {
        let end = Date()
        let formatter = ISO8601DateFormatter()
        let url = URL(string: "https://cursor.com/api/dashboard/v2/query-billing-items")!
        let query = [
            URLQueryItem(name: "scope", value: "user"),
            URLQueryItem(name: "startTime", value: formatter.string(from: end.addingTimeInterval(-30 * 86400))),
            URLQueryItem(name: "endTime", value: formatter.string(from: end)),
            URLQueryItem(name: "pageSize", value: "100")
        ]
        var requests: [RecentRequest] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<10 {
            let page = query + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
            try Task.checkCancellation()
            let data = try await read(url.appending(queryItems: page))
            guard let json = JSONDigger(data), let items = json.root["data"] as? [[String: Any]] else {
                throw QuotaError.decoding("Invalid dashboard billing items")
            }
            requests.append(contentsOf: items.compactMap(Self.billingRequest))
            let latestDay = QuotaService.requestsFromLatestDay(requests)
            guard latestDay.count == requests.count,
                  let next = json.dict("pagination")?.string("nextCursor"), !next.isEmpty,
                  seen.insert(next).inserted else { break }
            cursor = next
        }
        return QuotaService.requestsFromLatestDay(requests)
    }

    private static func billingRequest(_ fields: [String: Any]) -> RecentRequest? {
        let item = JSONDigger(fields)
        guard let id = item.string("billingItemId"),
              let timestamp = QuotaNormalizer.dateFromFlexible(fields["eventTime"]),
              let model = item.dict("displayExtras")?.string("model"), !model.isEmpty,
              item.string("product").map({ $0.lowercased() == "cursor" }) ?? true else { return nil }
        let usage = item.dict("usage")
        return RecentRequest(
            id: id, model: model, timestamp: timestamp,
            inputTokens: usage?.int("prompt-text-tokens") ?? usage?.int("Prompt text tokens"),
            outputTokens: usage?.int("completion-text-tokens") ?? usage?.int("Completion text tokens"),
            cacheReadTokens: usage?.int("cached-prompt-text-tokens") ?? usage?.int("Cached prompt text tokens"),
            cacheWriteTokens: usage?.int("cache-write-text-tokens") ?? usage?.int("Cache write text tokens"),
            reportedTotal: item.int("totalTokens"))
    }

    nonisolated static func snapshot(_ data: Data, mode: CursorBillingMode) throws -> QuotaSnapshot {
        guard let json = JSONDigger(data),
              let usage = json.dict("individualUsage"),
              let plan = usage.dict("plan"), plan.bool("enabled") != false,
              json.bool("isUnlimited") != true else { throw QuotaError.unsupported }

        let pool = mode == .api ? "apiPercentUsed" : "autoPercentUsed"
        let used = plan.double(pool) ?? plan.double("totalPercentUsed")
        let limit = plan.double("limit")
        let remaining = plan.double("remaining")
        let hasPercent = used.map { $0.isFinite && $0 >= 0 } ?? false
        let hasBalance = (limit ?? 0) > 0 && (remaining ?? -1) >= 0
        guard hasPercent || hasBalance else { throw QuotaError.unsupported }

        let onDemand = usage.dict("onDemand")
        var result = QuotaNormalizer.usageBased(.init(
            totalPercentUsed: hasPercent ? used : nil,
            remainingCents: remaining,
            limitCents: hasBalance ? limit : nil,
            billingCycleEndMillis: nil,
            planName: json.string("membershipType")?.uppercased(),
            spendLimitUsedCents: onDemand?.double("used"),
            spendLimitTotalCents: onDemand?.double("limit")))
        result.resetAt = QuotaNormalizer.dateFromFlexible(json.root["billingCycleEnd"])
        return result
    }
}
