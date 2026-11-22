import Foundation
import Combine

/// Three addresses for one library; media IDs and account credentials are shared.
struct ServerConfiguration: Codable, Equatable {
    var primary: Server
    var backup1: String = ""
    var backup2: String = ""
    var automaticFailover = false
    init(primary: Server = Server(), backup1: String = "", backup2: String = "", automaticFailover: Bool = false) {
        self.primary = primary; self.backup1 = backup1; self.backup2 = backup2; self.automaticFailover = automaticFailover
    }
    var endpoints: [Server] {
        [primary.address, backup1, backup2].map { address in
            var endpoint = primary; endpoint.address = address; return endpoint
        }
    }
    func normalized() throws -> Self {
        var value = self
        value.primary.address = try Server.normalize(primary.address)
        value.primary.username = primary.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.primary.configured else { throw MusicError("请填写服务器地址和用户名") }
        value.backup1 = backup1.trimmingCharacters(in: .whitespacesAndNewlines)
        value.backup2 = backup2.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.backup1.isEmpty { value.backup1 = try Server.normalize(value.backup1) }
        if !value.backup2.isEmpty { value.backup2 = try Server.normalize(value.backup2) }
        return value
    }
    static func decodeStored(_ data: Data) -> Self? {
        if let value = try? JSONDecoder().decode(Self.self, from: data) { return value }
        return (try? JSONDecoder().decode(Server.self, from: data)).map { Self(primary: $0) }
    }
    static func name(_ index: Int) -> String { index == 0 ? "主服务器" : "备用服务器 \(index)" }
}

struct ServerHTTPError: LocalizedError {
    var status: Int
    var errorDescription: String? { "服务器 HTTP \(status)" }
}

enum ServerRetry {
    static func allowed(_ error: Error) -> Bool {
        if OperationCancellation.contains(error) { return false }
        if let http = error as? ServerHTTPError { return [408, 429].contains(http.status) || (500...599).contains(http.status) }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                    NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
                    NSURLErrorBadServerResponse, NSURLErrorResourceUnavailable, NSURLErrorSecureConnectionFailed,
                    NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
                    NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid].contains(ns.code)
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return allowed(underlying) }
        // AVFoundation often reports network/stream failures through these wrapper codes.
        return ns.domain == "AVFoundationErrorDomain" && [-11800, -11819, -11850].contains(ns.code)
    }
}

@MainActor final class ServerConnectionStatus: ObservableObject {
    static let shared = ServerConnectionStatus()
    @Published var name = "尚未连接"
}

actor ServerRouter {
    static let shared = ServerRouter()
    private var configuration: ServerConfiguration?
    private var activeIndex = 0
    private var lastSuccess = Date.distantPast

    func execute<T>(configuration value: ServerConfiguration, excluding: Set<String> = [],
                    operation: (Server) async throws -> T) async throws -> T {
        if configuration != value { configuration = value; activeIndex = 0; lastSuccess = .distantPast }
        let endpoints = value.endpoints
        var indices = value.automaticFailover ? Array(0..<endpoints.count) : [0]
        // Keep a working backup for one minute; then prefer the primary again.
        if value.automaticFailover, Date().timeIntervalSince(lastSuccess) < 60,
           let position = indices.firstIndex(of: activeIndex) {
            indices.remove(at: position); indices.insert(activeIndex, at: 0)
        }
        var seen = Set<String>(), lastError: Error = MusicError("没有可用的服务器地址")
        for index in indices {
            let endpoint = endpoints[index]
            guard endpoint.configured, !excluding.contains(endpoint.address), seen.insert(endpoint.address).inserted else { continue }
            try Task.checkCancellation()
            do {
                let result = try await operation(endpoint)
                try Task.checkCancellation()
                // A concurrent request with old credentials must not replace the current route.
                if configuration == value {
                    activeIndex = index; lastSuccess = Date()
                    await MainActor.run { ServerConnectionStatus.shared.name = ServerConfiguration.name(index) }
                }
                return result
            } catch {
                lastError = error
                guard ServerRetry.allowed(error) else { throw error }
            }
        }
        throw lastError
    }
}
