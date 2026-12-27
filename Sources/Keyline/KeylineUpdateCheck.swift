import Combine
import Foundation

@MainActor
final class KeylineUpdateCheck: ObservableObject {
    enum State { case idle, checking, current, unavailable }

    @Published private(set) var state = State.idle
    private let installedBuild: String?
    private let read: @MainActor () async throws -> Data
    private let openReleasePage: @MainActor () -> Void

    init(installedBuild: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
         read: @escaping @MainActor () async throws -> Data = KeylineUpdateFeed.read,
         openReleasePage: @escaping @MainActor () -> Void = { KeylineReleasePage.open() }) {
        self.installedBuild = installedBuild
        self.read = read
        self.openReleasePage = openReleasePage
    }

    func check() async {
        guard state != .checking else { return }
        state = .checking

        do {
            guard let installedBuild = installedBuild.flatMap(Self.buildNumber) else {
                state = .unavailable
                return
            }
            let data = try await read()
            guard let build = try Self.releaseBuild(from: data) else {
                state = .unavailable
                return
            }
            if build > installedBuild {
                openReleasePage()
                state = .idle
            } else {
                state = .current
            }
        } catch {
            state = .unavailable
        }
    }

    private static func releaseBuild(from data: Data) throws -> Int? {
        // Foundation accepts a trailing comma, which the release JSON does not allow.
        let whitespace = CharacterSet.whitespacesAndNewlines
        guard let json = String(data: data, encoding: .utf8)?.trimmingCharacters(in: whitespace),
              json.first == "{", json.last == "}",
              !json.dropLast().trimmingCharacters(in: whitespace).hasSuffix(","),
              let fields = try JSONSerialization.jsonObject(with: data) as? [String: String],
              fields.count == 3,
              fields["app"] == "keyline",
              let version = fields["version"],
              !version.trimmingCharacters(in: whitespace).isEmpty,
              let build = fields["build"],
              let first = build.utf8.first, (49...57).contains(first),
              build.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(build)
    }

    private static func buildNumber(_ value: String) -> Int? {
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(components.count), components.allSatisfy({ component in
            !component.isEmpty && component.utf8.allSatisfy { (48...57).contains($0) }
        }), let major = Int(components[0]), major > 0 else { return nil }
        // A feed build has no minor or patch component. It is newer only when its major component is higher.
        return major
    }
}

enum KeylineUpdateFeed {
    private static let url = URL(string: "https://software.liruidi.top/updates/keyline.json")!
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func read() async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
