import AppKit
import AVFoundation
import Foundation

/// 单段本机保存的通话录音元数据。
struct CallRecordingItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let fileName: String
    let number: String
    let direction: String // "in" | "out"
    let sessionID: String?
    let startedAt: Date
    let endedAt: Date
    let durationSeconds: TimeInterval
    let fileSizeBytes: Int64

    var isIncoming: Bool { direction == "in" }

    var displayNumber: String {
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知号码" : trimmed
    }

    var formattedDuration: String {
        Self.formatDuration(durationSeconds)
    }

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: max(0, fileSizeBytes), countStyle: .file)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

/// 实时线程安全的双向音频采集与编码器。
/// 音频回调只做 tryLock 写入内存队列，磁盘编码与落盘全部在独立 writerQueue 完成。
final class CallRecordingSink: @unchecked Sendable {
    static let shared = CallRecordingSink()
    static let sampleRate: Double = 48_000

    struct ActiveSessionMetadata: Sendable {
        let id: String
        let fileName: String
        let fileURL: URL
        let number: String
        let direction: String
        let sessionID: String?
        let startedAt: Date
    }

    private let bufferLock = NSLock()
    private let writerQueue = DispatchQueue(label: "com.djonehub.call-recording-writer", qos: .utility)

    private var recordingFlag = false
    private var remoteBuffer: [Float32] = []
    private var localBuffer: [Float32] = []

    // 仅在 writerQueue 访问
    private var audioFile: AVAudioFile?
    private var activeMeta: ActiveSessionMetadata?
    private var writtenFrames: AVAudioFramePosition = 0
    private var flushTimer: DispatchSourceTimer?

    private static let maxBufferedFrames = Int(sampleRate * 2.0)

    private init() {}

    /// 供 AudioBridge 下行（对方 48kHz 单声道 Float32）回调调用，绝不阻塞实时线程。
    func appendRemoteSamples(_ samples: [Float32]) {
        guard !samples.isEmpty else { return }
        guard bufferLock.try() else { return }
        defer { bufferLock.unlock() }
        guard recordingFlag else { return }
        remoteBuffer.append(contentsOf: samples)
        if remoteBuffer.count > Self.maxBufferedFrames {
            remoteBuffer.removeFirst(remoteBuffer.count - Self.maxBufferedFrames)
        }
    }

    /// 供 AudioBridge 上行（本机 AEC 麦克风 48kHz 单声道 Float32）回调调用，绝不阻塞实时线程。
    func appendLocalSamples(_ samples: [Float32]) {
        guard !samples.isEmpty else { return }
        guard bufferLock.try() else { return }
        defer { bufferLock.unlock() }
        guard recordingFlag else { return }
        localBuffer.append(contentsOf: samples)
        if localBuffer.count > Self.maxBufferedFrames {
            localBuffer.removeFirst(localBuffer.count - Self.maxBufferedFrames)
        }
    }

    /// 双向混音与软限幅：单方说话保持原音量，双方同时发声时平滑限幅防爆音。
    static func mixMonoSamples(remote: [Float32], local: [Float32]) -> [Float32] {
        let count = max(remote.count, local.count)
        guard count > 0 else { return [] }
        var mixed = [Float32](repeating: 0, count: count)
        for idx in 0..<count {
            let r = idx < remote.count ? remote[idx] : 0
            let l = idx < local.count ? local[idx] : 0
            let raw = Double(r) + Double(l)
            let sample: Double
            if !raw.isFinite {
                sample = 0
            } else if abs(raw) <= 0.9 {
                sample = raw
            } else if raw > 0 {
                sample = 0.9 + 0.1 * tanh((raw - 0.9) * 3.0)
            } else {
                sample = -0.9 + 0.1 * tanh((raw + 0.9) * 3.0)
            }
            mixed[idx] = Float32(max(-1.0, min(1.0, sample)))
        }
        return mixed
    }

    func start(
        in directory: URL,
        number: String,
        direction: String,
        sessionID: String?
    ) throws -> ActiveSessionMetadata {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var startError: Error?
        var createdMeta: ActiveSessionMetadata?

        writerQueue.sync {
            // 若上一次会话未关闭，先安全落盘。
            if activeMeta != nil {
                _ = finishOnWriterQueue()
            }

            let now = Date()
            let id = UUID().uuidString
            let stem = Self.makeFileStem(date: now, direction: direction, number: number)
            let m4aURL = directory.appendingPathComponent("\(stem).m4a")
            let wavURL = directory.appendingPathComponent("\(stem).wav")

            do {
                let file: AVAudioFile
                let chosenURL: URL
                do {
                    let aacSettings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: Self.sampleRate,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderBitRateKey: 64_000,
                    ]
                    file = try AVAudioFile(
                        forWriting: m4aURL,
                        settings: aacSettings,
                        commonFormat: .pcmFormatFloat32,
                        interleaved: false
                    )
                    chosenURL = m4aURL
                } catch {
                    // 回退至 16-bit PCM WAV，确保任意系统环境下均可稳定录音。
                    try? FileManager.default.removeItem(at: m4aURL)
                    let pcmSettings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: Self.sampleRate,
                        AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 16,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMIsNonInterleaved: false,
                    ]
                    file = try AVAudioFile(
                        forWriting: wavURL,
                        settings: pcmSettings,
                        commonFormat: .pcmFormatFloat32,
                        interleaved: false
                    )
                    chosenURL = wavURL
                }

                let meta = ActiveSessionMetadata(
                    id: id,
                    fileName: chosenURL.lastPathComponent,
                    fileURL: chosenURL,
                    number: number,
                    direction: direction,
                    sessionID: sessionID,
                    startedAt: now
                )

                bufferLock.lock()
                remoteBuffer.removeAll(keepingCapacity: true)
                localBuffer.removeAll(keepingCapacity: true)
                recordingFlag = true
                bufferLock.unlock()

                audioFile = file
                activeMeta = meta
                writtenFrames = 0
                startFlushTimerOnWriterQueue()
                createdMeta = meta
            } catch {
                startError = error
            }
        }

        if let startError {
            throw startError
        }
        guard let createdMeta else {
            throw NSError(domain: "CallRecordingSink", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法初始化通话录音文件"])
        }
        return createdMeta
    }

    func stop(completion: @escaping @Sendable (CallRecordingItem?) -> Void) {
        writerQueue.async {
            let item = self.finishOnWriterQueue()
            completion(item)
        }
    }

    func stopSynchronously() -> CallRecordingItem? {
        writerQueue.sync {
            finishOnWriterQueue()
        }
    }

    private func startFlushTimerOnWriterQueue() {
        flushTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            self?.drainAndWriteOnWriterQueue(drainAll: false)
        }
        flushTimer = timer
        timer.resume()
    }

    private func drainAndWriteOnWriterQueue(drainAll: Bool) {
        guard let file = audioFile else { return }

        var remoteChunk: [Float32] = []
        var localChunk: [Float32] = []

        bufferLock.lock()
        let rCount = remoteBuffer.count
        let lCount = localBuffer.count
        if drainAll {
            if rCount > 0 {
                remoteChunk = remoteBuffer
                remoteBuffer.removeAll(keepingCapacity: true)
            }
            if lCount > 0 {
                localChunk = localBuffer
                localBuffer.removeAll(keepingCapacity: true)
            }
        } else {
            let aligned = min(rCount, lCount)
            if aligned >= 512 {
                let take = min(aligned, 4_800)
                remoteChunk = Array(remoteBuffer.prefix(take))
                localChunk = Array(localBuffer.prefix(take))
                remoteBuffer.removeFirst(take)
                localBuffer.removeFirst(take)
            } else if max(rCount, lCount) >= 4_800 {
                // 单侧暂时静音或重连时仍继续写盘，防止录音中断或漂移过大。
                let take = 2_400
                let rTake = min(rCount, take)
                let lTake = min(lCount, take)
                if rTake > 0 {
                    remoteChunk = Array(remoteBuffer.prefix(rTake))
                    remoteBuffer.removeFirst(rTake)
                }
                if lTake > 0 {
                    localChunk = Array(localBuffer.prefix(lTake))
                    localBuffer.removeFirst(lTake)
                }
            }
        }
        bufferLock.unlock()

        let mixed = Self.mixMonoSamples(remote: remoteChunk, local: localChunk)
        guard !mixed.isEmpty else { return }
        writeFloatMono(mixed, to: file)
    }

    private func writeFloatMono(_ samples: [Float32], to file: AVAudioFile) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
            return
        }
        let chunkSize = 4_800
        var offset = 0
        while offset < samples.count {
            let count = min(chunkSize, samples.count - offset)
            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channelData = pcmBuffer.floatChannelData else {
                break
            }
            pcmBuffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                channelData[0].update(from: base.advanced(by: offset), count: count)
            }
            do {
                try file.write(from: pcmBuffer)
                writtenFrames += AVAudioFramePosition(count)
            } catch {
                break
            }
            offset += count
        }
    }

    private func finishOnWriterQueue() -> CallRecordingItem? {
        flushTimer?.cancel()
        flushTimer = nil

        bufferLock.lock()
        recordingFlag = false
        bufferLock.unlock()

        drainAndWriteOnWriterQueue(drainAll: true)

        let meta = activeMeta
        let frames = writtenFrames
        audioFile = nil
        activeMeta = nil
        writtenFrames = 0

        bufferLock.lock()
        remoteBuffer.removeAll(keepingCapacity: false)
        localBuffer.removeAll(keepingCapacity: false)
        bufferLock.unlock()

        guard let meta else { return nil }
        let endedAt = Date()
        let attrs = try? FileManager.default.attributesOfItem(atPath: meta.fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        // 若未采集到任何有效音频帧且文件为空，则自动清理空壳文件。
        if frames == 0 && size < 256 {
            try? FileManager.default.removeItem(at: meta.fileURL)
            return nil
        }

        let audioDuration = Double(frames) / Self.sampleRate
        let wallDuration = max(0, endedAt.timeIntervalSince(meta.startedAt))
        let duration = audioDuration > 0.2 ? audioDuration : wallDuration

        return CallRecordingItem(
            id: meta.id,
            fileName: meta.fileName,
            number: meta.number,
            direction: meta.direction,
            sessionID: meta.sessionID,
            startedAt: meta.startedAt,
            endedAt: endedAt,
            durationSeconds: duration,
            fileSizeBytes: size
        )
    }

    static func makeFileStem(date: Date, direction: String, number: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        let dirTag = direction == "in" ? "in" : "out"
        let sanitized = sanitizeNumberForFilename(number)
        return "call_\(stamp)_\(dirTag)_\(sanitized)"
    }

    static func sanitizeNumberForFilename(_ number: String) -> String {
        let allowed = CharacterSet(charactersIn: "0123456789+")
        let cleaned = number.unicodeScalars
            .filter { allowed.contains($0) }
            .map { $0 == "+" ? "plus" : String($0) }
            .joined()
        if cleaned.isEmpty {
            return "unknown"
        }
        return String(cleaned.prefix(24))
    }
}

/// 通话录音状态管理、索引持久化与内置回放控制器。
@MainActor
final class CallRecorderStore: NSObject, ObservableObject {
    static let shared = CallRecorderStore()

    private static let autoRecordKey = "callAutoRecordEnabled"

    @Published var autoRecordEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoRecordEnabled, forKey: Self.autoRecordKey)
        }
    }

    @Published private(set) var isRecording = false
    @Published private(set) var activeNumber: String = ""
    @Published private(set) var activeSessionID: String?
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var recordings: [CallRecordingItem] = []
    @Published var lastError: String?

    // 内置回放状态
    @Published private(set) var playingRecordingID: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackCurrentTime: TimeInterval = 0
    @Published private(set) var playbackDuration: TimeInterval = 0

    let recordingsDirectory: URL
    private let indexURL: URL
    private let sink: CallRecordingSink

    private var recordingStartedAt: Date?
    private var elapsedTimer: Timer?
    private var audioPlayer: AVAudioPlayer?
    private var playbackTimer: Timer?

    init(
        recordingsDirectory: URL? = nil,
        sink: CallRecordingSink = .shared
    ) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = recordingsDirectory ?? base.appendingPathComponent("DJOneHubNative/recordings", isDirectory: true)
        self.recordingsDirectory = dir
        self.indexURL = dir.appendingPathComponent("recordings-index.json")
        self.sink = sink
        self.autoRecordEnabled = UserDefaults.standard.bool(forKey: Self.autoRecordKey)
        super.init()
        reloadRecordings()
    }

    func fileURL(for item: CallRecordingItem) -> URL {
        recordingsDirectory.appendingPathComponent(item.fileName)
    }

    func startRecording(number: String?, direction: String, sessionID: String?) {
        guard !isRecording else { return }
        stopPlayback()
        lastError = nil
        let normalizedNumber = (number ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = direction == "in" ? "in" : "out"
        do {
            let meta = try sink.start(
                in: recordingsDirectory,
                number: normalizedNumber,
                direction: dir,
                sessionID: sessionID
            )
            isRecording = true
            activeNumber = normalizedNumber
            activeSessionID = sessionID
            recordingStartedAt = meta.startedAt
            elapsedSeconds = 0
            startElapsedTimer()
        } catch {
            lastError = "无法开始通话录音：\(error.localizedDescription)"
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        activeNumber = ""
        activeSessionID = nil
        recordingStartedAt = nil
        elapsedSeconds = 0
        elapsedTimer?.invalidate()
        elapsedTimer = nil

        sink.stop { [weak self] item in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let item {
                    self.recordings.removeAll { $0.id == item.id || $0.fileName == item.fileName }
                    self.recordings.insert(item, at: 0)
                    self.saveIndex()
                }
            }
        }
    }

    func stopRecordingSynchronously() {
        guard isRecording else { return }
        isRecording = false
        activeNumber = ""
        activeSessionID = nil
        recordingStartedAt = nil
        elapsedSeconds = 0
        elapsedTimer?.invalidate()
        elapsedTimer = nil

        if let item = sink.stopSynchronously() {
            recordings.removeAll { $0.id == item.id || $0.fileName == item.fileName }
            recordings.insert(item, at: 0)
            saveIndex()
        }
    }

    func reloadRecordings() {
        let fm = FileManager.default
        try? fm.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)

        var indexed: [String: CallRecordingItem] = [:]
        if let data = try? Data(contentsOf: indexURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let list = try? decoder.decode([CallRecordingItem].self, from: data) {
                for item in list {
                    indexed[item.fileName] = item
                }
            }
        }

        let audioExtensions: Set<String> = ["m4a", "wav", "caf", "mp3", "aiff"]
        let files = (try? fm.contentsOfDirectory(
            at: recordingsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var merged: [CallRecordingItem] = []
        for url in files where audioExtensions.contains(url.pathExtension.lowercased()) {
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            let fileSize = Int64(values?.fileSize ?? 0)
            if var existing = indexed[name] {
                if existing.fileSizeBytes != fileSize && fileSize > 0 {
                    existing = CallRecordingItem(
                        id: existing.id,
                        fileName: existing.fileName,
                        number: existing.number,
                        direction: existing.direction,
                        sessionID: existing.sessionID,
                        startedAt: existing.startedAt,
                        endedAt: existing.endedAt,
                        durationSeconds: existing.durationSeconds,
                        fileSizeBytes: fileSize
                    )
                }
                merged.append(existing)
            } else {
                let parsed = Self.fallbackItemFromFile(url: url, values: values)
                merged.append(parsed)
            }
        }

        merged.sort { $0.startedAt > $1.startedAt }
        recordings = merged
        saveIndex()
    }

    func deleteRecording(_ item: CallRecordingItem) {
        if playingRecordingID == item.id {
            stopPlayback()
        }
        let url = fileURL(for: item)
        try? FileManager.default.removeItem(at: url)
        recordings.removeAll { $0.id == item.id }
        saveIndex()
    }

    func revealInFinder(_ item: CallRecordingItem) {
        let url = fileURL(for: item)
        guard FileManager.default.fileExists(atPath: url.path) else {
            reloadRecordings()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openRecordingsFolder() {
        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(recordingsDirectory)
    }

    /// 匹配某条通话记录对应的录音文件（按时间窗口和号码匹配）。
    func recording(matching record: CallRecord) -> CallRecordingItem? {
        let recordDigits = Self.digitsOnly(record.callbackNumber ?? "")
        let windowStart = record.startedAt.addingTimeInterval(-20)
        let windowEnd = record.endedAt.addingTimeInterval(20)
        return recordings.first { item in
            let inTimeWindow = item.startedAt >= windowStart && item.startedAt <= windowEnd
            guard inTimeWindow else { return false }
            let itemDigits = Self.digitsOnly(item.number)
            if !recordDigits.isEmpty && !itemDigits.isEmpty {
                return itemDigits.hasSuffix(recordDigits) || recordDigits.hasSuffix(itemDigits)
            }
            return true
        }
    }

    // MARK: - 内置回放

    func togglePlayback(_ item: CallRecordingItem) {
        if playingRecordingID == item.id, let player = audioPlayer {
            if player.isPlaying {
                player.pause()
                isPlaying = false
                playbackTimer?.invalidate()
                playbackTimer = nil
            } else {
                player.play()
                isPlaying = true
                startPlaybackTimer()
            }
            return
        }

        stopPlayback()
        let url = fileURL(for: item)
        guard FileManager.default.fileExists(atPath: url.path) else {
            lastError = "录音文件不存在，已刷新列表。"
            reloadRecordings()
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            guard player.play() else {
                lastError = "无法播放该录音文件。"
                return
            }
            audioPlayer = player
            playingRecordingID = item.id
            isPlaying = true
            playbackCurrentTime = 0
            playbackDuration = max(player.duration, item.durationSeconds)
            lastError = nil
            startPlaybackTimer()
        } catch {
            lastError = "播放录音失败：\(error.localizedDescription)"
        }
    }

    func seekPlayback(to seconds: TimeInterval) {
        guard let player = audioPlayer else { return }
        let clamped = max(0, min(player.duration, seconds))
        player.currentTime = clamped
        playbackCurrentTime = clamped
    }

    func stopPlayback() {
        playbackTimer?.invalidate()
        playbackTimer = nil
        audioPlayer?.stop()
        audioPlayer = nil
        playingRecordingID = nil
        isPlaying = false
        playbackCurrentTime = 0
        playbackDuration = 0
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startedAt = self.recordingStartedAt else { return }
                self.elapsedSeconds = max(0, Date().timeIntervalSince(startedAt))
            }
        }
        timer.tolerance = 0.1
        elapsedTimer = timer
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.audioPlayer else { return }
                self.playbackCurrentTime = player.currentTime
                self.playbackDuration = max(player.duration, self.playbackDuration)
                if !player.isPlaying {
                    self.isPlaying = false
                }
            }
        }
        timer.tolerance = 0.05
        playbackTimer = timer
    }

    private func saveIndex() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(recordings) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private static func fallbackItemFromFile(url: URL, values: URLResourceValues?) -> CallRecordingItem {
        let name = url.lastPathComponent
        let stem = url.deletingPathExtension().lastPathComponent
        let parts = stem.split(separator: "_", maxSplits: 3).map(String.init)
        var direction = "out"
        var number = ""
        if parts.count >= 4, parts[0] == "call" {
            direction = parts[2] == "in" ? "in" : "out"
            number = parts[3] == "unknown" ? "" : parts[3].replacingOccurrences(of: "plus", with: "+")
        }
        let created = values?.creationDate ?? values?.contentModificationDate ?? Date()
        let modified = values?.contentModificationDate ?? created
        let size = Int64(values?.fileSize ?? 0)
        let duration: TimeInterval
        if let player = try? AVAudioPlayer(contentsOf: url) {
            duration = player.duration
        } else {
            duration = max(0, modified.timeIntervalSince(created))
        }
        return CallRecordingItem(
            id: name,
            fileName: name,
            number: number,
            direction: direction,
            sessionID: nil,
            startedAt: created,
            endedAt: modified,
            durationSeconds: duration,
            fileSizeBytes: size
        )
    }

    private static func digitsOnly(_ text: String) -> String {
        text.filter(\.isNumber)
    }
}

extension CallRecorderStore: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if self.audioPlayer === player {
                self.stopPlayback()
            }
        }
    }
}
