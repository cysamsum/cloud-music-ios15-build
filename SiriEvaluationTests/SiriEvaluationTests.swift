#if canImport(SiriEvaluations)
import Testing
import Evaluations
import SiriEvaluations
import AppIntentsTesting
import XCTest

private final class EvaluationBundle: NSObject {}
private let musicAppBundleID = Bundle(for: EvaluationBundle.self).object(forInfoDictionaryKey: "MusicAppBundleIdentifier") as! String

struct MusicEvaluation: Evaluation {
    let name: String
    let dataset: SiriScenarioLoader
    func subject(from sample: SiriScenario) async throws -> SiriScenarioSubject {
        await MainActor.run {
            let app = XCUIApplication(bundleIdentifier: musicAppBundleID)
            app.launchArguments = ["--integration-tests"]
            app.launch()
        }
        return try await SiriService.run(scenario: sample)
    }
    var evaluators: Evaluators { SiriExpectationEvaluator() }
    func aggregateMetrics(using aggregator: inout MetricsAggregator) { Self.computeSiriMetrics(into: &aggregator) }
}

@available(iOS 27.3, *)
struct MusicSiriEvaluations {
    static var definitions: IntentDefinitions { IntentDefinitions(bundleIdentifier: musicAppBundleID) }
    @Test(.evaluates(MusicEvaluation(name: "Siri 音频点播", dataset: SiriScenarioLoader {
        SiriScenario {
            UserTurn("用云音乐 AI 播放张学友的吻别") {
                Calls { definitions.intents["PlayAudioIntent"] }
            }
        }
    })))
    func playSong() async throws {
        #expect(EvaluationContext.current.result.aggregateValue(.mean(of: .intentsAllPass)) == 1)
    }
    @Test(.evaluates(MusicEvaluation(name: "Siri 繁体搜索", dataset: SiriScenarioLoader {
        SiriScenario {
            UserTurn("在云音乐 AI 搜索吻別") {
                Calls { definitions.intents["SearchMusicIntent"].expect(query: .equals("吻別")) }
            }
        }
    })))
    func searchTraditionalTitle() async throws {
        #expect(EvaluationContext.current.result.aggregateValue(.mean(of: .intentsAllPass)) == 1)
    }
}
#endif
