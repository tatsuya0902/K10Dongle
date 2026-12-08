import Foundation

/// 信号トリガー保存のための同期語の見張り。
///
/// 方式ごとの同期語パターンと許容不一致数は、方式データ
/// （ParameterPack）から組み立てる。このファイルに方式の値は
/// 入れていない。検出の考え方は、保存済みセッションに対する
/// 既存の検出（T61Decoder.findFramesB、T98Protocol.findFrames）と
/// 揃えてある（パターンとの不一致が許容数以内なら一致とする）。
/// 違うのは、こちらは届くそばから列を流して見張る点だけ。
enum SignalTrigger {
    /// 見張る同期語1件分。
    struct Pattern {
        var dibits: [UInt8]
        var maxMismatch: Int
    }

    /// セッション開始時に StreamReceiver が必要とする情報一式。
    /// ContentView が現在の方式データと周波数から組み立てて渡す。
    struct SessionInfo {
        var modeName: String?
        var frequencyHz: Double
        var modeId: String?
        var symbolRateHz: Int?
        var recordSymbolDetail: Bool
        var patterns: [Pattern]
    }

    /// 方式データから、指定したモードの見張り対象のパターンを
    /// 組み立てる。見張るのは選択中のモードの節だけ（両方の節が
    /// あるパックで、他方の同期語に反応してセッションを始めない
    /// ため）。
    /// - T61: 同期語B（と、あれば同期語A）。許容不一致数は
    ///   節の syncMaxMismatch
    /// - T98: 節の同期語。許容不一致数は節の syncMaxMismatch
    /// - 選択したモードの節が無い場合: パック先頭の syncPattern を
    ///   完全一致で見張る（どちらの節も無いパック向けの従来動作）
    /// 対象が組み立てられない（パターンが空）場合は空配列を返す。
    static func patterns(from pack: ParameterPack, mode: StreamMode) -> [Pattern] {
        var result: [Pattern] = []
        switch mode {
        case .t61:
            if let t61 = pack.t61 {
                let b = t61.syncPatternB.map { UInt8($0 & 3) }
                if !b.isEmpty {
                    result.append(Pattern(dibits: b, maxMismatch: t61.syncMaxMismatch))
                }
                if let a = t61.syncPatternA {
                    let pattern = a.map { UInt8($0 & 3) }
                    if !pattern.isEmpty {
                        result.append(Pattern(dibits: pattern, maxMismatch: t61.syncMaxMismatch))
                    }
                }
            }
        case .t98:
            if let t98 = pack.t98 {
                let pattern = t98.syncDibits.map { UInt8($0 & 3) }
                if !pattern.isEmpty {
                    result.append(Pattern(dibits: pattern, maxMismatch: t98.syncMaxMismatch))
                }
            }
        }
        if result.isEmpty {
            let pattern = pack.syncPattern.map { UInt8($0 & 3) }
            if !pattern.isEmpty {
                result.append(Pattern(dibits: pattern, maxMismatch: 0))
            }
        }
        return result
    }
}

/// 連続した dibit 列を流し込み、同期語の一致を検出する。
///
/// 欠けなどで列が途切れたら breakContinuity() を呼ぶ。途切れを
/// またいだ一致は数えない。保持するのは、最も長いパターンの
/// 末尾にかかる分だけなので、長時間見張っても重くならない。
final class SyncPatternDetector {
    private(set) var patterns: [SignalTrigger.Pattern]
    private var tail: [UInt8] = []
    private var maxPatternLength: Int

    init(patterns: [SignalTrigger.Pattern]) {
        self.patterns = patterns
        self.maxPatternLength = patterns.map(\.dibits.count).max() ?? 0
    }

    func reset(patterns: [SignalTrigger.Pattern]) {
        self.patterns = patterns
        self.maxPatternLength = patterns.map(\.dibits.count).max() ?? 0
        tail = []
    }

    /// 列の途切れを入れる。以後の一致は、途切れの後ろの列だけで判定する。
    func breakContinuity() {
        tail = []
    }

    /// 連続した dibit 列を足す。この呼び出しの中で同期語が
    /// 1回以上一致したら true。
    @discardableResult
    func feed(_ dibits: [UInt8]) -> Bool {
        guard maxPatternLength > 0, !dibits.isEmpty else { return false }
        let previousCount = tail.count
        tail.append(contentsOf: dibits)
        var hit = false
        for pattern in patterns {
            let length = pattern.dibits.count
            guard length > 0, tail.count >= length else { continue }
            // 今回足した分の中で終わる開始位置だけを調べる。
            let firstStart = max(0, previousCount - length + 1)
            let lastStart = tail.count - length
            guard firstStart <= lastStart else { continue }
            for start in firstStart...lastStart {
                var mismatches = 0
                for k in 0..<length where tail[start + k] != pattern.dibits[k] {
                    mismatches += 1
                    if mismatches > pattern.maxMismatch { break }
                }
                if mismatches <= pattern.maxMismatch {
                    hit = true
                    break
                }
            }
            if hit { break }
        }
        // 次回の判定に要る末尾だけ残す。
        let keep = maxPatternLength - 1
        if tail.count > keep {
            tail.removeFirst(tail.count - keep)
        }
        return hit
    }
}
