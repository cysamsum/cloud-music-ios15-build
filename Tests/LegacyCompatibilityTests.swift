import XCTest
import AVFoundation
@testable import CloudMusicAI

#if LEGACY_IOS15
final class LegacyCompatibilityTests:XCTestCase {
    func testCompiledHostDeclaresOldSystemSupport() throws {
        let minimum = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey:"MinimumOSVersion") as? String)
        let parts = minimum.split(separator:".").compactMap { Int($0) }
        XCTAssertLessThanOrEqual(parts[0],15)
        XCTAssertTrue(RuntimeBuild.label.contains("iOS 15"))
        XCTAssertTrue(RuntimeBuild.podcastMetadata.contains("不包含"))
    }
    func testUnsupportedWholeMixUsesSafeFallbackInsteadOfNewSystemSymbols() {
        let item = AVPlayerItem(url:URL(fileURLWithPath:"/nonexistent-legacy-test.wav"))
        XCTAssertFalse(CMInstallAudioEffects(item))
        XCTAssertLessThan(CMGetAudioEffectsStatus(),0)
    }
}
#endif
