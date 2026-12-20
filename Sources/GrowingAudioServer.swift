import Foundation
import Network

/// One sequential WAN download, many local readers. An empty growing file is
/// temporarily out of data, not EOF. Unknown server lengths stay HTTP chunked;
/// neither song metadata nor selected bitrate is used to invent a byte length.
final class GrowingAudioServer: @unchecked Sendable {
    private let work = DispatchQueue(label: "app.cloudmusic.audio.loopback")
    private let fileURL: URL
    private let path = "/" + UUID().uuidString + "/audio.mp3"
    private var listener: NWListener?
    private var address: URL?
    private var startWaiters: [CheckedContinuation<URL, Error>] = []
    private var clients: [ObjectIdentifier: Reader] = [:]
    private var available: Int64 = 0
    private var length: Int64?
    private var mime = "audio/mpeg"
    private var ended = false
    private var failure: Error?
    private var stopped = false

    init(fileURL: URL) { self.fileURL = fileURL }
    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            work.async {
                if let address = self.address { continuation.resume(returning: address); return }
                if self.stopped { continuation.resume(throwing: URLError(.cancelled)); return }
                self.startWaiters.append(continuation)
                guard self.listener == nil else { return }
                do {
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                    let listener = try NWListener(using: parameters)
                    self.listener = listener
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self, !self.stopped, self.clients.count < 8 else { connection.cancel(); return }
                        let reader = Reader(connection: connection)
                        self.clients[ObjectIdentifier(reader)] = reader
                        connection.stateUpdateHandler = { [weak self, weak reader] state in
                            guard let self, let reader else { return }
                            if case .failed = state { self.close(reader) }
                            if case .cancelled = state { self.close(reader) }
                        }
                        connection.start(queue: self.work)
                        self.receive(reader)
                    }
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            guard let port = listener?.port else { self.stop(); return }
                            let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(self.path)")!
                            self.address = url
                            let waiters = self.startWaiters; self.startWaiters = []
                            waiters.forEach { $0.resume(returning: url) }
                        case .failed(let error): self.shutdown(error)
                        default: break
                        }
                    }
                    listener.start(queue: self.work)
                } catch { self.shutdown(error) }
            }
        }
    }
    func update(bytes: Int64, length: Int64?, mime: String, complete: Bool = false, error: Error? = nil) {
        work.async {
            guard !self.stopped else { return }
            self.available = bytes; self.length = length; self.mime = mime
            self.ended = complete; self.failure = error
            for reader in Array(self.clients.values) { self.pump(reader) }
        }
    }
    func stop() { work.async { self.shutdown(URLError(.cancelled)) } }
    private func shutdown(_ error: Error) {
        stopped = true; listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil
        let waiters = startWaiters; startWaiters = []
        waiters.forEach { $0.resume(throwing: error) }
        for reader in Array(clients.values) { close(reader) }
    }
    private final class Reader {
        let connection: NWConnection
        var header = Data()
        var parsed = false
        var head = false
        var hasRange = false
        var offset: Int64 = 0
        var upper: Int64?
        var suffix: Int64?
        var sentHeader = false
        var chunked = false
        var sending = false
        var file: FileHandle?
        init(connection: NWConnection) { self.connection = connection }
    }
    private func close(_ reader: Reader) {
        clients.removeValue(forKey: ObjectIdentifier(reader))
        reader.connection.stateUpdateHandler = nil; reader.connection.cancel()
        try? reader.file?.close(); reader.file = nil
    }
    private func receive(_ reader: Reader) {
        reader.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak reader] data, _, done, error in
            guard let self, let reader else { return }
            if let data { reader.header.append(data) }
            guard reader.header.count <= 16_384, error == nil else { self.close(reader); return }
            if reader.header.range(of: Data("\r\n\r\n".utf8)) == nil {
                if done { self.close(reader) } else { self.receive(reader) }; return
            }
            let lines = String(decoding: reader.header, as: UTF8.self).components(separatedBy: "\r\n")
            let request = (lines.first ?? "").split(separator: " ")
            guard request.count == 3, ["GET", "HEAD"].contains(String(request[0])), request[1] == self.path else {
                self.reject(reader, status: "404 Not Found"); return
            }
            reader.head = request[0] == "HEAD"
            if let range = lines.first(where: { $0.lowercased().hasPrefix("range:") }) {
                let value = range.dropFirst(6).trimmingCharacters(in: .whitespaces)
                guard value.hasPrefix("bytes="), !value.contains(",") else { self.reject(reader, status: "400 Bad Request"); return }
                let pair = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                guard pair.count == 2 else { self.reject(reader, status: "400 Bad Request"); return }
                reader.hasRange = true
                if pair[0].isEmpty {
                    guard let suffix = Int64(pair[1]), suffix > 0 else { self.reject(reader, status: "400 Bad Request"); return }
                    reader.suffix = suffix
                } else {
                    guard let offset = Int64(pair[0]), offset >= 0 else { self.reject(reader, status: "400 Bad Request"); return }
                    reader.offset = offset
                    if !pair[1].isEmpty {
                        guard let end = Int64(pair[1]), end >= offset, end < Int64.max else { self.reject(reader, status: "400 Bad Request"); return }
                        reader.upper = end + 1
                    }
                }
            }
            reader.parsed = true; reader.header = Data(); self.pump(reader)
            PlaybackDiagnostics.shared.record("local_stream_request", ["range":reader.hasRange,"offset":reader.offset,"requested_end":reader.upper ?? -1,"available_bytes":self.available,"known_length":self.length ?? -1])
        }
    }
    private func reject(_ reader: Reader, status: String, contentRange: String? = nil) {
        reader.sending = true
        let range = contentRange.map { "Content-Range: \($0)\r\n" } ?? ""
        reader.connection.send(content: Data("HTTP/1.1 \(status)\r\n\(range)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { [weak self, weak reader] _ in
            if let reader { self?.close(reader) }
        })
    }
    private func send(_ data: Data, to reader: Reader, final: Bool = false) {
        reader.sending = true
        reader.connection.send(content: data, completion: .contentProcessed { [weak self, weak reader] error in
            guard let self, let reader else { return }
            reader.sending = false
            if error != nil || final { self.close(reader) } else { self.pump(reader) }
        })
    }
    private func pump(_ reader: Reader) {
        guard reader.parsed, !reader.sending, clients[ObjectIdentifier(reader)] != nil else { return }
        if !reader.sentHeader {
            // Suffixes require a real length. Do not seek a transcode upstream.
            if reader.suffix != nil, length == nil, !ended, failure == nil { return }
            let total = length ?? (ended ? available : nil)
            // AVFoundation probes small byte ranges before opening a stream.
            // RFC 9110 permits an unknown complete length ("*") for a bounded
            // range. Supply the exact requested bytes, never a fabricated total.
            if total == nil, reader.hasRange, let upper = reader.upper {
                guard upper <= available else {
                    if failure != nil { close(reader) }
                    return
                }
            }
            if let suffix = reader.suffix, let total { reader.offset = max(0, total - suffix) }
            if let total, reader.hasRange, reader.offset >= total {
                reject(reader, status: "416 Range Not Satisfiable", contentRange: "bytes */\(total)"); return
            }
            var header = "HTTP/1.1 "
            if reader.hasRange, let total {
                let end = min(reader.upper ?? total, total)
                reader.upper = end
                header += "206 Partial Content\r\nContent-Range: bytes \(reader.offset)-\(end-1)/\(total)\r\nContent-Length: \(end-reader.offset)\r\n"
            } else if reader.hasRange, let end = reader.upper {
                header += "206 Partial Content\r\nContent-Range: bytes \(reader.offset)-\(end-1)/*\r\nContent-Length: \(end-reader.offset)\r\n"
            } else {
                // Unknown-length streams use a regular chunked 200 response.
                // Range cannot be answered honestly until total length is known.
                reader.offset = 0; reader.upper = total
                header += "200 OK\r\n"
                if let total { header += "Content-Length: \(total)\r\n" }
                else if !reader.head { reader.chunked = true; header += "Transfer-Encoding: chunked\r\n" }
            }
            let supportsRange = total != nil || (reader.hasRange && reader.upper != nil)
            header += "Content-Type: \(mime)\r\nAccept-Ranges: \(supportsRange ? "bytes" : "none")\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            reader.sentHeader = true
            send(Data(header.utf8), to: reader, final: reader.head); return
        }
        let end = min(available, reader.upper ?? Int64.max)
        if reader.offset < end {
            do {
                if reader.file == nil { reader.file = try FileHandle(forReadingFrom: fileURL) }
                try reader.file!.seek(toOffset: UInt64(reader.offset))
                let data = try reader.file!.read(upToCount: Int(min(64 * 1024, end-reader.offset))) ?? Data()
                guard !data.isEmpty else { close(reader); return }
                reader.offset += Int64(data.count)
                let payload = reader.chunked ? Data(String(data.count, radix: 16).utf8) + Data("\r\n".utf8) + data + Data("\r\n".utf8) : data
                send(payload, to: reader); return
            } catch { close(reader); return }
        }
        if let upper = reader.upper, reader.offset >= upper { close(reader); return }
        if failure != nil { close(reader); return }
        if ended {
            if reader.chunked { send(Data("0\r\n\r\n".utf8), to: reader, final: true) }
            else { close(reader) }
        }
        // No bytes yet: keep the connection open. update() wakes this reader.
    }
}
