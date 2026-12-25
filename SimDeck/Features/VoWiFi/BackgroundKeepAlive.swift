import Foundation
import AVFoundation

/// Keeps the app alive in the background while VoWiFi is active by looping an inaudible PCM buffer
/// with AVAudioSession `.playback` + `.mixWithOthers` (requires no extra provisioning entitlements).
final class BackgroundKeepAlive: @unchecked Sendable {
    static let shared = BackgroundKeepAlive()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var isRunning = false
    private let lock = NSLock()

    private init() {}

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        // 1-second silent mono Float32 buffer at 8 kHz (ultra-low CPU/memory)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000) else {
            return
        }
        buffer.frameLength = 8000
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<8000 { channel[i] = 0.0 }
        }

        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.0

        do {
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            self.engine = engine
            self.player = player
            self.isRunning = true
        } catch {
            self.engine = nil
            self.player = nil
            self.isRunning = false
        }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard isRunning else { return }
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
