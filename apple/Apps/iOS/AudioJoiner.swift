import AudioToolbox
import AVFoundation

/// Joins a recording's parts into one .m4a without encoding them again.
/// They are all the same AAC, so their packets are copied across as they
/// are, each part put at its own time, with silence where nothing was
/// recorded: eight hours takes about as long as copying the file.
///
/// (AVFoundation's own passthrough export refuses to write an .m4a from
/// more than one part, and as .mp4 leaves the gaps to an edit list, which
/// many players ignore.)
enum AudioJoiner {
    struct Part: Sendable {
        let url: URL
        /// Seconds from the start of the recording.
        let offset: Double
    }

    enum Failure: Error { case differs, audio(OSStatus) }

    /// Throws when the parts can't be joined as they are (not AAC, or not
    /// all alike): encode them again instead.
    static func join(_ parts: [Part], to out: URL) throws {
        var output: AudioFileID?
        var format = AudioStreamBasicDescription()
        var silence: [Data] = []
        /// The next packet to write in the joined file, and the last one
        /// of the part before, kept back until it's known to be needed:
        /// packets can't be written over.
        var next: Int64 = 0
        var held: Data?
        var priming: Int64 = 0
        var end: Int64 = 0
        defer { if let output { AudioFileClose(output) } }

        for part in parts {
            let source = try Source(part.url)
            defer { source.close() }
            if output == nil {
                format = source.format
                priming = source.priming
                silence = try silentPackets(like: format)
                try check(AudioFileCreateWithURL(out as CFURL, kAudioFileM4AType, &format, .eraseFile, &output))
                if let output { source.cookie.withUnsafeBytes { _ = AudioFileSetProperty(output, kAudioFilePropertyMagicCookieData, UInt32($0.count), $0.baseAddress!) } }
            }
            guard let output, source.format.isLike(format) else { throw Failure.differs }
            let size = Int64(format.mFramesPerPacket)
            // The packets before the part's own audio only warm the decoder up.
            let lead = next == 0 && held == nil ? 0 : source.priming / size
            var base = Int64((part.offset * format.mSampleRate / Double(size)).rounded()) + (priming - source.priming) / size
            // The part before ends within this one's first packet: this one
            // has it (at most one packet, 64 ms at 16 kHz; keeping both
            // would make a long recording drift). Any longer, and this part
            // starts that much later, so no more than that is lost.
            let free = next + (held == nil ? 0 : 1)
            if base + lead < free - 1 { base = free - 1 - lead }
            if let last = held, base + lead >= free { try write([last], to: output, at: &next) }
            held = nil
            while next < base + lead {
                let packet = silence[Int(next % Int64(silence.count))]
                try write([packet], to: output, at: &next)
            }
            let used = min(source.packets, (source.priming + source.frames + size - 1) / size)
            try source.read(from: lead, to: used) { packets in
                if let last = held { try write([last], to: output, at: &next) }
                try write(Array(packets.dropLast()), to: output, at: &next)
                held = packets.last
            }
            end = base * size + source.priming - priming + source.frames
        }
        guard let output else { throw Failure.differs }
        if let held { try write([held], to: output, at: &next) }
        let total = next * Int64(format.mFramesPerPacket)
        var table = AudioFilePacketTableInfo(mNumberValidFrames: min(end, total - priming), mPrimingFrames: Int32(priming),
                                             mRemainderFrames: Int32(max(0, total - priming - end)))
        try check(AudioFileSetProperty(output, kAudioFilePropertyPacketTableInfo, UInt32(MemoryLayout.size(ofValue: table)), &table))
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw Failure.audio(status) }
    }

    private static func write(_ packets: [Data], to file: AudioFileID, at next: inout Int64) throws {
        guard !packets.isEmpty else { return }
        var bytes = Data()
        var table: [AudioStreamPacketDescription] = []
        for p in packets {
            table.append(.init(mStartOffset: Int64(bytes.count), mVariableFramesInPacket: 0, mDataByteSize: UInt32(p.count)))
            bytes.append(p)
        }
        var count = UInt32(packets.count)
        let status = bytes.withUnsafeBytes { AudioFileWritePackets(file, false, UInt32($0.count), &table, next, &count, $0.baseAddress!) }
        try check(status)
        next += Int64(count)
    }

    /// Silence in the same AAC, a few packets of it from its middle.
    private static func silentPackets(like format: AudioStreamBasicDescription) throws -> [Data] {
        let url = URL.temporaryDirectory.appending(path: "silence-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.mSampleRate,
            AVNumberOfChannelsKey: Int(format.mChannelsPerFrame),
        ])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else { throw Failure.differs }
        buffer.frameLength = 16_384
        try file.write(from: buffer)
        file.close()
        let source = try Source(url)
        defer { source.close() }
        var packets: [Data] = []
        try source.read(from: 6, to: 10) { packets += $0 }
        guard !packets.isEmpty else { throw Failure.differs }
        return packets
    }

    private struct Source {
        let id: AudioFileID
        let format: AudioStreamBasicDescription
        let cookie: Data
        let packets: Int64
        let priming: Int64
        let frames: Int64

        init(_ url: URL) throws {
            var id: AudioFileID?
            try check(AudioFileOpenURL(url as CFURL, .readPermission, 0, &id))
            guard let id else { throw Failure.differs }
            do {
                func get<T>(_ property: AudioFilePropertyID, _ value: T) throws -> T {
                    var value = value
                    var size = UInt32(MemoryLayout<T>.size)
                    try check(AudioFileGetProperty(id, property, &size, &value))
                    return value
                }
                format = try get(kAudioFilePropertyDataFormat, AudioStreamBasicDescription())
                guard format.mFormatID == kAudioFormatMPEG4AAC, format.mFramesPerPacket > 0 else { throw Failure.differs }
                packets = Int64(try get(kAudioFilePropertyAudioDataPacketCount, UInt64(0)))
                let table = try get(kAudioFilePropertyPacketTableInfo, AudioFilePacketTableInfo())
                priming = Int64(table.mPrimingFrames)
                frames = table.mNumberValidFrames
                var size: UInt32 = 0
                try check(AudioFileGetPropertyInfo(id, kAudioFilePropertyMagicCookieData, &size, nil))
                var bytes = [UInt8](repeating: 0, count: Int(size))
                try check(AudioFileGetProperty(id, kAudioFilePropertyMagicCookieData, &size, &bytes))
                cookie = Data(bytes.prefix(Int(size)))
            } catch {
                AudioFileClose(id)
                throw error
            }
            self.id = id
        }

        func close() { AudioFileClose(id) }

        func read(from first: Int64, to end: Int64, _ take: ([Data]) throws -> Void) throws {
            var at = first
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            var table = [AudioStreamPacketDescription](repeating: .init(), count: 512)
            while at < end {
                var size = UInt32(buffer.count)
                var count = UInt32(min(Int64(table.count), end - at))
                try check(AudioFileReadPacketData(id, false, &size, &table, at, &count, &buffer))
                guard count > 0 else { return }
                try take(table.prefix(Int(count)).map {
                    Data(buffer[Int($0.mStartOffset)..<Int($0.mStartOffset) + Int($0.mDataByteSize)])
                })
                at += Int64(count)
            }
        }
    }
}

private extension AudioStreamBasicDescription {
    func isLike(_ other: Self) -> Bool {
        mFormatID == other.mFormatID && mSampleRate == other.mSampleRate
            && mChannelsPerFrame == other.mChannelsPerFrame && mFramesPerPacket == other.mFramesPerPacket
    }
}
