import Foundation
import Combine

/// Three saved addresses sharing account credentials; manual selection is persistent.
struct ServerConfiguration: Codable, Equatable {
    var primary: Server
    var backup1: String = ""
    var backup2: String = ""
    var automaticFailover = false
    var preferredIndex = 0
    init(primary: Server = Server(), backup1: String = "", backup2: String = "", automaticFailover: Bool = false, preferredIndex: Int = 0) {
        self.primary = primary; self.backup1 = backup1; self.backup2 = backup2; self.automaticFailover = automaticFailover
        self.preferredIndex = preferredIndex
    }
    private enum CodingKeys: String, CodingKey { case primary, backup1, backup2, automaticFailover, preferredIndex }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        primary = try values.decode(Server.self, forKey: .primary)
        backup1 = try values.decodeIfPresent(String.self, forKey: .backup1) ?? ""
        backup2 = try values.decodeIfPresent(String.self, forKey: .backup2) ?? ""
        automaticFailover = try values.decodeIfPresent(Bool.self, forKey: .automaticFailover) ?? false
        let index = try values.decodeIfPresent(Int.self, forKey: .preferredIndex) ?? 0
        preferredIndex = (0..<3).contains(index) ? index : 0
    }
    var preferredServer: Server { endpoints[(0..<3).contains(preferredIndex) ? preferredIndex : 0] }
    var endpoints: [Server] {
        [primary.address, backup1, backup2].map { address in
            var endpoint = primary; endpoint.address = address; return endpoint
        }
    }
    func normalized() throws -> Self {
        var value = self
        value.primary.address = primary.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.primary.address.isEmpty { value.primary.address = try Server.normalize(value.primary.address) }
        value.primary.username = primary.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.primary.username.isEmpty else { throw MusicError("请填写用户名") }
        value.backup1 = backup1.trimmingCharacters(in: .whitespacesAndNewlines)
        value.backup2 = backup2.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.backup1.isEmpty { value.backup1 = try Server.normalize(value.backup1) }
        if !value.backup2.isEmpty { value.backup2 = try Server.normalize(value.backup2) }
        guard (0..<3).contains(value.preferredIndex), value.preferredServer.configured else { throw MusicError("请填写所选服务器的地址") }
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

    func select(configuration value: ServerConfiguration) async {
        configuration = value; activeIndex = value.preferredIndex; lastSuccess = Date()
        await MainActor.run { ServerConnectionStatus.shared.name = ServerConfiguration.name(value.preferredIndex) }
    }

    func execute<T>(configuration value: ServerConfiguration, excluding: Set<String> = [],
                    operation: (Server) async throws -> T) async throws -> T {
        if configuration != value { configuration = value; activeIndex = value.preferredIndex; lastSuccess = .distantPast }
        let endpoints = value.endpoints
        let preferred = (0..<endpoints.count).contains(value.preferredIndex) ? value.preferredIndex : 0
        var indices = value.automaticFailover ? [preferred] + endpoints.indices.filter { $0 != preferred } : [preferred]
        // Keep a working fallback for one minute; then prefer the user's selection.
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
