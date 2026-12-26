import Foundation
import AVFoundation

/// Real-time VoWiFi RTP audio engine supporting AMR-WB (16kHz), AMR-NB (8kHz), and G.711 (PCMU/PCMA, 8kHz).
/// Uses vendored Apache 2.0 `opencore-amr` (AMR-NB enc/dec + AMR-WB dec) and `vo-amrwbenc` (AMR-WB enc)
/// with RFC 4867 octet-aligned and bandwidth-efficient RTP packetization.
final class G711RTPEngine: @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var playbackFormat: AVAudioFormat?

    private let lock = NSLock()
    private var isRunning = false
    private var isMuted = false
    private var codec: VoWiFiAudioCodec = .defaultPCMU
    private var seq: UInt16 = UInt16.random(in: 1...50000)
    private var timestamp: UInt32 = UInt32.random(in: 1...1_000_000)
    private let ssrc: UInt32 = UInt32.random(in: 1...UInt32.max)
    private var outboundAccumulator: [Int16] = []
    private var onOutboundRTP: ((Data) -> Void)?

    private var amrNBEnc: UnsafeMutableRawPointer?
    private var amrNBDec: UnsafeMutableRawPointer?
    private var amrWBEnc: UnsafeMutableRawPointer?
    private var amrWBDec: UnsafeMutableRawPointer?

    // Lightweight RTP jitter buffer (reorder out-of-order packets, 60ms prebuffer, 240ms cap)
    private var jitterPackets: [(seq: UInt16, pt: UInt8, payload: [UInt8])] = []
    private var lastPlayedSeq: UInt16?
    private var jitterPrimed = false
    private let jitterTargetFrames = 3
    private let jitterMaxFrames = 12

    // Speech bit counts per Frame Type (RFC 4867 / 3GPP TS 26.101 & TS 26.201)
    private static let amrNBBits: [Int] = [95, 103, 118, 134, 148, 159, 204, 244, 39]
    private static let amrWBBits: [Int] = [132, 177, 253, 285, 317, 365, 397, 461, 477, 40]

    func start(codec: VoWiFiAudioCodec, onOutboundRTP: @escaping @Sendable (Data) -> Void) {
        lock.lock()
        guard !isRunning else {
            lock.unlock()
            return
        }
        self.codec = codec
        self.onOutboundRTP = onOutboundRTP
        self.outboundAccumulator.removeAll(keepingCapacity: true)
        self.jitterPackets.removeAll(keepingCapacity: true)
        self.lastPlayedSeq = nil
        self.jitterPrimed = false
        switch codec.kind {
        case .amrNB:
            amrNBEnc = Encoder_Interface_init(0)
            amrNBDec = Decoder_Interface_init()
        case .amrWB:
            amrWBEnc = E_IF_init()
            amrWBDec = D_IF_init()
        case .pcma, .pcmu:
            break
        }
        self.isRunning = true
        lock.unlock()

        BackgroundKeepAlive.shared.stop()

        let sampleRate = codec.kind.sampleRate
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            try session.setPreferredSampleRate(sampleRate)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            stop()
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        guard let rtpPCMFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let int16Format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: false) else {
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

    /// Sends an RFC 4733 telephone-event DTMF digit (0-9, *, #) on the active RTP stream.
    func sendDTMF(_ digit: Character, payloadType: UInt8 = 101, clockRate: Int = 8000) {
        let event: UInt8
        switch digit {
        case "0": event = 0
        case "1": event = 1
        case "2": event = 2
        case "3": event = 3
        case "4": event = 4
        case "5": event = 5
        case "6": event = 6
        case "7": event = 7
        case "8": event = 8
        case "9": event = 9
        case "*": event = 10
        case "#": event = 11
        default: return
        }

        let step = UInt16(max(160, clockRate / 50)) // 20ms in clockRate ticks
        let volume: UInt8 = 10 // -10 dBm0

        lock.lock()
        guard isRunning, let cb = onOutboundRTP else {
            lock.unlock()
            return
        }
        let eventTS = timestamp
        var packets: [Data] = []
        // 6 ongoing packets (120ms) + 3 redundant end-of-event packets (RFC 4733 §2.5.1.1)
        for i in 1...6 {
            let dur = step &* UInt16(i)
            let payload = Data([event, volume & 0x3F, UInt8(dur >> 8), UInt8(dur & 0xFF)])
            packets.append(buildRTPPacketRaw(payload: payload, pt: payloadType, marker: i == 1, ts: eventTS))
        }
        let finalDur = step &* 7
        for _ in 0..<3 {
            let payload = Data([event, 0x80 | (volume & 0x3F), UInt8(finalDur >> 8), UInt8(finalDur & 0xFF)])
            packets.append(buildRTPPacketRaw(payload: payload, pt: payloadType, marker: false, ts: eventTS))
        }
        lock.unlock()

        DispatchQueue.global(qos: .userInteractive).async {
            for (idx, pkt) in packets.enumerated() {
                cb(pkt)
                if idx < 6 {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
        }
    }

    func playInboundRTP(_ rtpPacket: Data) {
        guard rtpPacket.count > 12 else { return }
        let b = [UInt8](rtpPacket)
        guard ((b[0] >> 6) & 0x03) == 2 else { return }
        let cc = Int(b[0] & 0x0F)
        let hasExt = (b[0] & 0x10) != 0
        let pt = b[1] & 0x7F
        let pktSeq = (UInt16(b[2]) << 8) | UInt16(b[3])

        var headerLen = 12 + cc * 4
        if hasExt, rtpPacket.count >= headerLen + 4 {
            let extWords = (Int(b[headerLen + 2]) << 8) | Int(b[headerLen + 3])
            headerLen += 4 + extWords * 4
        }
        guard rtpPacket.count > headerLen else { return }
        let payload = Array(b[headerLen...])

        var toPlay: [(pt: UInt8, payload: [UInt8])] = []
        lock.lock()
        let running = isRunning
        let p = player
        let fmt = playbackFormat
        let activeCodec = codec
        let nbDec = amrNBDec
        let wbDec = amrWBDec

        if running {
            // Drop duplicate or severely stale packets using wrap-safe 16-bit sequence delta
            let isStale: Bool = {
                guard let last = lastPlayedSeq else { return false }
                let delta = Int16(bitPattern: pktSeq &- last)
                return delta <= 0 && delta > -2000
            }()
            if !isStale && !jitterPackets.contains(where: { $0.seq == pktSeq }) {
                jitterPackets.append((seq: pktSeq, pt: pt, payload: payload))
                jitterPackets.sort { Int16(bitPattern: $0.seq &- $1.seq) < 0 }
                if !jitterPrimed && jitterPackets.count >= jitterTargetFrames {
                    jitterPrimed = true
                }
                if jitterPrimed {
                    // Drain in-order head frames (and force-drain if buffer exceeds max cap)
                    while !jitterPackets.isEmpty {
                        let head = jitterPackets[0]
                        if let last = lastPlayedSeq {
                            let step = Int16(bitPattern: head.seq &- last)
                            if step == 1 || jitterPackets.count > jitterMaxFrames {
                                jitterPackets.removeFirst()
                                lastPlayedSeq = head.seq
                                toPlay.append((head.pt, head.payload))
                            } else {
                                break
                            }
                        } else {
                            jitterPackets.removeFirst()
                            lastPlayedSeq = head.seq
                            toPlay.append((head.pt, head.payload))
                        }
                    }
                }
            }
        }
        lock.unlock()
        guard running, let p, let fmt, !toPlay.isEmpty else { return }

        var decodedChunks: [[Int16]] = []
        for item in toPlay {
            if item.pt == 0 || item.pt == 8 {
                var samples = [Int16](repeating: 0, count: item.payload.count)
                for i in 0..<item.payload.count {
                    samples[i] = (item.pt == 8) ? Self.alawToLinear(item.payload[i]) : Self.ulawToLinear(item.payload[i])
                }
                decodedChunks.append(samples)
            } else if item.pt == activeCodec.payloadType && (activeCodec.kind == .amrNB || activeCodec.kind == .amrWB) {
                let isWB = (activeCodec.kind == .amrWB)
                let frames = Self.unpackRFC4867(payload: item.payload, isWideband: isWB, octetAligned: activeCodec.octetAligned)
                for frame in frames where !frame.isEmpty {
                    var outPCM = [Int16](repeating: 0, count: isWB ? 320 : 160)
                    if isWB, let wbDec {
                        frame.withUnsafeBufferPointer { inPtr in
                            outPCM.withUnsafeMutableBufferPointer { outPtr in
                                D_IF_decode(wbDec, inPtr.baseAddress, outPtr.baseAddress, 0)
                            }
                        }
                        decodedChunks.append(outPCM)
                    } else if !isWB, let nbDec {
                        frame.withUnsafeBufferPointer { inPtr in
                            outPCM.withUnsafeMutableBufferPointer { outPtr in
                                Decoder_Interface_Decode(nbDec, inPtr.baseAddress, outPtr.baseAddress, 0)
                            }
                        }
                        decodedChunks.append(outPCM)
                    }
                }
            }
        }

        for samples in decodedChunks where !samples.isEmpty {
            guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)),
                  let ch = pcm.floatChannelData?[0] else { continue }
            pcm.frameLength = AVAudioFrameCount(samples.count)
            for i in 0..<samples.count {
                ch[i] = Float(samples[i]) / 32768.0
            }
            p.scheduleBuffer(pcm, completionHandler: nil)
        }
    }

    func stop() {
        lock.lock()
        let wasRunning = isRunning
        isRunning = false
        let eng = engine
        let p = player
        let nbE = amrNBEnc
        let nbD = amrNBDec
        let wbE = amrWBEnc
        let wbD = amrWBDec
        engine = nil
        player = nil
        converter = nil
        playbackFormat = nil
        onOutboundRTP = nil
        amrNBEnc = nil
        amrNBDec = nil
        amrWBEnc = nil
        amrWBDec = nil
        outboundAccumulator.removeAll()
        jitterPackets.removeAll()
        lastPlayedSeq = nil
        jitterPrimed = false
        lock.unlock()

        if let eng { eng.inputNode.removeTap(onBus: 0) }
        p?.stop()
        eng?.stop()
        if let nbE { Encoder_Interface_exit(nbE) }
        if let nbD { Decoder_Interface_exit(nbD) }
        if let wbE { E_IF_exit(wbE) }
        if let wbD { D_IF_exit(wbD) }
        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func processMicBuffer(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, targetFormat: AVAudioFormat) {
        let ratio = targetFormat.sampleRate / max(1, buffer.format.sampleRate)
        let outFrames = AVAudioFrameCount(max(320, Int(Double(buffer.frameLength) * ratio) + 64))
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
        let activeCodec = codec
        let frameSize = activeCodec.kind.frameSamples
        for i in 0..<Int(outBuf.frameLength) {
            outboundAccumulator.append(muted ? 0 : samples[i])
        }
        while outboundAccumulator.count >= frameSize {
            let frame = Array(outboundAccumulator.prefix(frameSize))
            outboundAccumulator.removeFirst(frameSize)
            if let rtpPayload = encodeFrame(frame, codec: activeCodec) {
                packetsToSend.append(buildRTPPacket(payload: rtpPayload, pt: activeCodec.payloadType, sampleStep: UInt32(frameSize)))
            }
        }
        lock.unlock()

        if let callback {
            for pkt in packetsToSend {
                callback(pkt)
            }
        }
    }

    private func encodeFrame(_ samples: [Int16], codec: VoWiFiAudioCodec) -> Data? {
        switch codec.kind {
        case .pcmu:
            var out = Data(capacity: samples.count)
            for s in samples { out.append(Self.linearToUlaw(s)) }
            return out
        case .pcma:
            var out = Data(capacity: samples.count)
            for s in samples { out.append(Self.linearToAlaw(s)) }
            return out
        case .amrNB:
            guard let enc = amrNBEnc else { return nil }
            var raw = [UInt8](repeating: 0, count: 64)
            let len = samples.withUnsafeBufferPointer { sPtr in
                raw.withUnsafeMutableBufferPointer { oPtr in
                    Int(Encoder_Interface_Encode(enc, MR122, sPtr.baseAddress, oPtr.baseAddress, 0))
                }
            }
            guard len > 0 else { return nil }
            return Data(Self.packRFC4867(mimeFrame: Array(raw.prefix(len)), isWideband: false, octetAligned: codec.octetAligned))
        case .amrWB:
            guard let enc = amrWBEnc else { return nil }
            var raw = [UInt8](repeating: 0, count: 80)
            // Mode 8 = 23.85 kbps (widely supported HD VoWiFi rate)
            let len = samples.withUnsafeBufferPointer { sPtr in
                raw.withUnsafeMutableBufferPointer { oPtr in
                    Int(E_IF_encode(enc, 8, sPtr.baseAddress, oPtr.baseAddress, 0))
                }
            }
            guard len > 0 else { return nil }
            return Data(Self.packRFC4867(mimeFrame: Array(raw.prefix(len)), isWideband: true, octetAligned: codec.octetAligned))
        }
    }

    private func buildRTPPacket(payload: Data, pt: UInt8, sampleStep: UInt32) -> Data {
        timestamp &+= sampleStep
        return buildRTPPacketRaw(payload: payload, pt: pt, marker: false, ts: timestamp)
    }

    private func buildRTPPacketRaw(payload: Data, pt: UInt8, marker: Bool, ts: UInt32) -> Data {
        seq &+= 1
        var pkt = Data(capacity: 12 + payload.count)
        pkt.append(0x80) // V=2
        pkt.append((marker ? 0x80 : 0x00) | (pt & 0x7F))
        pkt.append(UInt8(seq >> 8))
        pkt.append(UInt8(seq & 0xFF))
        pkt.append(UInt8((ts >> 24) & 0xFF))
        pkt.append(UInt8((ts >> 16) & 0xFF))
        pkt.append(UInt8((ts >> 8) & 0xFF))
        pkt.append(UInt8(ts & 0xFF))
        pkt.append(UInt8((ssrc >> 24) & 0xFF))
        pkt.append(UInt8((ssrc >> 16) & 0xFF))
        pkt.append(UInt8((ssrc >> 8) & 0xFF))
        pkt.append(UInt8(ssrc & 0xFF))
        pkt.append(payload)
        return pkt
    }

    // MARK: - RFC 4867 AMR / AMR-WB Packetizer & Depacketizer

    private static func packRFC4867(mimeFrame: [UInt8], isWideband: Bool, octetAligned: Bool) -> [UInt8] {
        guard !mimeFrame.isEmpty else { return [] }
        let toc = mimeFrame[0]
        let ft = Int((toc >> 3) & 0x0F)
        let q = Int((toc >> 2) & 0x01)
        let bitTable = isWideband ? amrWBBits : amrNBBits
        let speechBits = (ft < bitTable.count) ? bitTable[ft] : 0
        let speechBytes = Array(mimeFrame.dropFirst())

        if octetAligned {
            var out: [UInt8] = [0xF0, UInt8((ft << 3) | (q << 2))] // CMR=15 (no request), F=0
            out.append(contentsOf: speechBytes)
            return out
        } else {
            var writer = BitWriter()
            writer.append(value: 0x0F, bits: 4) // CMR = 15
            writer.append(value: 0, bits: 1)    // F = 0 (last frame)
            writer.append(value: UInt32(ft), bits: 4)
            writer.append(value: UInt32(q), bits: 1)
            writer.appendBytes(speechBytes, totalBits: speechBits)
            return writer.finish()
        }
    }

    private static func unpackRFC4867(payload: [UInt8], isWideband: Bool, octetAligned: Bool) -> [[UInt8]] {
        guard payload.count >= 2 else { return [] }
        let bitTable = isWideband ? amrWBBits : amrNBBits
        var frames: [[UInt8]] = []

        if octetAligned {
            // Byte 0: CMR(4) | reserved(4)
            var idx = 1
            var tocs: [(ft: Int, q: Int)] = []
            while idx < payload.count {
                let toc = payload[idx]
                idx += 1
                let f = (toc & 0x80) != 0
                let ft = Int((toc >> 3) & 0x0F)
                let q = Int((toc >> 2) & 0x01)
                tocs.append((ft, q))
                if !f { break }
            }
            for entry in tocs {
                let bits = (entry.ft < bitTable.count) ? bitTable[entry.ft] : 0
                let byteLen = (bits + 7) / 8
                guard idx + byteLen <= payload.count else { break }
                var mime: [UInt8] = [UInt8((entry.ft << 3) | (entry.q << 2))]
                if byteLen > 0 {
                    mime.append(contentsOf: payload[idx..<(idx + byteLen)])
                }
                idx += byteLen
                frames.append(mime)
            }
        } else {
            var reader = BitReader(bytes: payload)
            _ = reader.read(bits: 4) // CMR
            var tocs: [(ft: Int, q: Int)] = []
            while reader.remainingBits >= 6 {
                let f = reader.read(bits: 1)
                let ft = Int(reader.read(bits: 4))
                let q = Int(reader.read(bits: 1))
                tocs.append((ft, q))
                if f == 0 { break }
            }
            for entry in tocs {
                let bits = (entry.ft < bitTable.count) ? bitTable[entry.ft] : 0
                guard reader.remainingBits >= bits else { break }
                var mime: [UInt8] = [UInt8((entry.ft << 3) | (entry.q << 2))]
                if bits > 0 {
                    mime.append(contentsOf: reader.readBytes(totalBits: bits))
                }
                frames.append(mime)
            }
        }
        return frames
    }

    private struct BitWriter {
        private var bytes: [UInt8] = []
        private var cur: UInt8 = 0
        private var bitPos = 0

        mutating func append(value: UInt32, bits: Int) {
            for i in stride(from: bits - 1, through: 0, by: -1) {
                let bit = UInt8((value >> i) & 1)
                cur = (cur << 1) | bit
                bitPos += 1
                if bitPos == 8 {
                    bytes.append(cur)
                    cur = 0
                    bitPos = 0
                }
            }
        }

        mutating func appendBytes(_ src: [UInt8], totalBits: Int) {
            var emitted = 0
            for byte in src {
                for i in stride(from: 7, through: 0, by: -1) {
                    if emitted >= totalBits { return }
                    let bit = (byte >> i) & 1
                    cur = (cur << 1) | bit
                    bitPos += 1
                    emitted += 1
                    if bitPos == 8 {
                        bytes.append(cur)
                        cur = 0
                        bitPos = 0
                    }
                }
            }
        }

        mutating func finish() -> [UInt8] {
            if bitPos > 0 {
                cur <<= (8 - bitPos)
                bytes.append(cur)
            }
            return bytes
        }
    }

    private struct BitReader {
        private let bytes: [UInt8]
        private var bitOffset = 0
        var remainingBits: Int { bytes.count * 8 - bitOffset }

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func read(bits: Int) -> UInt32 {
            var out: UInt32 = 0
            for _ in 0..<bits {
                let byteIdx = bitOffset / 8
                let shift = 7 - (bitOffset % 8)
                let bit = (byteIdx < bytes.count) ? ((bytes[byteIdx] >> shift) & 1) : 0
                out = (out << 1) | UInt32(bit)
                bitOffset += 1
            }
            return out
        }

        mutating func readBytes(totalBits: Int) -> [UInt8] {
            let outLen = (totalBits + 7) / 8
            var out = [UInt8](repeating: 0, count: outLen)
            for i in 0..<totalBits {
                let bit = UInt8(read(bits: 1))
                let byteIdx = i / 8
                let shift = 7 - (i % 8)
                out[byteIdx] |= (bit << shift)
            }
            return out
        }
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
