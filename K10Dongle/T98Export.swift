import Foundation

/// 保存済み T98 セッションのパソコン側向け書き出し。
///
/// セッションの symbols.jsonl（シンボル列の詳細記録）から同期を
/// 取ってフレームを切り出し、公開実装（std-t98-receiver／cracker／
/// vocode）のファイル形式に合わせて次をセッションフォルダへ書く。
/// 既存の書き出し（フォルダごと共有）で一緒に出せる。
/// - t98.burst     : 音声フレーム（RICH の F=1）の 72 ビット形式。
///   1 レコード 41 バイト = FF + (48 + 9 バイト) ×4
/// - t98.llr       : .burst と対になる LLR。1 バースト 288 バイト
///   （int8、符号が硬判定で正 = 1、絶対値が確からしさ）
/// - t98_export.json: 付帯情報（方式、周波数、シンボルレート、
///   欠けの位置、フレームごとの RICH と採否）と換算の注記
///
/// 形式の約束は公開実装の FORMAT.md と SPEAR の protocol に
/// 合わせた。音声の復号自体はここでは行わない。
enum T98SessionExport {
    struct Outcome {
        var framesFound: Int = 0
        var bursts: Int = 0
        var deliveredSymbols: Int = 0
        var missingSymbols: Int = 0
    }

    static func burstURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("t98.burst")
    }

    static func llrURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("t98.llr")
    }

    static func metaURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("t98_export.json")
    }

    static func hasExport(_ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: metaURL(dir).path)
    }

    /// 生成済みの書き出しの集計を読む（無ければ nil）。
    static func loadOutcome(_ dir: URL) -> Outcome? {
        guard let data = try? Data(contentsOf: metaURL(dir)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let frames = obj["framesFound"] as? Int,
              let bursts = obj["bursts"] as? Int,
              let delivered = obj["deliveredSymbols"] as? Int,
              let missing = obj["missingSymbols"] as? Int else { return nil }
        return Outcome(framesFound: frames, bursts: bursts,
                       deliveredSymbols: delivered, missingSymbols: missing)
    }

    /// セッションを書き出す。重いので背景スレッドで呼ぶこと。
    static func exportSession(dir: URL, pack: ParameterPack) -> Outcome? {
        guard let params = pack.t98 else { return nil }
        guard let stream = T98Protocol.loadSymbols(dir: dir) else { return nil }
        let frames = T98Protocol.findFrames(in: stream, params: params)

        var burst = Data()
        var llrData = Data()
        var frameRecords: [[String: Any]] = []
        var burstCount = 0
        for frame in frames {
            let bits = T98Protocol.frameBits(frame, params: params)
            let rich = T98Protocol.decodeRich(bits: bits)
            // 公開実装の receiver と同じ採否: RICH が読めて F=1 の
            // フレームだけを音声バーストにする。
            let included = rich.f == 1
            if included {
                let payload = T98Protocol.trafficPayload(bits: bits)
                let llr = T98Protocol.trafficLLR(frame, params: params)
                guard payload.count == 36, llr.count == 288 else { continue }
                burst.append(0xFF)
                for block in 0..<4 {
                    burst.append(0x48)
                    burst.append(contentsOf: payload[(block * 9)..<(block * 9 + 9)])
                }
                llrData.append(contentsOf: llr.map { UInt8(bitPattern: $0) })
                burstCount += 1
            }
            frameRecords.append([
                "run": frame.runIndex,
                "start": frame.startInRun,
                "richF": rich.f,
                "richParityOK": rich.parityOK,
                "included": included,
            ])
        }

        // セッションの meta.json から付帯情報を拾う。
        var sessionMeta: [String: Any] = [:]
        if let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            sessionMeta = obj
        }
        let meta: [String: Any] = [
            "formatVersion": 1,
            "mode": pack.displayName,
            // 識別子はセッション側（モード付きがあり得る）を優先し、
            // 無い古いセッションではパックのものを入れる。
            "modeId": sessionMeta["modeId"] as? String ?? pack.modeId,
            "frequencyHz": sessionMeta["frequencyHz"] as? Double ?? 0,
            "symbolRateHz": sessionMeta["symbolRateHz"] as? Int ?? pack.symbolRateHz,
            "startedAt": sessionMeta["startedAt"] as? String ?? "",
            "deliveredSymbols": stream.deliveredCount,
            "missingSymbols": stream.missingCount,
            "gaps": stream.gaps.map {
                ["afterDelivered": $0.afterDelivered, "missing": $0.missing]
            },
            "framesFound": frames.count,
            "bursts": burstCount,
            "frames": frameRecords,
            "notes": [
                "信頼度は本体から届いた生の値（0〜3）をそのまま使い、量子化前の軟判定値へは帯域をまたがない線形の換算で写した。",
                "LLR は公開実装（SPEAR）の traffic_llr と同じ式（上位ビット = -y、下位ビット = |y| - 2、×llrScale、±127 で飽和）。",
                "欠けのある区間はフレームの切り出しから外してある。欠けの位置は gaps に残した。",
            ],
        ]
        do {
            try burst.write(to: burstURL(dir), options: .atomic)
            try llrData.write(to: llrURL(dir), options: .atomic)
            let metaData = try JSONSerialization.data(
                withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            try metaData.write(to: metaURL(dir), options: .atomic)
        } catch {
            return nil
        }
        return Outcome(framesFound: frames.count, bursts: burstCount,
                       deliveredSymbols: stream.deliveredCount,
                       missingSymbols: stream.missingCount)
    }
}
