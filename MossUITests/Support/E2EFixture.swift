import Foundation
import XCTest

/// Talks to the local fixture server started by `Backend/e2e/ios.ts`. The
/// fixture creates accounts through the real API (sign-up plus the emailed
/// verification link), stops and starts the real API process, and reads the
/// test database for assertions. It never signs the app in.
struct E2EFixture {
    struct Account: Decodable {
        let id: String
        let email: String
        let password: String
    }

    struct ServerTrip: Decodable {
        let id: String
        let title: String
        let deleted: Bool
    }

    let baseURL: URL
    let token: String

    /// Fails the test when the runner did not start a fixture: UI tests never
    /// fall back to another backend.
    static func fromEnvironment(file: StaticString = #filePath, line: UInt = #line) throws -> E2EFixture {
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["MOSS_E2E_FIXTURE_URL"].flatMap(URL.init(string:)),
              let token = environment["MOSS_E2E_FIXTURE_TOKEN"], !token.isEmpty else {
            XCTFail("Run UI tests with `bun run test:ios-e2e` in Backend/, which starts the local API and fixture.", file: file, line: line)
            throw URLError(.badURL)
        }
        return E2EFixture(baseURL: url, token: token)
    }

    func createAccount(verified: Bool = true) throws -> Account {
        try request("POST", "accounts", body: ["verified": verified])
    }

    func stopAPI() throws {
        let _: [String: Bool] = try request("POST", "api/stop")
    }

    func startAPI() throws {
        let _: [String: Bool] = try request("POST", "api/start")
    }

    /// Clears the rate-limit bucket every simulator request shares (see
    /// `Backend/e2e/ios.ts`), so one test's sign-ins never throttle the next.
    func resetRateLimits() throws {
        let _: [String: Int] = try request("POST", "rate-limits/reset")
    }

    func revokeSessions(of account: Account) throws {
        let _: [String: Int] = try request("POST", "sessions/revoke", body: ["email": account.email])
    }

    /// The account's sessions on the server. The fixture ends any session
    /// account creation left, so these are the app's.
    func sessionCount(of account: Account) throws -> Int {
        let result: [String: Int] = try request("POST", "sessions", body: ["email": account.email])
        return result["count"] ?? -1
    }

    func trips(of account: Account) throws -> [ServerTrip] {
        try request("POST", "trips", body: ["email": account.email])
    }

    private func request<T: Decodable>(_ method: String, _ path: String, body: [String: Any]? = nil) throws -> T {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let result = Result<(Data, URLResponse), Error>.wait {
            try await URLSession.shared.data(for: request)
        }
        let (data, response) = try result.get()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "E2EFixture", code: (response as? HTTPURLResponse)?.statusCode ?? 0, userInfo: [
                NSLocalizedDescriptionKey: "Fixture \(path) failed: \(String(decoding: data, as: UTF8.self))",
            ])
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    // Written once by the task before the semaphore is signalled.
    var value: T?
}

extension Result where Failure == Error {
    /// Runs async work to completion from synchronous test code.
    static func wait(_ work: @escaping @Sendable () async throws -> Success) -> Result<Success, Error> where Success: Sendable {
        let box = ResultBox<Result<Success, Error>>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.value = .success(try await work()) } catch { box.value = .failure(error) }
            done.signal()
        }
        done.wait()
        return box.value!
    }
}
