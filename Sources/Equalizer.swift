import SwiftUI
import AVFoundation

enum PlaybackAudioSession {
    static func configure() throws {
        let session = AVAudioSession.sharedInstance()
        // Playback already supports AirPlay; explicitly adding allowAirPlay is invalid here.
        try session.setCategory(.playback, mode: .default, options: [])
    }
    static func activate() throws { try configure(); try AVAudioSession.sharedInstance().setActive(true) }
}

enum PlaybackAudioEffects {
    static func attach(to item:AVPlayerItem,radio:Bool) async -> Bool {
        // Progressive songs have a real track ID. Use the established per-track tap,
        // which also supports decoded PCM when the new whole-mix path is unavailable.
        if !radio,let track=try? await item.asset.loadTracks(withMediaType:.audio).first {
            return CMInstallTrackAudioEffects(item,track.trackID)
        }
        return CMInstallAudioEffects(item)
    }
}

@MainActor
final class EqualizerSettings: ObservableObject {
    static let shared = EqualizerSettings()
    static let labels = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    static let presets: [(String, [Float])] = [
        ("平直", [0,0,0,0,0,0,0,0,0,0]), ("流行", [1,2,3,1,-1,-1,1,3,2,1]),
        ("摇滚", [4,3,2,0,-2,-1,2,4,4,3]), ("人声", [-2,-1,0,2,3,3,2,0,-1,-2]),
        ("古典", [2,2,1,0,0,0,1,2,3,3]), ("低音增强", [6,5,4,2,0,0,0,0,0,0])
    ]
    @Published var enabled: Bool { didSet { persist() } }
    @Published var bands: [Float] { didSet { persist() } }
    @Published var gain: Float { didSet { persist() } }
    @Published var preset: String
    private init() {
        let p = UserDefaults.standard
        enabled = p.bool(forKey: "eq.enabled")
        let saved = (p.array(forKey: "eq.bands") as? [NSNumber])?.map { $0.floatValue } ?? []
        bands = saved.count == 10 ? saved.map { $0.isFinite ? min(12,max(-12,$0)) : 0 } : Array(repeating: 0,count: 10)
        let value = p.float(forKey: "eq.gain")
        gain = value.isFinite ? min(12,max(-12,value)) : 0
        preset = p.string(forKey: "eq.preset") ?? "平直"
        apply()
    }
    func apply() { bands.withUnsafeBufferPointer { CMSetAudioEffects(enabled,$0.baseAddress!,gain) } }
    private func persist() {
        let p = UserDefaults.standard
        p.set(enabled,forKey: "eq.enabled"); p.set(bands,forKey: "eq.bands"); p.set(gain,forKey: "eq.gain"); p.set(preset,forKey: "eq.preset")
        apply()
    }
    func select(_ name: String) {
        guard let values = Self.presets.first(where: { $0.0 == name })?.1 else { return }
        preset=name; bands=values; enabled=true
    }
    func setBand(_ index: Int,_ value: Float) { preset="自定义"; bands[index]=value }
    func reset() { preset="平直"; bands=Array(repeating: 0,count: 10); gain=0 }
}

struct EqualizerView: View {
    @ObservedObject private var settings = EqualizerSettings.shared
    @ObservedObject private var player = MusicPlayer.shared
    var body: some View {
        Form {
            Section {
                Toggle("十段均衡器",isOn: $settings.enabled).accessibilityIdentifier("eq.enabled")
                Text(player.effectsStatus).font(.caption).foregroundStyle(.secondary)
            }
            Section("音色预设") {
                ScrollView(.horizontal,showsIndicators: false) {
                    HStack {
                        ForEach(EqualizerSettings.presets,id: \.0) { name,_ in
                            Button(name) { settings.select(name) }.buttonStyle(.bordered).tint(settings.preset == name ? .mint : .gray)
                        }
                    }.padding(.vertical,4)
                }
                Text("当前：\(settings.preset)").font(.caption).foregroundStyle(.secondary)
            }
            Section("频段 · Hz") {
                ForEach(0..<10,id: \.self) { index in
                    HStack {
                        Text(EqualizerSettings.labels[index]).monospacedDigit().frame(width: 38,alignment: .leading)
                        Slider(value: Binding(get: { settings.bands[index] },set: { settings.setBand(index,$0) }),in: -12...12,step: 0.5)
                            .accessibilityLabel("\(EqualizerSettings.labels[index]) 赫兹").disabled(!settings.enabled)
                        Text(String(format: "%+.1f",settings.bands[index])).font(.caption.monospacedDigit()).frame(width: 42,alignment: .trailing)
                    }
                }
            }
            Section("播放增益") {
                HStack { Text("前级增益"); Spacer(); Text(String(format: "%+.1f dB",settings.gain)).monospacedDigit() }
                Slider(value: $settings.gain,in: -12...12,step: 0.5).accessibilityLabel("播放增益")
                Text("增益可独立使用。提升频段时自动预留余量，接近满幅时限幅。耳机、扬声器使用当前设置；远端 AirPlay 是否应用效果以系统处理路径为准。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section { Button("恢复平直与 0 dB") { settings.reset() } }
        }.navigationTitle("均衡器与增益").tint(.mint)
    }
}
