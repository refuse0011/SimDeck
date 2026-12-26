import Foundation
import AVFoundation

/// Zero-dependency real-time ITU-T G.711 (PCMU/PCMA) + RFC 3550 RTP audio engine for VoWiFi calls.
final class G711RTPEngine: @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var playbackFormat: AVAudioFormat?

    private let lock = NSLock()
    private var isRunning = false
    private var isMuted = false
    private var payloadType: UInt8 = 0 // 0 = PCMU, 8 = PCMA
    private var seq: UInt16 = UInt16.random(in: 1...50000)
    private var timestamp: UInt32 = UInt32.random(in: 1...1_000_000)
    private let ssrc: UInt32 = UInt32.random(in: 1...UInt32.max)
    private var outboundAccumulator: [Int16] = []
    private var onOutboundRTP: ((Data) -> Void)?

    func start(payloadType: UInt8, onOutboundRTP: @escaping @Sendable (Data) -> Void) {
        lock.lock()
        guard !isRunning else {
            lock.unlock()
            return
        }
        self.payloadType = (payloadType == 8) ? 8 : 0
        self.onOutboundRTP = onOutboundRTP
        self.outboundAccumulator.removeAll(keepingCapacity: true)
        self.isRunning = true
        lock.unlock()

        // Pause silent background keepalive while the call owns the audio session
        BackgroundKeepAlive.shared.stop()

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            try session.setPreferredSampleRate(8000)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            stop()
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        guard let rtpPCMFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false),
              let int16Format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 8000, channels: 1, interleaved: false) else {
            stop()
            return
        }

        engine.connect(player, to: engine.mainMixerNode, format: rtpPCMFormat)

        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let conv = AVAudioConverter(from: hwFormat, to: int16Format) else {
            stop()
            return
        }

        self.engine = engine
        self.player = player
        self.converter = conv
        self.playbackFormat = rtpPCMFormat

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.processMicBuffer(buffer, converter: conv, targetFormat: int16Format)
        }

        do {
            try engine.start()
            player.play()
        } catch {
            stop()
        }
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        isMuted = muted
        lock.unlock()
    }

    func setSpeaker(_ enabled: Bool) {
        let session = AVAudioSession.sharedInstance()
        try? session.overrideOutputAudioPort(enabled ? .speaker : .none)
    }

    func playInboundRTP(_ rtpPacket: Data) {
        guard rtpPacket.count > 12 else { return }
        let b = [UInt8](rtpPacket)
        let v = (b[0] >> 6) & 0x03
        guard v == 2 else { return }
        let cc = Int(b[0] & 0x0F)
        let hasExt = (b[0] & 0x10) != 0
        let pt = b[1] & 0x7F
        guard pt == 0 || pt == 8 else { return } // PCMU or PCMA

        var headerLen = 12 + cc * 4
        if hasExt, rtpPacket.count >= headerLen + 4 {
            let extWords = (Int(b[headerLen + 2]) << 8) | Int(b[headerLen + 3])
            headerLen += 4 + extWords * 4
        }
        guard rtpPacket.count > headerLen else { return }
        let payload = Array(b[headerLen...])

        lock.lock()
        let running = isRunning
        let p = player
        let fmt = playbackFormat
        lock.unlock()
        guard running, let p, let fmt else { return }

        guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(payload.count)),
              let ch = pcm.floatChannelData?[0] else { return }
        pcm.frameLength = AVAudioFrameCount(payload.count)
        for i in 0..<payload.count {
            let sample = (pt == 8) ? Self.alawToLinear(payload[i]) : Self.ulawToLinear(payload[i])
            ch[i] = Float(sample) / 32768.0
        }
        p.scheduleBuffer(pcm, completionHandler: nil)
    }

    func stop() {
        lock.lock()
        let wasRunning = isRunning
        isRunning = false
        let eng = engine
        let p = player
        engine = nil
        player = nil
        converter = nil
        playbackFormat = nil
        onOutboundRTP = nil
        outboundAccumulator.removeAll()
        lock.unlock()

        guard wasRunning else { return }
        eng?.inputNode.removeTap(onBus: 0)
        p?.stop()
        eng?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func processMicBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, targetFormat: AVAudioFormat) {
        let ratio = targetFormat.sampleRate / max(1, buffer.format.sampleRate)
        let outFrames = AVAudioFrameCount(max(160, Int(Double(buffer.frameLength) * ratio) + 32))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

        var fed = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard err == nil, outBuf.frameLength > 0, let samples = outBuf.int16ChannelData?[0] else { return }

        var packetsToSend: [Data] = []
        var callback: ((Data) -> Void)?

        lock.lock()
        guard isRunning, let cb = onOutboundRTP else {
            lock.unlock()
            return
        }
        callback = cb
        let muted = isMuted
        let pt = payloadType
        for i in 0..<Int(outBuf.frameLength) {
            outboundAccumulator.append(muted ? 0 : samples[i])
        }
        while outboundAccumulator.count >= 160 {
            let frame = Array(outboundAccumulator.prefix(160))
            outboundAccumulator.removeFirst(160)
            let pkt = buildRTPPacket(samples: frame, pt: pt)
            packetsToSend.append(pkt)
        }
        lock.unlock()

        if let callback {
            for pkt in packetsToSend {
                callback(pkt)
            }
        }
    }

    private func buildRTPPacket(samples: [Int16], pt: UInt8) -> Data {
        seq &+= 1
        timestamp &+= 160
        var pkt = Data(capacity: 12 + samples.count)
        pkt.append(0x80) // V=2
        pkt.append(pt & 0x7F)
        pkt.append(UInt8(seq >> 8))
        pkt.append(UInt8(seq & 0xFF))
        pkt.append(UInt8((timestamp >> 24) & 0xFF))
        pkt.append(UInt8((timestamp >> 16) & 0xFF))
        pkt.append(UInt8((timestamp >> 8) & 0xFF))
        pkt.append(UInt8(timestamp & 0xFF))
        pkt.append(UInt8((ssrc >> 24) & 0xFF))
        pkt.append(UInt8((ssrc >> 16) & 0xFF))
        pkt.append(UInt8((ssrc >> 8) & 0xFF))
        pkt.append(UInt8(ssrc & 0xFF))
        for s in samples {
            pkt.append(pt == 8 ? Self.linearToAlaw(s) : Self.linearToUlaw(s))
        }
        return pkt
    }

    // MARK: - ITU-T G.711 μ-law & A-law

    private static func linearToUlaw(_ pcm: Int16) -> UInt8 {
        var sample = Int(pcm)
        let sign: Int = sample < 0 ? 0x80 : 0x00
        if sample < 0 { sample = -sample }
        if sample > 32635 { sample = 32635 }
        sample += 0x84
        var exponent = 7
        var expMask = 0x4000
        while exponent > 0 && (sample & expMask) == 0 {
            exponent -= 1
            expMask >>= 1
        }
        let mantissa = (sample >> (exponent + 3)) & 0x0F
        return ~UInt8(sign | (exponent << 4) | mantissa)
    }

    private static func ulawToLinear(_ ulaw: UInt8) -> Int16 {
        let u = ~ulaw
        let sign = (u & 0x80) != 0
        let exponent = Int((u >> 4) & 0x07)
        let mantissa = Int(u & 0x0F)
        var sample = ((mantissa << 3) + 0x84) << exponent
        sample -= 0x84
        return Int16(clamping: sign ? -sample : sample)
    }

    private static func linearToAlaw(_ pcm: Int16) -> UInt8 {
        var sample = Int(pcm)
        let sign: Int = sample >= 0 ? 0x80 : 0x00
        if sample < 0 { sample = -sample }
        if sample > 32767 { sample = 32767 }
        let exponent: Int
        let mantissa: Int
        if sample >= 256 {
            var exp = 7
            var mask = 0x4000
            while exp > 1 && (sample & mask) == 0 {
                exp -= 1
                mask >>= 1
            }
            exponent = exp
            mantissa = (sample >> (exp + 3)) & 0x0F
        } else {
            exponent = 0
            mantissa = (sample >> 4) & 0x0F
        }
        return UInt8(sign | (exponent << 4) | mantissa) ^ 0x55
    }

    private static func alawToLinear(_ alaw: UInt8) -> Int16 {
        let a = alaw ^ 0x55
        let sign = (a & 0x80) == 0
        let exponent = Int((a >> 4) & 0x07)
        let mantissa = Int(a & 0x0F)
        let sample: Int
        if exponent == 0 {
            sample = (mantissa << 4) + 8
        } else {
            sample = ((mantissa << 4) + 0x108) << (exponent - 1)
        }
        return Int16(clamping: sign ? -sample : sample)
    }
}
