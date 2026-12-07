import Foundation

/// 受信した生データをセッション単位で Documents へ保存する。
///
/// 保存形式（詳しい仕様は README）:
/// - meta.json    : セッションの開始時刻、方式名、周波数、形式バージョン
/// - stream.bin   : 輸送層の生バイト列そのまま（notify で届いた順に連結）
/// - chunks.jsonl : notify チャンクごとの時刻・長さ・RSSI
/// - frames.jsonl : フレーム単位の記録（後段用に予約。appendFrame で書く）
///
/// バイト列の意味づけはここでは行わない。届いたものを落とさず残すのが役目。
final class SessionRecorder: ObservableObject {
    static let formatVersion = 1

    @Published private(set) var isRecording = false
    @Published private(set) var currentSessionName: String?
    @Published private(set) var recordedByteCount: Int = 0

    private var sessionDirectory: URL?
    private var streamHandle: FileHandle?
    private var chunksHandle: FileHandle?
    private var framesHandle: FileHandle?
    private var startedAt: Date?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    static var sessionsRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Sessions", isDirectory: true)
    }

    // MARK: - 開始 / 停止

    func start(modeName: String?, frequencyHz: Double) throws {
        guard !isRecording else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = formatter.string(from: Date())
        let dir = Self.sessionsRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let meta: [String: Any] = [
            "formatVersion": Self.formatVersion,
            "startedAt": ISO8601DateFormatter().string(from: Date()),
            "modeName": modeName ?? "",
            "frequencyHz": frequencyHz,
        ]
        let metaData = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try metaData.write(to: dir.appendingPathComponent("meta.json"))

        for file in ["stream.bin", "chunks.jsonl", "frames.jsonl"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(file).path, contents: nil)
        }
        streamHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("stream.bin"))
        chunksHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("chunks.jsonl"))
        framesHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("frames.jsonl"))

        sessionDirectory = dir
        startedAt = Date()
        recordedByteCount = 0
        currentSessionName = name
        isRecording = true
    }

    func stop() {
        guard isRecording else { return }
        for handle in [streamHandle, chunksHandle, framesHandle] {
            try? handle?.close()
        }
        streamHandle = nil
        chunksHandle = nil
        framesHandle = nil
        sessionDirectory = nil
        startedAt = nil
        currentSessionName = nil
        isRecording = false
    }

    // MARK: - 追記

    /// 輸送層の生バイト列をそのまま追記する。BLE の notify から呼ぶ。
    func appendTransportData(_ data: Data, rssi: Int?) {
        guard isRecording, let streamHandle, let chunksHandle, let startedAt else { return }
        streamHandle.write(data)
        recordedByteCount += data.count
        let line: [String: Any] = [
            "tMs": Int(Date().timeIntervalSince(startedAt) * 1000),
            "len": data.count,
            "rssi": (rssi.map { $0 as Any } ?? NSNull()),
        ]
        writeJSONLine(line, to: chunksHandle)
    }

    /// フレーム単位の記録（後段の復号・再解析用に予約した API）。
    /// - bits: 硬いビット列（0/1 の並び）
    /// - soft: シンボルごとの信頼度（0〜255、大きいほど確からしい想定。換算は後段で決める）
    func appendFrame(bits: [UInt8], soft: [UInt8], rssi: Int?) {
        guard isRecording, let framesHandle, let startedAt else { return }
        let line: [String: Any] = [
            "tMs": Int(Date().timeIntervalSince(startedAt) * 1000),
            "bits": bits.map { String($0) }.joined(),
            "soft": soft.map { Int($0) },
            "rssi": (rssi.map { $0 as Any } ?? NSNull()),
        ]
        writeJSONLine(line, to: framesHandle)
    }

    private func writeJSONLine(_ object: [String: Any], to handle: FileHandle) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        handle.write(data)
        handle.write(Data([0x0A]))
    }
}

/// 保存済みセッションの一覧表示用。
struct SessionInfo: Identifiable {
    let id: String          // フォルダ名
    let startedAtText: String
    let modeName: String
    let totalBytes: Int

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
    }
}

enum SessionStore {
    static func list() -> [SessionInfo] {
        let root = SessionRecorder.sessionsRoot
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil) else { return [] }
        return folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { dir in
                var total = 0
                var modeName = ""
                if let files = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                    for file in files {
                        total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    }
                }
                if let metaData = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
                   let meta = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] {
                    modeName = meta["modeName"] as? String ?? ""
                }
                return SessionInfo(
                    id: dir.lastPathComponent,
                    startedAtText: dir.lastPathComponent,
                    modeName: modeName,
                    totalBytes: total)
            }
    }
}
