import Foundation
import CryptoKit
import Network
import SwiftUI
import UIKit
import AppIntents

enum RuntimeBuild {
    // Keep more than 15 UTF-8 bytes so release Swift stores a stable searchable literal.
    static let tag = "DIAG-20261222-WORDTIMING-1.2.14"
    static let expectedVersion = "1.2.14"
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown" }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown" }
    static var label: String { "云音乐 AI \(version)（\(build)）· \(tag)" }
    static var fields: [String:Any] { ["version":version,"build":build,"program_build":tag,"expected_version":expectedVersion,
        "bundle_id":Bundle.main.bundleIdentifier ?? "unknown","os":ProcessInfo.processInfo.operatingSystemVersionString] }
    static let podcastMetadata: String = {
        guard let base = Bundle.main.resourceURL,
              let data = try? Data(contentsOf: base.appendingPathComponent("Metadata.appintents/extract.actionsdata")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
              let actions = root["actions"] as? [String:Any], let action = actions["PlayPodcastIntent"] as? [String:Any] else { return "未读到包内播客动作元数据" }
        return action["isDiscoverable"] as? Bool == true ? "包内包含可发现的“播放播客”动作" : "包内播客动作未标记可发现"
    }()
}

/// Local-only bounded JSONL log. No player/audio processing thread writes to disk.
final class PlaybackDiagnostics: @unchecked Sendable {
    static let shared = PlaybackDiagnostics()
    private let work = DispatchQueue(label:"app.cloudmusic.diagnostics",qos:.utility)
    private let folder: URL
    private let maxBytes: Int
    private var monitor: NWPathMonitor?
    private var lastWriteError = ""
    private var latestNetwork = "unknown"
    init(directory: URL? = nil, maxBytes: Int = 1024 * 1024, monitorNetwork: Bool = true) {
        folder = directory ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Diagnostics",isDirectory:true)
        self.maxBytes = max(512,maxBytes)
        try? FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        if monitorNetwork {
            let monitor = NWPathMonitor(); self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                let mode = path.status != .satisfied ? "offline" : path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular" : "other"
                self.latestNetwork = mode
                self.write("network_change",["network":mode,"expensive":path.isExpensive,"constrained":path.isConstrained])
            }
            monitor.start(queue:work)
        }
    }
    deinit { monitor?.cancel() }
    static func identity(_ value:String) -> String { SHA256.hash(data:Data(value.utf8)).prefix(8).map { String(format:"%02x",$0) }.joined() }
    static func failure(_ error:Error) -> [String:Any] {
        let value = error as NSError
        var result: [String:Any] = ["error_domain":value.domain,"error_code":value.code,"cancelled":OperationCancellation.contains(error)]
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? NSError { result["underlying_domain"] = underlying.domain; result["underlying_code"] = underlying.code }
        return result
    }
    static func clean(_ value:Any, depth:Int = 0) -> Any {
        if depth > 5 { return "[depth]" }
        if let text = value as? String {
            return String(text.replacingOccurrences(of:"(?:https?|file)://[^\\s\\\"<>]+",with:"[address removed]",options:.regularExpression).prefix(400))
        }
        if let number = value as? NSNumber { return number.doubleValue.isFinite ? number : "nonfinite" as Any }
        if let fields = value as? [String:Any] {
            var result: [String:Any] = [:]
            for key in fields.keys.sorted().prefix(80) {
                let name = key.lowercased()
                if ["password","username","token","cookie","authorization","url","path"].contains(where:{ name.contains($0) }) { continue }
                result[key] = clean(fields[key]!,depth:depth+1)
            }
            return result
        }
        if let values = value as? [Any] { return values.prefix(40).map { clean($0,depth:depth+1) } }
        return value is NSNull ? NSNull() : "[unsupported]"
    }
    func record(_ event:String,_ fields:[String:Any] = [:]) {
        guard UserDefaults.standard.object(forKey:"diagnostics.enabled") as? Bool ?? true else { return }
        work.async { self.write(event,fields) }
    }
    private func write(_ event:String,_ fields:[String:Any]) {
        guard UserDefaults.standard.object(forKey:"diagnostics.enabled") as? Bool ?? true else { return }
        var row = fields; row["event"] = event; row["timestamp"] = Date().timeIntervalSince1970; row["network"] = latestNetwork
        guard var data = try? JSONSerialization.data(withJSONObject:Self.clean(row),options:[.sortedKeys]) else { return }
        if data.count > maxBytes { return }; data.append(10)
        do {
            let current = folder.appendingPathComponent("current.jsonl"), previous = folder.appendingPathComponent("previous.jsonl")
            let used = (try? current.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
            if used + data.count > maxBytes {
                if FileManager.default.fileExists(atPath:previous.path) { try FileManager.default.removeItem(at:previous) }
                if FileManager.default.fileExists(atPath:current.path) { try FileManager.default.moveItem(at:current,to:previous) }
            }
            if !FileManager.default.fileExists(atPath:current.path) { try Data().write(to:current) }
            let handle = try FileHandle(forWritingTo:current); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf:data); lastWriteError = ""
        } catch { lastWriteError = "\((error as NSError).domain) \((error as NSError).code)" }
    }
    func clear() { work.sync { for name in ["current.jsonl","previous.jsonl"] { try? FileManager.default.removeItem(at:folder.appendingPathComponent(name)) } } }
    func export(snapshot:[String:Any]) throws -> URL {
        try work.sync {
            var header = RuntimeBuild.fields
            header["event"] = "export_snapshot"; header["timestamp"] = Date().timeIntervalSince1970
            header["snapshot"] = snapshot; header["log_write_error"] = lastWriteError; header["network"] = latestNetwork
            header["podcast_metadata"] = RuntimeBuild.podcastMetadata
            var bytes = try JSONSerialization.data(withJSONObject:Self.clean(header),options:[.sortedKeys]); bytes.append(10)
            for name in ["previous.jsonl","current.jsonl"] {
                if let data = try? Data(contentsOf:folder.appendingPathComponent(name)) { bytes.append(data) }
            }
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("CloudMusicAI-diagnostics.jsonl")
            try bytes.write(to:output,options:.atomic); return output
        }
    }
}

private struct DiagnosticExport: Identifiable { let id = UUID(); let url:URL }
private struct DiagnosticShare: UIViewControllerRepresentable {
    let url:URL
    func makeUIViewController(context:Context) -> UIActivityViewController { UIActivityViewController(activityItems:[url],applicationActivities:nil) }
    func updateUIViewController(_ view:UIActivityViewController,context:Context) {}
}

struct DiagnosticsView: View {
    @ObservedObject private var player = MusicPlayer.shared
    @AppStorage("diagnostics.enabled") private var enabled = true
    @State private var snapshot: [String:Any] = [:]
    @State private var cacheBytes: Int64 = 0
    @State private var export:DiagnosticExport?
    @State private var message = ""
    var body: some View {
        Form {
            Section("版本核对") {
                Text(RuntimeBuild.label).textSelection(.enabled).accessibilityIdentifier("diagnostics.version")
                Text("程序预期版本：\(RuntimeBuild.expectedVersion)")
                Text("应用标识：\(Bundle.main.bundleIdentifier ?? "unknown")").font(.caption).textSelection(.enabled)
            }
            Section("播放与缓存") {
                Text("音频来源：\(snapshot["source_mode"] as? String ?? "未播放")")
                Text("当前时间：\(snapshot["item_elapsed"] as? Double ?? 0, specifier:"%.2f") 秒 / \(snapshot["duration"] as? Double ?? 0, specifier:"%.2f") 秒")
                Text("离线缓存：\(ByteCountFormatter.string(fromByteCount:cacheBytes,countStyle:.file))（\(cacheBytes) 字节）")
                Text(player.cacheStatus).font(.caption)
                Button("刷新播放状态") { refresh() }.accessibilityIdentifier("diagnostics.refresh")
                Button("记录此刻的问题") { PlaybackDiagnostics.shared.record("user_marker",player.diagnosticSnapshot()); message = "已记录当前时间和播放状态"; refresh() }
            }
            Section("诊断日志") {
                Toggle("记录播放诊断",isOn:$enabled)
                Text("日志仅保存在本机，最多约 2 MB；包含歌名、播放状态和缓存结果，不保存密码及带认证参数的网址。出现问题后导出即可，无需连接电脑。").font(.caption)
                Button("导出诊断日志") {
                    let snapshot = player.diagnosticSnapshot()
                    Task {
                        do { let url = try await Task.detached { try PlaybackDiagnostics.shared.export(snapshot:snapshot) }.value; export = DiagnosticExport(url:url) }
                        catch { message = "导出失败：\((error as NSError).domain) \((error as NSError).code)" }
                    }
                }.accessibilityIdentifier("diagnostics.export")
                Button("清空诊断日志") { PlaybackDiagnostics.shared.clear(); message = "日志已清空" }
                if !message.isEmpty { Text(message).font(.caption) }
            }
            Section("捷径中的播客动作") {
                Text(RuntimeBuild.podcastMetadata).font(.caption)
                Text("打开捷径 → 添加操作 → 搜索“播放播客”或“云音乐 AI”；动作参数可选择服务器中已订阅的频道。包内元数据存在，不等于系统已完成索引。").font(.caption)
                Button("请求刷新捷径动作") {
                    CloudMusicShortcuts.updateAppShortcutParameters()
                    PlaybackDiagnostics.shared.record("shortcuts_refresh_requested",RuntimeBuild.fields)
                    message = "已请求系统刷新；请重新打开快捷指令查看"
                }
            }
        }.navigationTitle("播放诊断").task { refresh() }.sheet(item:$export) { DiagnosticShare(url:$0.url) }
    }
    private func refresh() { snapshot = player.diagnosticSnapshot(); Task { cacheBytes = await AudioCache.shared.usage() } }
}
