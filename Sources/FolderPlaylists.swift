import Foundation
import SwiftUI

struct FolderPlaylist: Codable, Identifiable {
    static let prefix = "cloudmusic:folder-list:"
    var id: String = FolderPlaylist.prefix + UUID().uuidString
    var name: String
    var serverIdentity: String
    var folder: LibraryItem
    var recursive: Bool
    var tracks: [Track]
    var updated = Date()
    var item: LibraryItem { LibraryItem(id:id,title:name,subtitle:"本机文件夹列表 · \(tracks.count) 首",kind:"folderPlaylist") }
}

struct FolderPlaylistUpdate: Identifiable {
    let id = UUID()
    let before: FolderPlaylist
    let tracks: [Track]
    var added: [Track] { let old = Set(before.tracks.map(\.key)); return tracks.filter { !old.contains($0.key) } }
    var removed: [Track] { let new = Set(tracks.map(\.key)); return before.tracks.filter { !new.contains($0.key) } }
}

actor FolderPlaylistStore {
    static let shared = FolderPlaylistStore()
    private let file: URL
    init(file:URL? = nil) {
        self.file = file ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("FolderPlaylists.json")
    }
    static func scope(_ server:Server) -> String { PlaybackDiagnostics.identity(server.identity) }
    private func all() throws -> [FolderPlaylist] {
        guard FileManager.default.fileExists(atPath:file.path) else { return [] }
        return try JSONDecoder().decode([FolderPlaylist].self,from:Data(contentsOf:file))
    }
    func list(server:Server) throws -> [FolderPlaylist] { try all().filter { $0.serverIdentity == Self.scope(server) } }
    func find(_ id:String,server:Server) throws -> FolderPlaylist? { try list(server:server).first { $0.id == id } }
    func save(_ value:FolderPlaylist) throws {
        var values = try all(); values.removeAll { $0.id == value.id }; values.append(value)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try JSONEncoder().encode(values).write(to:file,options:.atomic)
    }
    func remove(_ id:String,server:Server) throws {
        let values = try all().filter { !($0.id == id && $0.serverIdentity == Self.scope(server)) }
        try JSONEncoder().encode(values).write(to:file,options:.atomic)
    }
}

extension Library {
    /// Never applies a partial scan. Cycles, cancellation and request errors leave the saved list intact.
    func folderSongs(_ folder:LibraryItem,recursive:Bool) async throws -> [Track] {
        guard ["directory","folderRoot"].contains(folder.kind) else { throw MusicError("请选择音乐文件夹") }
        var pending = [folder], visited = Set<String>(), seen = Set<String>(), result:[Track] = []
        while !pending.isEmpty {
            try Task.checkCancellation()
            let next = pending.removeLast(), key = next.kind + ":" + next.id
            guard visited.insert(key).inserted else { continue }
            guard visited.count <= 2000 else { throw MusicError("文件夹超过 2000 个，请选择更小的目录") }
            let (folders,songs) = try await children(next)
            for song in songs where song.kind == "song" && !song.id.isEmpty && seen.insert(song.key).inserted { result.append(song) }
            guard result.count <= 50_000 else { throw MusicError("歌曲超过 50000 首，请选择更小的目录") }
            if recursive { pending.append(contentsOf:folders.reversed()) }
        }
        return result
    }
}

struct FolderListsView: View {
    @State private var lists:[FolderPlaylist] = []
    @State private var error = ""
    var body: some View {
        List {
            Section {
                Text("从文件夹右上角“创建文件夹列表”建立独立歌单；进入列表后点“扫描文件夹更新”，预览新增与移除再确认。列表保存在本机，音频仍来自服务器。").font(.caption).foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            ForEach(lists) { value in NavigationLink { LibraryView(title:value.name,item:value.item) } label: { Label(value.name + " · \(value.tracks.count) 首",systemImage:"folder.badge.gearshape") } }
                .onDelete { indexes in
                    let ids = indexes.map { lists[$0].id }
                    Task { do { for id in ids { try await FolderPlaylistStore.shared.remove(id,server:Credentials.load()) }; await load() } catch { self.error = error.localizedDescription } }
                }
        }.navigationTitle("文件夹生成的列表").task { await load() }.refreshable { await load() }
    }
    private func load() async { do { lists = try await FolderPlaylistStore.shared.list(server:Credentials.load()) } catch { self.error = error.localizedDescription } }
}

struct FolderUpdateView: View {
    let update:FolderPlaylistUpdate
    let apply:() -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section { Text("扫描完成：\(update.tracks.count) 首。确认后替换本机列表；服务器文件不会改变。") }
                Section("新增 \(update.added.count) 首") { ForEach(update.added,id:\.key) { Text($0.title) } }
                Section("移除 \(update.removed.count) 首") { ForEach(update.removed,id:\.key) { Text($0.title) } }
            }.navigationTitle("更新预览").toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) { Button("应用更新") { apply() } }
            }
        }
    }
}
