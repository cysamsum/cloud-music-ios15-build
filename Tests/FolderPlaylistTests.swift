import XCTest
@testable import CloudMusicAI

final class FolderPlaylistTests:XCTestCase {
    let server = Server(address:"https://folders.example.org",username:"test")
    func testRootIncludesLooseTracksShortcutsAndDeduplicatesFolders() async throws {
        let library = Library(server:server) { method,_ in
            XCTAssertEqual(method,"getIndexes")
            return ["indexes":["index":[["artist":[["id":"a","name":"歌手"]]]],"shortcut":[["id":"a","name":"重复"],["id":"b","name":"快捷目录"]],"child":[["id":"song","title":"根目录.mp3"],["id":"video","isVideo":true]]]]
        }
        let (folders,songs) = try await library.children(LibraryItem(id:"1",title:"根",kind:"folderRoot"))
        XCTAssertEqual(folders.map(\.id),["a","b"]); XCTAssertEqual(songs.map(\.id),["song"])
    }
    func testRecursiveScanRetainsOrderHandlesCyclesAndDuplicatesWithoutVideo() async throws {
        let library = Library(server:server) { _,params in
            if params["id"] == "root" { return ["directory":["child":[["id":"s1","title":"1.mp3"],["id":"sub","title":"子目录","isDir":true],["id":"video","isVideo":true]]]] }
            return ["directory":["child":[["id":"root","isDir":true],["id":"s1"],["id":"s2","title":"2.mp3"]]]]
        }
        let folder = LibraryItem(id:"root",title:"根",kind:"directory")
        let direct = try await library.folderSongs(folder,recursive:false)
        let recursive = try await library.folderSongs(folder,recursive:true)
        XCTAssertEqual(direct.map(\.id),["s1"]); XCTAssertEqual(recursive.map(\.id),["s1","s2"])
    }
    func testPreviewPersistenceAndServerIsolation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = FolderPlaylistStore(file:root.appendingPathComponent("lists.json"))
        let a = Track(["id":"a","title":"旧歌"]), b = Track(["id":"b","title":"保留"]), c = Track(["id":"c","title":"新增"])
        let list = FolderPlaylist(name:"目录歌单",serverIdentity:FolderPlaylistStore.scope(server),folder:LibraryItem(id:"dir",title:"目录",kind:"directory"),recursive:true,tracks:[a,b])
        try await store.save(list)
        let diff = FolderPlaylistUpdate(before:list,tracks:[b,c])
        XCTAssertEqual(diff.added.map(\.id),["c"]); XCTAssertEqual(diff.removed.map(\.id),["a"])
        let before = try await store.find(list.id,server:server)
        XCTAssertEqual(before?.tracks,[a,b],"A preview must not overwrite saved content")
        let other = try await store.list(server:Server(address:server.address,username:"another-account"))
        XCTAssertTrue(other.isEmpty)
        var updated = list; updated.tracks = diff.tracks; try await store.save(updated)
        let reloaded = try await FolderPlaylistStore(file:root.appendingPathComponent("lists.json")).find(list.id,server:server)
        XCTAssertEqual(reloaded?.tracks,[b,c])
        let json = try String(contentsOf:root.appendingPathComponent("lists.json"),encoding:.utf8)
        XCTAssertFalse(json.contains(server.address)); XCTAssertFalse(json.contains("another-account"))
    }
    func testFailedSubfolderScanCannotProducePartialReplacement() async throws {
        let library = Library(server:server) { _,params in
            if params["id"] == "root" { return ["directory":["child":[["id":"a"],["id":"broken","isDir":true]]]] }
            throw URLError(.timedOut)
        }
        do { _ = try await library.folderSongs(LibraryItem(id:"root",title:"目录",kind:"directory"),recursive:true); XCTFail("Incomplete scan must fail") }
        catch { XCTAssertEqual((error as? URLError)?.code,.timedOut) }
    }
}
