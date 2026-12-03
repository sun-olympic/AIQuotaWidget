import Foundation
import SQLite3
import XCTest
@testable import AIQuotaWidget

final class CursorCredentialStoreTests: XCTestCase {
    private func withStore(access: String, refresh: String, check: (CredentialStore) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { return XCTFail("Could not create fixture") }
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);
        INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(access)');
        INSERT INTO ItemTable VALUES ('cursorAuth/refreshToken', '\(refresh)');
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { return XCTFail("Invalid fixture") }
        try check(CredentialStore(dbURL: url))
    }

    func testProtectedAccessTokenIsNeverReturnedAsBearer() throws {
        for version in ["v1", "v2"] {
            try withStore(access: "cursor-safe-storage:\(version):fixture", refresh: "refresh") { store in
                XCTAssertThrowsError(try store.load()) { error in
                    XCTAssertEqual(error as? CredentialError, .protectedToken)
                }
            }
        }
    }

    func testProtectedRefreshTokenNeverReachesRefreshEndpoint() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CursorBillingModeTests.MockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            CursorBillingModeTests.MockURLProtocol.requestHandler = nil
        }
        let usageURL = URL(string: "https://example.invalid/usage")!
        CursorBillingModeTests.MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.url, usageURL, "Only the initial quota request should be sent")
            let response = HTTPURLResponse(url: usageURL, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        let client = AuthorizedHTTPClient(accessToken: "access", refreshToken: "cursor-safe-storage:v1:fixture",
                                          session: session, refresher: TokenRefresher(session: session))
        do {
            _ = try await client.send(URLRequest(url: usageURL))
            XCTFail("Expected protected credential state")
        } catch CredentialError.protectedToken {}
    }

    func testPlaintextCredentialsRemainUsable() throws {
        try withStore(access: "access", refresh: "refresh") { store in
            let credentials = try store.load()
            XCTAssertEqual(credentials.accessToken, "access")
            XCTAssertEqual(credentials.refreshToken, "refresh")
        }
    }
}
