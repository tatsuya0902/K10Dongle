import Foundation

/// BLE のやり取りの診断記録（ble-log.jsonl）。
///
/// アプリが本体へ何を送り、何を受け取り、書き込みがどう
/// 終わったかを、時刻付きで Documents 配下の専用ファイルへ
/// 残す。アプリからの制御（種別720の読み取り、種別723の
/// 動作6・動作7）が届かない問題で、送信した枠の記録が
/// 無かったために外から確かめようがなかった反省から入れた。
/// 記録だけで、送信の経路・間隔・再送などの動作は変えない。
///
/// 1行1件の JSON（JSON Lines）で、次の種類を残す。
/// - tx: 送信した枠。種別、動作（種別723のとき）、バイト列
///   （16進）、書き込みの種類（応答あり／応答なし）、送った
///   経路（制御専用キュー／従来経路／合図）
/// - txResult: 応答あり書き込みの完了・エラー
///   （didWriteValueFor の結果。エラー内容を含む）
/// - controlRetry: 制御専用キューの送り直しと、上限に
///   達して諦めたこと
/// - txDropped: 応答なし書き込みのキューが上限を超えて
///   落とした件数
/// - rx: 受信した枠（種別、長さ、CRC の判定結果）。
///   制御系（700台・720・723 など）は全件残す
/// - rxStream: 流しの枠（種別728）の集計。件数が多いため、
///   1件ごとに残さず、たまった分をまとめて1行にする
///   （枠の件数、CRC 不一致の件数、本体側で落とした
///   シンボル数の累計の直近値、本体が最後に受け取った
///   種別723の動作番号と方式ビットの直近値。dongle19
///   から入る値で、dongle17 では動作番号 0・T61 になる）
/// - conn: 接続の節目（スキャン開始、発見、接続、購読
///   成立、切断、接続失敗）
///
/// ファイルには上限（行数）を設け、超えた分は古いものから
/// 消す。書き出しはセットモードの「確認」から共有シートで
/// 行う（ReceiverView）。
///
/// CoreBluetooth に依存しない形に切り出してあり、検証
/// ハーネス（ui-rebuild）でも同じコードをそのまま検証できる。
/// 実際の送信・受信への組み込みは BLEManager（送信と接続の
/// 節目）と StreamReceiver（受信）が担う。

/// 送信した経路の区別。
enum BLELogRoute: String {
    /// 制御専用キュー（応答あり・1件ずつ）
    case control
    /// 従来経路（接続確立までの送信＝種別700・720 など）
    case legacy
    /// 生存の合図（種別723の動作 0xFF）
    case keepalive
}

final class BLELogStore {
    /// ログファイルの行数の上限。超えた分は古いものから消す。
    static let defaultMaxLines = 4000
    /// 上限をどれだけ超えたら古い分を消すか（毎回消すと
    /// 書き込みが増えるため、まとめて消す）。
    static let defaultTrimBatch = 256
    /// 流しの枠（種別728）の集計を1行にまとめる間隔（枠数）。
    /// これだけたまるか、他の記録が入るか、明示的に流された
    /// ときに1行出す。
    static let streamFlushThreshold = 250

    /// 記録先のファイル。
    let fileURL: URL
    let maxLines: Int
    let trimBatch: Int

    /// アプリ全体で使う記録先。Documents/ble-log.jsonl。
    static let shared = BLELogStore(fileURL: BLELogStore.defaultFileURL)

    static var defaultFileURL: URL {
        let directory = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return directory.appendingPathComponent("ble-log.jsonl")
    }

    private let queue = DispatchQueue(label: "k10dongle.blelog")
    /// ファイルに書いた行数（起動時に既存ファイルから引き継ぐ）。
    private var lineCount = 0
    // 流しの枠の集計（まだ行にしていない分）
    private var streamFrames = 0
    private var streamCRCFailures = 0
    private var streamDroppedTotal: UInt32 = 0
    /// 流しの枠のヘッダー（+3）に入っていた、本体が最後に
    /// 受け取った種別723の動作番号の直近値。解釈できた枠
    /// が来るまでは nil。
    private var streamLastAction: UInt8?
    /// 流しの枠のヘッダー（+7 の bit0）の方式ビットの直近値
    /// （true = T98）。解釈できた枠が来るまでは nil。
    private var streamModeIsT98: Bool?

    init(fileURL: URL,
         maxLines: Int = BLELogStore.defaultMaxLines,
         trimBatch: Int = BLELogStore.defaultTrimBatch) {
        self.fileURL = fileURL
        self.maxLines = maxLines
        self.trimBatch = trimBatch
        if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
            lineCount = text.components(separatedBy: "\n")
                .filter { !$0.isEmpty }.count
        }
    }

    /// 現在の行数（検証用）。
    var currentLineCount: Int {
        queue.sync { lineCount }
    }

    // MARK: - 枠の解釈（記録用）

    /// 枠（AB CD ＋長さ＋ペイロード＋CRC＋DC BA）のペイロード
    /// 先頭の種別。短すぎる枠は nil。
    static func frameType(_ frame: Data) -> UInt16? {
        let bytes = [UInt8](frame)
        guard bytes.count >= 6 else { return nil }
        return UInt16(bytes[4]) | (UInt16(bytes[5]) << 8)
    }

    /// 種別723の動作バイト（ペイロードの +4 ＝ 枠の +8）。
    /// 種別723でない枠は nil。
    static func frameAction(_ frame: Data) -> UInt8? {
        let bytes = [UInt8](frame)
        guard frameType(frame) == 723, bytes.count >= 9 else { return nil }
        return bytes[8]
    }

    /// 従来経路（BLEManager.write）から出た枠の経路判定。
    /// 種別723の動作 0xFF は生存の合図、それ以外は従来経路。
    static func route(forFrame frame: Data) -> BLELogRoute {
        if frameType(frame) == 723, frameAction(frame) == 0xFF {
            return .keepalive
        }
        return .legacy
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 記録

    /// 送信した枠を残す。実際に peripheral へ書き込んだ時点で
    /// 呼ばれる（キューへ入れた時点ではない）。
    func recordSent(frame: Data, writeKind: BLEWriteKind,
                    route: BLELogRoute, now: Date = Date()) {
        queue.sync {
            flushStreamSummaryLocked(now: now)
            var fields: [String: Any] = [
                "event": "tx",
                "t": Self.epochMilliseconds(now),
                "hex": Self.hexString(frame),
                "write": writeKind == .withResponse
                    ? "withResponse" : "withoutResponse",
                "route": route.rawValue,
            ]
            if let type = Self.frameType(frame) {
                fields["type"] = Int(type)
            }
            if let action = Self.frameAction(frame) {
                fields["action"] = Int(action)
            }
            appendLineLocked(Self.jsonLine(fields))
        }
    }

    /// 応答あり書き込みの結果（didWriteValueFor の完了・
    /// エラー）を残す。対象の枠が分かっている場合はその
    /// バイト列も残す。
    func recordWriteResult(ok: Bool, error: String?,
                           frame: Data?, now: Date = Date()) {
        queue.sync {
            flushStreamSummaryLocked(now: now)
            var fields: [String: Any] = [
                "event": "txResult",
                "t": Self.epochMilliseconds(now),
                "ok": ok,
            ]
            if let error {
                fields["error"] = error
            }
            if let frame {
                fields["hex"] = Self.hexString(frame)
                if let type = Self.frameType(frame) {
                    fields["type"] = Int(type)
                }
                if let action = Self.frameAction(frame) {
                    fields["action"] = Int(action)
                }
            }
            appendLineLocked(Self.jsonLine(fields))
        }
    }

    /// 制御専用キューの送り直しを残す。gaveUp が true なら、
    /// 試行回数の上限に達してその枠を諦めたことを表す。
    /// reason は送り直しに至った理由（応答エラー／制限時間）。
    func recordControlRetry(frame: Data?, attempts: Int, gaveUp: Bool,
                            reason: String, now: Date = Date()) {
        queue.sync {
            flushStreamSummaryLocked(now: now)
            var fields: [String: Any] = [
                "event": "controlRetry",
                "t": Self.epochMilliseconds(now),
                "attempts": attempts,
                "gaveUp": gaveUp,
                "reason": reason,
            ]
            if let frame {
                fields["hex"] = Self.hexString(frame)
                if let type = Self.frameType(frame) {
                    fields["type"] = Int(type)
                }
                if let action = Self.frameAction(frame) {
                    fields["action"] = Int(action)
                }
            }
            appendLineLocked(Self.jsonLine(fields))
        }
    }

    /// 応答なし書き込みのキューが上限を超えて落とした件数を残す。
    func recordDroppedWrites(count: Int, now: Date = Date()) {
        guard count > 0 else { return }
        queue.sync {
            flushStreamSummaryLocked(now: now)
            appendLineLocked(Self.jsonLine([
                "event": "txDropped",
                "t": Self.epochMilliseconds(now),
                "count": count,
            ]))
        }
    }

    /// 受信した枠を残す（流しの種別728以外）。crc は
    /// "ok"（一致）／"ffff"（CRC 欄が 0xFFFF で受理）／
    /// "ng"（不一致）のいずれか。
    func recordReceived(type: UInt16?, payloadLength: Int,
                        crc: String, now: Date = Date()) {
        queue.sync {
            flushStreamSummaryLocked(now: now)
            var fields: [String: Any] = [
                "event": "rx",
                "t": Self.epochMilliseconds(now),
                "len": payloadLength,
                "crc": crc,
            ]
            if let type {
                fields["type"] = Int(type)
            }
            appendLineLocked(Self.jsonLine(fields))
        }
    }

    /// 流しの枠（種別728）を受けたことを集計へ足す。
    /// 1件ごとには残さず、たまった分を flushStreamSummary
    /// （または他の記録のついで）で1行にする。
    /// lastAction（本体が最後に受け取った種別723の動作番号）と
    /// modeIsT98（方式ビット）は、解釈できた枠のときだけ
    /// 渡される。集計の行には直近値を入れる。
    func noteStreamFrame(crcValid: Bool, droppedTotal: UInt32?,
                         lastAction: UInt8? = nil,
                         modeIsT98: Bool? = nil,
                         now: Date = Date()) {
        queue.sync {
            if crcValid {
                streamFrames += 1
            } else {
                streamCRCFailures += 1
            }
            if let droppedTotal {
                streamDroppedTotal = droppedTotal
            }
            if let lastAction {
                streamLastAction = lastAction
            }
            if let modeIsT98 {
                streamModeIsT98 = modeIsT98
            }
            if streamFrames + streamCRCFailures
                >= Self.streamFlushThreshold {
                flushStreamSummaryLocked(now: now)
            }
        }
    }

    /// 流しの枠の集計を、たまっている分があれば1行にして出す。
    /// 切断時と書き出しの前に呼ばれる。
    func flushStreamSummary(now: Date = Date()) {
        queue.sync {
            flushStreamSummaryLocked(now: now)
        }
    }

    /// 接続の節目を残す。stage は scanStart／scanStop／
    /// discovered／connecting／connected／subscribed／
    /// disconnected／connectFailed／restore／
    /// watchdogTimeout／centralState／disconnectRequested／
    /// reselect のいずれか。
    func recordConnection(stage: String, detail: String? = nil,
                          error: String? = nil, now: Date = Date()) {
        queue.sync {
            if stage == "disconnected" {
                flushStreamSummaryLocked(now: now)
            }
            var fields: [String: Any] = [
                "event": "conn",
                "t": Self.epochMilliseconds(now),
                "stage": stage,
            ]
            if let detail {
                fields["detail"] = detail
            }
            if let error {
                fields["error"] = error
            }
            appendLineLocked(Self.jsonLine(fields))
        }
    }

    // MARK: - 内部

    private func flushStreamSummaryLocked(now: Date) {
        guard streamFrames > 0 || streamCRCFailures > 0 else { return }
        var fields: [String: Any] = [
            "event": "rxStream",
            "t": Self.epochMilliseconds(now),
            "frames": streamFrames,
            "crcNg": streamCRCFailures,
            "droppedTotal": Int(streamDroppedTotal),
        ]
        if let streamLastAction {
            fields["lastAction"] = Int(streamLastAction)
        }
        if let streamModeIsT98 {
            fields["mode"] = streamModeIsT98 ? "t98" : "t61"
        }
        appendLineLocked(Self.jsonLine(fields))
        streamFrames = 0
        streamCRCFailures = 0
    }

    private func appendLineLocked(_ line: String) {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            _ = try? handle.seekToEnd()
            if let data = (line + "\n").data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
            try? handle.close()
        } else if let data = (line + "\n").data(using: .utf8) {
            try? data.write(to: fileURL)
        } else {
            return
        }
        lineCount += 1
        trimIfNeededLocked()
    }

    /// 上限＋まとめて消す分を超えたら、古いものから消して
    /// 上限の行数に戻す。
    private func trimIfNeededLocked() {
        guard lineCount > maxLines + trimBatch else { return }
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8)
        else { return }
        let lines = text.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
        let kept = Self.trimmed(lines, maxLines: maxLines)
        let body = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
        try? body.write(to: fileURL, atomically: true, encoding: .utf8)
        lineCount = kept.count
    }

    /// 上限を超えた分を古いものから落とす（純粋な計算。
    /// 検証ハーネスから直接確かめる）。
    static func trimmed(_ lines: [String], maxLines: Int) -> [String] {
        guard lines.count > maxLines else { return lines }
        return Array(lines.suffix(maxLines))
    }

    static func epochMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func jsonLine(_ fields: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
                withJSONObject: fields, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
