import Foundation
import SwiftUI

struct FolderSource: Codable, Equatable {
    var folder: LibraryItem
    var recursive: Bool
}
struct FolderPlaylist: Identifiable {
    static let marker = "CloudMusicAI.folder.v1:"
    var id: String
    var name: String
    var folder: LibraryItem
    var recursive: Bool
    var tracks: [Track]
    var item: LibraryItem { LibraryItem(id:id,title:name,subtitle:"服务器文件夹列表 · \(tracks.count) 首",kind:"folderPlaylist") }
    var comment: String { Self.marker + ((try? JSONEncoder().encode(FolderSource(folder:folder,recursive:recursive))) ?? Data()).base64EncodedString() }
    static func source(_ comment:String?) -> FolderSource? {
        guard let comment,comment.hasPrefix(marker),comment.utf8.count < 10_000,
              let data = Data(base64Encoded:String(comment.dropFirst(marker.count))),let value = try? JSONDecoder().decode(FolderSource.self,from:data),
              ["directory","folderRoot"].contains(value.folder.kind), !value.folder.id.isEmpty else { return nil }
        return value
    }
}

struct FolderPlaylistUpdate: Identifiable {
    let id = UUID()
    let before: FolderPlaylist
    let tracks: [Track]
    var added: [Track] { let old = Set(before.tracks.map(\.key)); return tracks.filter { !old.contains($0.key) } }
    var removed: [Track] { let new = Set(tracks.map(\.key)); return before.tracks.filter { !new.contains($0.key) } }
}

extension Library {
    func folderPlaylist(_ id:String) async throws -> FolderPlaylist? {
        let response = try await api("getPlaylist",["id":id])
        guard let value = response["playlist"] as? [String:Any],let source = FolderPlaylist.source(value["comment"] as? String) else { return nil }
        return FolderPlaylist(id:id,name:value["name"] as? String ?? "文件夹列表",folder:source.folder,recursive:source.recursive,tracks:Self.objects(value["entry"]).map { Track($0) })
    }
    func folderPlaylists() async throws -> [FolderPlaylist] {
        let items = try await items("playlists")
        var results:[FolderPlaylist] = []
        for item in items {
            try Task.checkCancellation()
            if let value = try await folderPlaylist(item.id) { results.append(value) }
        }
        return results
    }
    func createFolderPlaylist(name:String,folder:LibraryItem,recursive:Bool,tracks:[Track]) async throws -> FolderPlaylist {
        let created = try await mutatePlaylist("createPlaylist",["name":name])
        guard let value = created["playlist"] as? [String:Any],let id = value["id"] as? String,!id.isEmpty else {
            throw MusicError("服务器未返回新列表 ID，请刷新播放列表检查是否已创建，避免重复创建")
        }
        let playlist = FolderPlaylist(id:id,name:name,folder:folder,recursive:recursive,tracks:[])
        do {
            _ = try await mutatePlaylist("updatePlaylist",["playlistId":id,"comment":playlist.comment])
            return try await replaceFolderPlaylist(playlist,tracks:tracks)
        } catch {
            throw MusicError("服务器列表“\(name)”（\(id)）已创建，但歌曲或目录绑定未确认完成。请刷新列表检查后重试；\(error.localizedDescription)")
        }
    }
    func replaceFolderPlaylist(_ before:FolderPlaylist,tracks:[Track]) async throws -> FolderPlaylist {
        guard let current = try await folderPlaylist(before.id),current.tracks.map(\.key) == before.tracks.map(\.key),current.folder == before.folder,current.recursive == before.recursive else {
            throw MusicError("服务器列表已被其他设备修改，请重新扫描并查看更新预览")
        }
        do {
            _ = try await mutatePlaylist("createPlaylist",["playlistId":before.id],tracks.map { URLQueryItem(name:"songId",value:$0.id) })
            let response = try await api("getPlaylist",["id":before.id])
            guard let value = response["playlist"] as? [String:Any],Self.objects(value["entry"]).map({ Track($0).key }) == tracks.map(\.key) else {
                throw MusicError("服务器回读的歌曲与预期不一致")
            }
            if FolderPlaylist.source(value["comment"] as? String) != FolderSource(folder:before.folder,recursive:before.recursive) {
                _ = try await mutatePlaylist("updatePlaylist",["playlistId":before.id,"comment":before.comment])
            }
            guard let result = try await folderPlaylist(before.id),result.tracks.map(\.key) == tracks.map(\.key) else { throw MusicError("服务器未保留文件夹关联或歌曲列表") }
            return result
        } catch { throw MusicError("服务器更新尚未确认，请刷新后再扫描，避免重复操作。\(error.localizedDescription)") }
    }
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
                Text("从文件夹右上角“创建文件夹列表”建立独立歌单；进入列表后点“扫描文件夹更新”，预览新增与移除再确认。列表和目录关联保存在服务器，其他设备可读取更新结果。").font(.caption).foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            ForEach(lists) { value in NavigationLink { LibraryView(title:value.name,item:value.item) } label: { Label(value.name + " · \(value.tracks.count) 首",systemImage:"folder.badge.gearshape") } }
        }.navigationTitle("文件夹生成的列表").task { await load() }.refreshable { await load() }
    }
    private func load() async { do { lists = try await Library().folderPlaylists(); error = "" } catch { if !OperationCancellation.contains(error) { self.error = error.localizedDescription } } }
}

struct FolderUpdateView: View {
    let update:FolderPlaylistUpdate
    let apply:() -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var applying = false
    var body: some View {
        CompatibleNavigation {
            List {
                Section { Text("扫描完成：\(update.tracks.count) 首。确认后更新服务器播放列表，其他设备刷新后可见。音频文件保留。") }
                Section("新增 \(update.added.count) 首") { ForEach(update.added,id:\.key) { Text($0.title) } }
                Section("移除 \(update.removed.count) 首") { ForEach(update.removed,id:\.key) { Text($0.title) } }
            }.navigationTitle("更新预览").toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() }.disabled(applying) }
                ToolbarItem(placement:.confirmationAction) { Button(applying ? "正在写入…":"应用更新") { applying = true; apply() }.disabled(applying) }
            }
        }.interactiveDismissDisabled(applying)
    }
}
