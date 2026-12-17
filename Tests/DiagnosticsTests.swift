import XCTest
@testable import CloudMusicAI

final class DiagnosticsTests:XCTestCase {
    func testExportRemovesSecretsAndInvalidNumbersAndPreservesPlaybackEvidence() throws {
        let clean = PlaybackDiagnostics.clean(["password":"secret","stream_url":"https://u:p@server/stream?t=token","nested":["authorization":"private","time":Double.nan],"message":"failed https://example.org?password=secret","seek":12.5])
        let data = try JSONSerialization.data(withJSONObject:clean)
        let text = String(decoding:data,as:UTF8.self)
        XCTAssertFalse(text.contains("secret")); XCTAssertFalse(text.contains("example.org")); XCTAssertFalse(text.contains("private"))
        let value = try XCTUnwrap(clean as? [String:Any]); XCTAssertEqual(value["seek"] as? Double,12.5)
    }
    func testLogsRotateAndExportContainsNewestEventAndSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let log = PlaybackDiagnostics(directory:root,maxBytes:1024,monitorNetwork:false)
        UserDefaults.standard.set(true,forKey:"diagnostics.enabled")
        for n in 0..<40 { log.record("test",["sequence":n,"detail":String(repeating:"x",count:180)]) }
        let url = try log.export(snapshot:["source_mode":"temporary_file","item_elapsed":12])
        let rows = try String(contentsOf:url,encoding:.utf8).split(separator:"\n").map { try JSONSerialization.jsonObject(with:Data($0.utf8)) as! [String:Any] }
        XCTAssertEqual(rows.first?["event"] as? String,"export_snapshot")
        XCTAssertEqual(rows.last?["sequence"] as? Int,39)
        XCTAssertLessThan(rows.count,40)
        for file in try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.fileSizeKey]) { XCTAssertLessThanOrEqual(try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0,1024) }
        XCTAssertTrue(RuntimeBuild.label.contains("DIAG-20261217-PROGRESSIVE"))
    }
}
