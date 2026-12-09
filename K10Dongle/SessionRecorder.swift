import Foundation

/// 受信した生データをセッション単位で Documents へ保存する。
///
/// 保存形式（詳しい仕様は README）:
/// - meta.json         : セッションの開始時刻、方式名、周波数、形式バージョン
/// - stream.bin        : 輸送層の生バイト列そのまま（notify で届いた順に連結）
/// - chunks.jsonl      : notify チャンクごとの時刻・長さ・RSSI
/// - frames.jsonl      : フレーム単位の記録（シンボル列を展開したもの）
/// - stream_frames.jsonl: シンボル列の枠ごとの記録（通し番号・通算位置・CRC）
/// - control_frames.jsonl: シンボル列以外の枠の記録（種別723の応答など）
/// - symbols.jsonl     : シンボル列の詳細記録（枠ごとの通算位置・落とした
///   累計・dibit・信頼度）。方式が要る場合だけ書く（T98 の書き出し用）
/// - summary.json      : 停止時に書く欠け集計（streamSummaryProvider が返す）
///
/// 生バイト列は意味づけせずそのまま残す。枠の切り分けと集計は
/// StreamReceiver が担い、ここはその結果の書き出しだけを行う。
///
/// 保存の種別（recordKind）は meta.json と summary.json に残す。
/// "manual" は使う人が保存開始を押したもの、"signal" は信号
/// トリガー保存で自動で始まったもの。
///
/// データが何も書かれないまま停止したセッション（枠 0 件・
/// 輸送層のバイト列 0 バイト）は、フォルダごと削除して残さない。
final class SessionRecorder: ObservableObject {
    static let formatVersion = 1

    @Published private(set) var isRecording = false
    @Published private(set) var currentSessionName: String?
    @Published private(set) var recordedByteCount: Int = 0

    /// このセッションの保存の種別（"manual" / "signal"）。
    private(set) var currentRecordKind = "manual"

    /// このセッションで symbols.jsonl（シンボル列の詳細記録）を書くかどうか。
    /// start で決まり、StreamReceiver が参照する。
    private(set) var wantsSymbolDetail = false

    /// 停止時に欠け集計を受け取る先。ContentView が StreamReceiver へつなぐ。
    /// nil を返した場合は summary.json を書かない。
    var streamSummaryProvider: (() -> [String: Any]?)?

    private var sessionDirectory: URL?
    /// このセッションに書き込んだ枠の数（種別 728 の枠と、それ以外の
    /// 枠の合計）。停止時に、データが何も書かれなかったセッションを
    /// 見分けるために数える。
    private var writtenFrameCount = 0
    private var streamHandle: FileHandle?
    private var chunksHandle: FileHandle?
    private var framesHandle: FileHandle?
    private var streamFramesHandle: FileHandle?
    private var controlFramesHandle: FileHandle?
    private var symbolsHandle: FileHandle?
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

    func start(modeName: String?, frequencyHz: Double,
               modeId: String? = nil, symbolRateHz: Int? = nil,
               recordSymbolDetail: Bool = false,
               recordKind: String = "manual") throws {
        guard !isRecording else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let baseName = formatter.string(from: Date())
        // 信号トリガー保存では、短い間隔でセッションが続けてできる
        // ことがある。同名のフォルダが既にある場合は、末尾に番号を
        // 付けて別のセッションとして分ける（混ざらないように）。
        var name = baseName
        var suffix = 2
        while FileManager.default.fileExists(
            atPath: Self.sessionsRoot.appendingPathComponent(name).path) {
            name = "\(baseName)-\(suffix)"
            suffix += 1
        }
        let dir = Self.sessionsRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 方式の識別子とシンボルレートも残し、後からセッションの
        // 方式を取り違えないようにする（T61 と T98 の区別など）。
        var meta: [String: Any] = [
            "formatVersion": Self.formatVersion,
            "startedAt": ISO8601DateFormatter().string(from: Date()),
            "modeName": modeName ?? "",
            "frequencyHz": frequencyHz,
            "recordKind": recordKind,
        ]
        if let modeId { meta["modeId"] = modeId }
        if let symbolRateHz { meta["symbolRateHz"] = symbolRateHz }
        let metaData = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try metaData.write(to: dir.appendingPathComponent("meta.json"))

        for file in ["stream.bin", "chunks.jsonl", "frames.jsonl", "stream_frames.jsonl",
                     "control_frames.jsonl"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(file).path, contents: nil)
        }
        streamHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("stream.bin"))
        chunksHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("chunks.jsonl"))
        framesHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("frames.jsonl"))
        streamFramesHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("stream_frames.jsonl"))
        controlFramesHandle = try FileHandle(forWritingTo: dir.appendingPathComponent("control_frames.jsonl"))
        if recordSymbolDetail {
            let url = dir.appendingPathComponent("symbols.jsonl")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            symbolsHandle = try FileHandle(forWritingTo: url)
        }
        wantsSymbolDetail = recordSymbolDetail

        sessionDirectory = dir
        startedAt = Date()
        recordedByteCount = 0
        writtenFrameCount = 0
        currentSessionName = name
        currentRecordKind = recordKind
        isRecording = true
    }

    func stop() {
        guard isRecording else { return }
        let closingDirectory = sessionDirectory
        // 枠も輸送層のバイト列も何も書かれなかったセッション
        // （meta.json だけの空のもの）は、閉じるときに残さない。
        let wroteNothing = writtenFrameCount == 0 && recordedByteCount == 0
        // 欠け集計は、フォルダを閉じる前に summary.json として残す。
        // 保存の種別も集計側に混ぜておく。
        if let provider = streamSummaryProvider, var summary = provider(),
           let dir = sessionDirectory {
            summary["recordKind"] = currentRecordKind
            if let data = try? JSONSerialization.data(
                withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: dir.appendingPathComponent("summary.json"))
            }
        }
        for handle in [streamHandle, chunksHandle, framesHandle, streamFramesHandle,
                       controlFramesHandle, symbolsHandle] {
            try? handle?.close()
        }
        streamHandle = nil
        chunksHandle = nil
        framesHandle = nil
        streamFramesHandle = nil
        controlFramesHandle = nil
        symbolsHandle = nil
        wantsSymbolDetail = false
        sessionDirectory = nil
        startedAt = nil
        currentSessionName = nil
        currentRecordKind = "manual"
        isRecording = false
        if wroteNothing, let closingDirectory {
            try? FileManager.default.removeItem(at: closingDirectory)
        }
    }

    // MARK: - 追記
    //
    // 追記メソッドの at は、そのデータが届いた時刻。省略時は今の
    // 時刻。信号トリガー保存では、セッション開始前に届いていた分を
    // 後から書き込むため、届いた時刻を渡して tMs の並びを保つ。

    /// 輸送層の生バイト列をそのまま追記する。BLE の notify から呼ぶ。
    func appendTransportData(_ data: Data, rssi: Int?, at date: Date = Date()) {
        guard isRecording, let streamHandle, let chunksHandle, let startedAt else { return }
        streamHandle.write(data)
        recordedByteCount += data.count
        let line: [String: Any] = [
            "tMs": Int(date.timeIntervalSince(startedAt) * 1000),
            "len": data.count,
            "rssi": (rssi.map { $0 as Any } ?? NSNull()),
        ]
        writeJSONLine(line, to: chunksHandle)
    }

    /// フレーム単位の記録（後段の復号・再解析用）。
    /// - bits: 硬いビット列（0/1 の並び）
    /// - soft: シンボルごとの信頼度（0〜255、大きいほど確からしい）
    func appendFrame(bits: [UInt8], soft: [UInt8], rssi: Int?, at date: Date = Date()) {
        guard isRecording, let framesHandle, let startedAt else { return }
        let line: [String: Any] = [
            "tMs": Int(date.timeIntervalSince(startedAt) * 1000),
            "bits": bits.map { String($0) }.joined(),
            "soft": soft.map { Int($0) },
            "rssi": (rssi.map { $0 as Any } ?? NSNull()),
        ]
        writeJSONLine(line, to: framesHandle)
    }

    /// シンボル列の枠（種別 728）ごとの記録。StreamReceiver が呼ぶ。
    /// CRC 不一致で捨てた枠は、crc = "ng" で、通し番号などを nil にして残す。
    /// - crc: "ok"（X25 一致）／"ffff"（CRC 欄が 0xFFFF で受理）／"ng"（不一致）
    /// - endPosition: シンボル通算位置（その枠の最後のシンボルまでの累計）
    /// - lastAction: 本体が最後に受け取った種別723の動作番号
    ///   （枠の +3。dongle19 から。dongle17 では 0）
    /// - mode: 方式ビット（枠の +7 の bit0）の読み。"t98"／"t61"。
    ///   記録と参考用で、状態の判定には使わない
    func appendStreamFrame(seq: UInt16?, endPosition: UInt32?, droppedTotal: UInt32?,
                           symbolCount: Int?, crc: String, payloadLength: Int,
                           rssi: Int?, lastAction: UInt8? = nil,
                           modeIsT98: Bool? = nil, at date: Date = Date()) {
        guard isRecording, let streamFramesHandle, let startedAt else { return }
        writtenFrameCount += 1
        var line: [String: Any] = [
            "tMs": Int(date.timeIntervalSince(startedAt) * 1000),
            "crc": crc,
            "payloadLen": payloadLength,
            "rssi": (rssi.map { $0 as Any } ?? NSNull()),
        ]
        if let seq { line["seq"] = Int(seq) }
        if let endPosition { line["pos"] = Int(endPosition) }
        if let droppedTotal { line["dropped"] = Int(droppedTotal) }
        if let symbolCount { line["symbols"] = symbolCount }
        if let lastAction { line["lastAction"] = Int(lastAction) }
        if let modeIsT98 { line["mode"] = modeIsT98 ? "t98" : "t61" }
        writeJSONLine(line, to: streamFramesHandle)
    }

    /// シンボル列の詳細記録（symbols.jsonl）。StreamReceiver が、
    /// 方式が要るセッション（wantsSymbolDetail）でのみ呼ぶ。
    /// 枠ごとの通算位置と落とした累計を一緒に残すので、後から
    /// 欠けの位置を含めて連続したシンボル列を復元できる。
    /// dibit と信頼度は生の値のまま（意味づけはここではしない）。
    func appendSymbols(seq: UInt16, endPosition: UInt32, droppedTotal: UInt32,
                       symbols: [(dibit: UInt8, confidence: UInt8)],
                       at date: Date = Date()) {
        guard isRecording, let symbolsHandle, let startedAt else { return }
        let line: [String: Any] = [
            "tMs": Int(date.timeIntervalSince(startedAt) * 1000),
            "seq": Int(seq),
            "pos": Int(endPosition),
            "dropped": Int(droppedTotal),
            "dibits": symbols.map { Int($0.dibit) },
            "conf": symbols.map { Int($0.confidence) },
        ]
        writeJSONLine(line, to: symbolsHandle)
    }

    /// シンボル列（種別 728）以外の枠の記録。StreamReceiver が呼ぶ。
    /// 種別723の応答は flag（+4 の u32。0 = 停止中、0以外 = 取り込み中）も
    /// 残す。それ以外の種別は種別だけを残す。
    /// - crc: "ok"（X25 一致）／"ffff"（CRC 欄が 0xFFFF で受理）／"ng"（不一致）
    func appendControlFrame(type: UInt16, flag: UInt32?, crc: String,
                            payloadLength: Int, rssi: Int?,
                            at date: Date = Date()) {
        guard isRecording, let controlFramesHandle, let startedAt else { return }
        writtenFrameCount += 1
        var line: [String: Any] = [
            "tMs": Int(date.timeIntervalSince(startedAt) * 1000),
            "type": Int(type),
            "crc": crc,
            "payloadLen": payloadLength,
            "rssi": (rssi.map { $0 as Any } ?? NSNull()),
        ]
        if let flag { line["flag"] = Int(flag) }
        writeJSONLine(line, to: controlFramesHandle)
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
    /// 方式の識別子（meta.json に無い古いセッションでは空）
    let modeId: String
    /// シンボルレート（meta.json に無ければ nil）
    let symbolRateHz: Int?
    /// symbols.jsonl（シンボル列の詳細記録）があるかどうか
    let hasSymbols: Bool
    /// 保存の種別（"manual" / "signal"。meta.json に無い古い
    /// セッションでは空）
    let recordKind: String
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
                var modeId = ""
                var symbolRateHz: Int?
                var recordKind = ""
                if let files = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                    for file in files {
                        total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    }
                }
                if let metaData = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
                   let meta = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] {
                    modeName = meta["modeName"] as? String ?? ""
                    modeId = meta["modeId"] as? String ?? ""
                    symbolRateHz = meta["symbolRateHz"] as? Int
                    recordKind = meta["recordKind"] as? String ?? ""
                }
                let hasSymbols = FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent("symbols.jsonl").path)
                return SessionInfo(
                    id: dir.lastPathComponent,
                    startedAtText: dir.lastPathComponent,
                    modeName: modeName,
                    modeId: modeId,
                    symbolRateHz: symbolRateHz,
                    hasSymbols: hasSymbols,
                    recordKind: recordKind,
                    totalBytes: total)
            }
    }

    /// セッションのフォルダ。
    static func directoryURL(for sessionId: String) -> URL {
        SessionRecorder.sessionsRoot.appendingPathComponent(sessionId, isDirectory: true)
    }

    /// セッションをフォルダごと削除する。消せたら true。
    /// 呼び出し側で、録っている最中のセッションは対象にしないこと。
    @discardableResult
    static func delete(sessionId: String) -> Bool {
        let dir = SessionRecorder.sessionsRoot.appendingPathComponent(sessionId, isDirectory: true)
        do {
            try FileManager.default.removeItem(at: dir)
            return true
        } catch {
            return false
        }
    }

    /// 書き出し用に、セッション内のファイルの一覧（名前順）を返す。
    static func fileURLs(for sessionId: String) -> [URL] {
        let dir = SessionRecorder.sessionsRoot.appendingPathComponent(sessionId, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        return files
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
