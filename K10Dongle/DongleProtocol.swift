import Foundation

/// 本体（dongle 系ファーム）との枠プロトコル。
///
/// 枠の外形は CPS と同じで、資料と既存クライアント
/// （kongo-tools/ble_step2_read720.py、watch_live.py）で裏が取れている。
///   AB CD + 長さ u16le（ペイロードのバイト数） + ペイロード
///   + CRC16-X25（ペイロード全体） u16le + DC BA
/// BLE 経由（ポート2）では XOR はかからない。有線 USB では XOR がかかる。
///
/// ペイロードの先頭は各種別とも共通で、種別 u16le + サイズ u16le
/// （サイズはペイロード全体から先頭4バイトを引いた値）。
enum DongleProtocol {
    /// 種別723: 取り込み制御（開始・停止・状態問い合わせ・設定変更・
    /// ドングルモード解除・周波数切り替え・モード切り替え）
    static let captureControlType: UInt16 = 723
    /// 種別728（0x2D8）: 本体から流れ続けるシンボル列の枠。
    /// 726（0x2D6）はフラッシュ読み取りの返事に使われている別の種別。
    static let streamType: UInt16 = 728
    /// 種別700: 接続開始時のハンドシェイク。本体側の実測記録
    /// （BLE-DIRECT-RELEASE-TEST-RESULT.md）で、Linux から
    /// 動作6が効いた回は接続→購読→種別700→種別723送信の
    /// 順だった。アプリも接続のたびに、開始手順の前に1回送る。
    static let handshakeType: UInt16 = 700
    /// 種別701: ハンドシェイクへの返事。
    static let handshakeResponseType: UInt16 = 701

    /// ペイロード先頭の種別（u16le）。2バイト未満なら nil。
    /// 受信した枠の振り分けに使う。
    static func payloadType(_ payload: Data) -> UInt16? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 2 else { return nil }
        return bytes.u16LE(at: 0)
    }

    // MARK: - CRC16-X25

    static func crc16X25(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = (crc >> 1) ^ 0x8408
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc & 0xFFFF
    }

    // MARK: - 枠の組み立て

    static func buildFrame(payload: Data) -> Data {
        var frame = Data([0xAB, 0xCD])
        frame.append(UInt8(payload.count & 0xFF))
        frame.append(UInt8((payload.count >> 8) & 0xFF))
        frame.append(payload)
        let crc = crc16X25(payload)
        frame.append(UInt8(crc & 0xFF))
        frame.append(UInt8((crc >> 8) & 0xFF))
        frame.append(contentsOf: [0xDC, 0xBA])
        return frame
    }

    // MARK: - 種別700（ハンドシェイク）

    /// ハンドシェイクのセッション番号。実測記録の値のまま
    /// （0x4B313050 を LE で置くと 50 30 31 4b になる）。
    static let handshakeSession: UInt32 = 0x4B313050

    /// 種別700の要求ペイロード（28バイト）。並びは実測記録
    /// のとおり：種別700＋サイズ4＋セッション番号 u32le＋
    /// UTC の Unix 時刻 u32le＋位置16バイト（全部0）。
    /// サイズ欄は、この種別では後ろに続く全体の長さでは
    /// なく4で固定（実測記録の並びをそのまま使う）。
    /// 時刻は検証で差し替えられるよう引数で受ける。
    static func handshakePayload(now: Date) -> Data {
        var payload = Data()
        payload.appendLE(handshakeType)
        payload.appendLE(UInt16(4))
        payload.appendLE(handshakeSession)
        payload.appendLE(UInt32(now.timeIntervalSince1970))
        payload.append(Data(count: 16))
        return payload
    }

    // MARK: - 種別720（メモリ読み取り）

    /// 種別720: RAM の読み取り。要求と応答の並びは既存
    /// クライアント（kongo-tools/ble_step2_read720.py、
    /// watch_live.py の read720）で裏が取れていて、BLE でも
    /// 通る（DONGLE-BLE-STEP2-RESULT.md。種別700なしでも
    /// 処理された）。
    static let readMemoryType: UInt16 = 720

    /// 現用レコードへのポインタが置かれているアドレス。
    /// キーパッド確定や動作7・動作9が対象にする「いま表示
    /// している側」のレコードは、このポインタが指す先にある
    /// （FREQ-CONTROL-RESULT.md、DONGLE-IMAGE17-RESULT.md）。
    static let currentRecordPointerAddress: UInt32 = 0x20000184

    /// 現用レコードの中で現在周波数（10Hz 単位の u32）が
    /// 置かれているオフセット。キーパッド確定と動作7は
    /// +0x40 と +0x4C の両方へ同じ値を書く
    /// （FREQ-CONTROL-RESULT.md）。
    static let recordFrequencyOffset: UInt32 = 0x40

    /// 種別720の要求ペイロード（16バイト）。並びは、種別＋
    /// サイズ12＋アドレス u32le＋長さ u16le＋0（u16le）＋
    /// セッション用の magic u32le。
    static func readMemoryPayload(address: UInt32, length: UInt16,
                                  magic: UInt32) -> Data {
        var payload = Data()
        payload.appendLE(readMemoryType)
        payload.appendLE(UInt16(12))
        payload.appendLE(address)
        payload.appendLE(length)
        payload.appendLE(UInt16(0))
        payload.appendLE(magic)
        return payload
    }

    /// 種別720の応答ペイロードを検証して、データ部分を
    /// 取り出す。応答の並びは、種別＋サイズ＋アドレス
    /// u32le（+4）＋長さ u32le（+8）＋データ（+12〜）。
    /// アドレスと長さが要求と一致しない応答は受け付けない
    /// （種別719への応答は種別欄が720で返るため、この照合で
    /// 弾く）。
    static func parseReadMemoryResponse(_ payload: Data,
                                        address: UInt32,
                                        length: Int) -> Data? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 12 + length,
              bytes.u16LE(at: 0) == readMemoryType,
              bytes.u32LE(at: 4) == address,
              bytes.u32LE(at: 8) == UInt32(length) else { return nil }
        return Data(bytes[12..<(12 + length)])
    }

    /// レコードの周波数欄（10Hz 単位）から Hz へ直す。
    /// 本体が同調できる範囲（BK4829 の範囲。ReceiverState の
    /// isReceivable と同じ）の外は、読み違いとして nil を返す。
    static func frequencyHz(fromUnits units: UInt32) -> Double? {
        let hz = Double(units) * 10
        guard (18_000_000...580_000_000).contains(hz)
            || (760_000_000...1_160_000_000).contains(hz) else {
            return nil
        }
        return hz
    }

    // MARK: - 種別723（取り込み制御）

    /// 723 の要求ペイロード。動作バイトは watch_live.py の cap723 と
    /// 本体側の確定仕様（DONGLE-IMAGE11-RESULT.md）で確認済み。
    /// - 0: 停止
    /// - 1: 開始
    /// - 5: 設定変更（下の captureSettingsPayload を使う）
    /// - 6: ドングルモード解除（BLE＝ポート2からのときだけ有効）
    /// - 7: 周波数切り替え（下の captureTunePayload を使う）
    /// - 8: モード切り替え（下の captureModePayload を使う）
    /// - 0xFF: 状態問い合わせ（ポート2から送ると生存の合図＝武装も兼ねる）
    static func captureControlPayload(action: UInt8) -> Data {
        var payload = Data()
        payload.appendLE(captureControlType)
        payload.appendLE(UInt16(4))
        payload.append(contentsOf: [action, 0, 0, 0])
        return payload
    }

    /// 723 の動作5（設定変更）の要求ペイロード。
    /// 並びは確定仕様のとおり、動作バイトの後に
    /// +5 送信間隔 u16le（10ms 単位、1〜200）、+7 ペイロード最大 u8
    /// （偶数、8〜112）。ポート2から送ると、値の変更に加えて
    /// 生存の合図（武装）も兼ねる。
    static func captureSettingsPayload(intervalTicks: UInt16, maxPayloadBytes: UInt8) -> Data {
        var payload = Data()
        payload.appendLE(captureControlType)
        payload.appendLE(UInt16(4))
        payload.append(5)
        payload.appendLE(intervalTicks)
        payload.append(maxPayloadBytes)
        return payload
    }

    /// 723 の動作7（周波数切り替え）の要求ペイロード。
    /// 並びは本体側の確定仕様（dongle14）のとおり、フレームの
    /// +4 が動作番号（7）、+5〜+8 が周波数の u32le（10Hz 単位）。
    /// 側の指定は無く、本体の現用レコード（いま表示している側）
    /// が対象で、バンドは本体側が周波数から決める。フラッシュ
    /// への保存はされない（電源を入れ直すと保存済みの周波数に
    /// 戻る）。BandOf で判定できない周波数は本体が無視する。
    static func captureTunePayload(frequencyHz: Double) -> Data {
        var payload = Data()
        payload.appendLE(captureControlType)
        payload.appendLE(UInt16(5))
        payload.append(7)
        payload.appendLE(UInt32((frequencyHz / 10).rounded()))
        return payload
    }

    /// 723 の動作8（モード切り替え）の要求ペイロード。
    /// 並びは本体側の確定仕様（DONGLE-IMAGE13-RESULT.md）のとおり、
    /// フレームの +4 が動作番号、+5 が引き数。引き数は
    /// 0 = T61、1 = T98 で、2以上は本体が無視する。
    /// 本体は動作8を受けるとデコーダを再初期化してからモードを
    /// 設定する。既定は T61 で、取り込み開始（動作1）のたびに
    /// T61 へ戻るため、T98 で流すときは開始の後に送る。
    static func captureModePayload(modeArgument: UInt8) -> Data {
        var payload = Data()
        payload.appendLE(captureControlType)
        payload.appendLE(UInt16(4))
        payload.append(contentsOf: [8, modeArgument, 0, 0])
        return payload
    }

    /// 723 の応答ペイロードからフラグを取り出す。
    /// 応答の並びは +0 種別 u16、+4 フラグ u32（watch_live.py の cap723 で確認済み）。
    /// フラグ 0 は停止中、0 以外は取り込み中。
    static func captureControlFlag(from payload: Data) -> UInt32? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 8, bytes.u16LE(at: 0) == captureControlType else { return nil }
        return bytes.u32LE(at: 4)
    }

    // MARK: - 種別 728（シンボル列の枠）のパース
    //
    // 並びは本体側の確定仕様（DONGLE-IMAGE11-RESULT.md）のとおり。
    // dongle19 で、+3 と +7 に別の値が入るようになった（下記）。
    //
    //   +0  種別 u16le = 728
    //   +2  サイズ（下位バイトのみ使う。ペイロード全体 - 4）
    //   +3  本体が最後に受け取った種別723の動作番号
    //       （dongle19 から。ポート2＝BLE から来たものだけが
    //       記録される。dongle17 ではサイズの上位バイトで、
    //       サイズが 256 未満のため常に 0）
    //   +4  通し番号 u16le
    //   +6  ペイロード長（下位バイトのみ使う。シンボルデータ
    //       のバイト数）
    //   +7  方式ビット（bit0: 1 = T98、0 = T61。dongle19 から。
    //       dongle17 ではペイロード長の上位バイトで、長さが
    //       256 未満のため常に 0、つまり T61 になる）
    //   +8  シンボル通算位置 u32le（この枠の最後のシンボルまでの、
    //       本体がリングへ書いたシンボル総数の累計）
    //   +12 落としたシンボル数の累計 u32le（リングで上書きされて
    //       送れなかった分）
    //   +16 シンボルデータ（1バイトに2シンボル、下位ニブルが先。
    //       この枠のシンボル数はペイロード長×2）
    //
    // サイズとペイロード長は下位バイトだけで読む。ペイロード
    // 長は設定の上限でも 112 バイト、枠全体でも 128 バイト
    // 未満で、どちらも 256 未満に収まるため、dongle17 の枠を
    // 下位バイトだけで読んでも従来の読みと一致する。上位
    // バイトまで使うと、dongle19 では動作番号や方式ビットが
    // 混ざって大きな値に化ける。
    //
    // シンボルの詰め方は watch_live.py の unpack_symbols で確認済み。
    // 1シンボルは4ビットで、下位2ビットが dibit、上位2ビットが信頼度。

    /// 種別728のペイロードを解釈した結果。
    struct StreamFrame {
        /// 枠の通し番号（16ビット。65535 の次は 0 に戻る）
        let sequence: UInt16
        /// シンボルデータのバイト数（枠内のペイロード長フィールド）
        let payloadLength: UInt16
        /// この枠の最後のシンボルまでの通算位置（累計）
        let symbolEndPosition: UInt32
        /// 本体側で落としたシンボル数の累計
        let droppedTotal: UInt32
        /// 本体が最後に受け取った種別723の動作番号（+3）。
        /// dongle19 から入る。dongle17 では常に 0。
        /// 「本体が最後に受けた命令」の手がかりとして記録に
        /// 残すだけで、状態の判定には使わない。
        let lastAction: UInt8
        /// 方式ビット（+7 の bit0）。true = T98、false = T61。
        /// dongle19 から入る。dongle17 では常に false。
        /// 記録と参考表示にとどめ、画面の状態を決める用途
        /// には使わない。
        let modeIsT98: Bool
        /// 展開したシンボル列
        let symbols: [(dibit: UInt8, confidence: UInt8)]

        var symbolCount: Int { symbols.count }

        /// frames.jsonl 用の硬いビット列。シンボルごとに dibit の
        /// 下位ビット、上位ビットの順で並べる。
        var bits: [UInt8] {
            symbols.flatMap { [$0.dibit & 1, ($0.dibit >> 1) & 1] }
        }

        /// frames.jsonl 用の信頼度。信頼度 0〜3 を 0〜255 へ線形に広げる（×85）。
        var soft: [UInt8] {
            symbols.map { $0.confidence &* 85 }
        }
    }

    static func parseStreamFrame(payload: Data) -> StreamFrame? {
        let bytes = [UInt8](payload)
        guard bytes.count >= 16, bytes.u16LE(at: 0) == streamType else { return nil }
        // ペイロード長は下位バイト（+6）だけを使う。+7 は
        // 方式ビット（dongle19）で、上位バイトまで読むと
        // 256 大きく化ける。
        let declaredLength = Int(bytes[6])
        let available = bytes.count - 16
        let dataLength = min(declaredLength, available)
        var symbols: [(dibit: UInt8, confidence: UInt8)] = []
        symbols.reserveCapacity(dataLength * 2)
        for byte in bytes[16..<(16 + dataLength)] {
            symbols.append(unpackSymbol(nibble: byte & 0x0F))
            symbols.append(unpackSymbol(nibble: byte >> 4))
        }
        return StreamFrame(
            sequence: bytes.u16LE(at: 4),
            payloadLength: UInt16(bytes[6]),
            symbolEndPosition: bytes.u32LE(at: 8),
            droppedTotal: bytes.u32LE(at: 12),
            lastAction: bytes[3],
            modeIsT98: bytes[7] & 1 != 0,
            symbols: symbols)
    }

    private static func unpackSymbol(nibble: UInt8) -> (dibit: UInt8, confidence: UInt8) {
        (dibit: nibble & 0x03, confidence: (nibble >> 2) & 0x03)
    }
}

/// 切り出した1枠分。
struct DeframedFrame {
    let payload: Data
    /// 枠に書かれていた CRC の値
    let crcField: UInt16
    /// CRC が受理できるかどうか。X25 が一致した場合に加え、CRC 欄が
    /// 0xFFFF の場合も受理する（既存クライアント watch_live.py /
    /// ble_step2_read720.py がどちらも採っている慣行に合わせた）。
    let crcValid: Bool
    /// CRC 欄が 0xFFFF だったかどうか
    let crcFieldWasFFFF: Bool
}

/// 受信バイト列から枠を切り出す。
/// 通知の区切りは信用せず、バッファに溜めて AB CD と長さで切り直す。
final class DongleDeframer {
    /// これより大きい長さ欄は同期ずれとみなして読み飛ばす
    static let maxPayloadLength = 8192

    private var buffer: [UInt8] = []
    /// AB CD が見つかるまでに捨てたバイト数（同期ずれの目安）
    private(set) var discardedByteCount = 0

    func feed(_ data: Data) -> [DeframedFrame] {
        buffer.append(contentsOf: data)
        var frames: [DeframedFrame] = []
        while true {
            guard let start = indexOfHeader() else {
                // 末尾の1バイトは、次のチャンクと合わせて AB CD に
                // なる可能性があるので残す。
                if buffer.count > 1 {
                    discardedByteCount += buffer.count - 1
                    buffer.removeFirst(buffer.count - 1)
                }
                break
            }
            if start > 0 {
                discardedByteCount += start
                buffer.removeFirst(start)
            }
            guard buffer.count >= 4 else { break }
            let payloadLength = Int(buffer.u16LE(at: 2))
            guard payloadLength <= Self.maxPayloadLength else {
                // 偽の同期。先頭2バイトを捨てて探し直す。
                discardedByteCount += 2
                buffer.removeFirst(2)
                continue
            }
            let total = 4 + payloadLength + 2 + 2
            guard buffer.count >= total else { break }
            guard buffer[total - 2] == 0xDC, buffer[total - 1] == 0xBA else {
                discardedByteCount += 2
                buffer.removeFirst(2)
                continue
            }
            let payload = Data(Array(buffer[4..<(4 + payloadLength)]))
            let crcField = buffer.u16LE(at: 4 + payloadLength)
            let computed = DongleProtocol.crc16X25(payload)
            frames.append(DeframedFrame(
                payload: payload,
                crcField: crcField,
                crcValid: crcField == computed || crcField == 0xFFFF,
                crcFieldWasFFFF: crcField == 0xFFFF))
            buffer.removeFirst(total)
        }
        return frames
    }

    private func indexOfHeader() -> Int? {
        guard buffer.count >= 2 else { return nil }
        for i in 0...(buffer.count - 2) where buffer[i] == 0xAB && buffer[i + 1] == 0xCD {
            return i
        }
        return nil
    }
}

// MARK: - バイト列の読み書き補助

extension Array where Element == UInt8 {
    func u16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func u32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}

extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
