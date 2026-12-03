import Foundation

/// legacy 请求次数模型：`GET /auth/usage`。
struct CursorLegacyProvider: QuotaProvider {
    let productName = "Cursor"
    let client: AuthorizedHTTPClient
    let planName: String?

    func fetch() async throws -> QuotaSnapshot {
        guard let url = URL(string: CursorAPI.legacyUsage) else {
            throw QuotaError.network("invalid legacy url")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let data = try await client.send(request)

        guard let digger = JSONDigger(data) else {
            throw QuotaError.decoding("legacy usage decode failed")
        }
        guard let snapshot = Self.snapshot(digger, planName: planName) else { throw QuotaError.unsupported }
        return snapshot
    }

    static func snapshot(_ usage: JSONDigger, planName: String?) -> QuotaSnapshot? {
        let preferred = ["gpt-4", "gpt-4o", "gpt-3.5-turbo"]
        for key in preferred + usage.root.keys.sorted().filter({ !preferred.contains($0) }) {
            guard let model = usage.dict(key),
                  let total = model.int("maxRequestUsage"), total > 0,
                  let used = model.int("numRequests"), used >= 0 else { continue }
            return QuotaNormalizer.legacy(.init(numRequests: used, maxRequestUsage: total,
                                                startOfMonth: usage.string("startOfMonth"), planName: planName))
        }
        return nil
    }
}
