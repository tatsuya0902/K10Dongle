import Foundation

/// 方式パラメータパック（JSON）。
///
/// 方式ごとの値はアプリのビルドには入れず、このパックで外から読み込む。
/// アプリ側は読み込んだ値を表示と、後段の制御に使うだけ。
/// 同梱のサンプルパックはダミー値のみで、実在の方式の値は入れていない。
struct ParameterPack: Codable, Equatable {
    /// パック形式のバージョン
    var packFormatVersion: Int
    /// 方式の識別子（ファイル名や表示の振り分けに使う）
    var modeId: String
    /// 画面に出す方式名
    var displayName: String
    /// 同期語パターン（シンボル値の並び。意味づけは方式側の定義に従う）
    var syncPattern: [Int]
    /// 取り込みレート（Hz）
    var captureRateHz: Int
    /// チャンネル幅（Hz）
    var channelWidthHz: Int
    /// シンボルレート（Hz）
    var symbolRateHz: Int
    /// 備考（サンプルパックではダミーであることを明記する）
    var note: String?
    /// T61 復号用の値一式（形式バージョン2で追加。無い方式では nil）
    var t61: T61Parameters?
    /// M-CELP 復号用の表一式（形式バージョン2で追加。無い方式では nil）
    var mcelp: McelpTables?
    /// T98（デジタル簡易無線）用の値一式（無い方式では nil）
    var t98: T98Parameters?
}

/// デジタル簡易無線（STD-T98、登録局）用の値一式。
///
/// 同期語やレベル対応などの方式パラメータはアプリのビルドには
/// 入れず、この形で方式データから読み込む。アプリ側は、受けた
/// シンボル列の保存と、パソコン側の公開実装（SPEAR／
/// std-t98-receiver）へ渡す書き出しにだけ使う。
struct T98Parameters: Codable, Equatable {
    /// 同期語（dibit の並び）
    var syncDibits: [Int]
    /// 同期語の許容不一致数（シンボル単位）
    var syncMaxMismatch: Int
    /// 1フレームのシンボル数
    var frameSymbols: Int
    /// dibit（0〜3）からシンボルレベルへの対応表（4要素、添字が dibit）
    var levelByDibit: [Int]
    /// ホワイトニングの符号反転列（同期語の直後からのシンボルに
    /// 順に適用する。1 の位置で符号を反転する）
    var whiteningSigns: [Int]
    /// LLR への拡大係数（公開実装の kLlrScale と同じ意味）
    var llrScale: Int
}

/// 消防 T61（STD-T61、形式B）の復号に要る値一式。
///
/// 置換表やマスクなどの芯の値はアプリのビルドには入れず、
/// この形で方式データから読み込む。
struct T61Parameters: Codable, Equatable {
    /// 同期語B（dibit の並び）
    var syncPatternB: [Int]
    /// 同期語A（dibit の並び。無いパックでは nil。
    /// 信号トリガー保存の見張り対象にだけ使う）
    var syncPatternA: [Int]?
    /// 同期語の許容不一致数
    var syncMaxMismatch: Int
    /// フレーム内での同期語の開始位置（dibit 単位）
    var syncOffsetInFrame: Int
    /// 1フレームのシンボル数
    var frameSymbols: Int
    /// コセットオフセット（256 bit、0/1 の並び）
    var cosetBits: [Int]
    /// ビット置換表（256 要素）
    var permuteT1: [Int]
    /// dibit 置換表（101 要素、XOR する値）
    var dibitSubT2: [Int]
    /// 無防備部にかける固定マスク（7 バイト）
    var unprotectedMask: [Int]
    /// 139 bit ペイロードへの選択表（139 要素）
    var select139: [Int]
    /// 畳み込み符号の生成多項式1
    var generator1: Int
    /// 畳み込み符号の生成多項式2
    var generator2: Int
    /// 音声ハッシュ（CRC-9）の多項式
    var crc9Poly: Int
    /// パッキング後の18バイトへかける定数 XOR マスク（16進文字列）
    var packMaskHex: String
}

/// M-CELP 復号に要る表一式。
///
/// コードブック等の表はアプリのビルドには入れず、この形で
/// 方式データから読み込む。並びと長さは公開クレート mcelp の
/// テーブル定義に合わせる。
struct McelpTables: Codable, Equatable {
    var lsfMean: [Int]
    var lsfCb1: [Int]
    var lsfCb2: [Int]
    var lsfMaPred: [Int]
    var lsfMaGain: [Int]
    var lsfMaGainInv: [Int]
    var cos: [Int]
    var cosSlope: [Int]
    var acos: [Int]
    var lspMean: [Int]
    var pfLsfBias: [Int]
    var pfLsfWeight1: [Int]
    var pfLsfWeight2: [Int]
    var gainCb1: [Int]
    var gainCb2: [Int]
    var gainPred: [Int]
    var log2: [Int]
    var pow2: [Int]
    var fcbPulses: [Int]
    var fcbRadix: [Int]
    var fcbRadixInv: [Int]
    var fcbPositions: [Int]
    var fcbClassBase: [Int]
    var fcbIndexLimit: [Int]
    var fcbShapeSel: [Int]
    var fcbShapes: [Int]
    var fcbAltA: [Int]
    var fcbAltB: [Int]
    var outFir: [Int]
    var outIir: [Int]
    var pitchInterp: [Int]
    var searchFilter: [Int]
    var refineFilter: [Int]

    /// 表を Int16 の配列として取り出す（範囲外は切り詰める）。
    func i16s(_ keyPath: KeyPath<McelpTables, [Int]>) -> [Int16] {
        self[keyPath: keyPath].map { Int16(truncatingIfNeeded: $0) }
    }
}

/// 本体（dongle13）のデコーダのモード。
/// 種別723の動作8の引き数に対応する。アプリは「今どのモードで
/// 流すか」をこの単位で保持し、方式データに両方の節がある場合は
/// 利用者が切り替えられる。
enum StreamMode: String, CaseIterable {
    case t61
    case t98

    /// 動作8の引き数（0 = T61、1 = T98）
    var deviceArgument: UInt8 {
        switch self {
        case .t61: return 0
        case .t98: return 1
        }
    }

    /// 画面表示に使う短い名前（MODE 表示や値の表示用）。
    /// 規格番号だけでは用途が分かりにくいため、用途の名前に
    /// する。識別子には使わない（セッションの識別子は
    /// modeId(for:) が rawValue から作る）。
    var shortName: String {
        switch self {
        case .t61: return "消防"
        case .t98: return "デジ簡"
        }
    }

    /// 一覧に出す長い名前（用途＋規格番号）。モード選択の
    /// 一覧で使う。パック側の表示名（通知やセッション名に
    /// 出る名前）はパックが持ち、デジ簡のパックでは
    /// 「デジ簡T98（登録局）」のように括弧の注記まで含む。
    var longName: String {
        switch self {
        case .t61: return "消防T61"
        case .t98: return "デジ簡T98"
        }
    }
}

/// 読み込んだパックの保持と、ファイル取り込みを担う。
/// あわせて、流しのモード（StreamMode）の選択も保持する。
/// 選択できるモードは読み込んだパックの節で決まり、節が
/// 1つしか無いパックではそのモードに固定される。
final class ParameterPackStore: ObservableObject {
    @Published private(set) var currentPack: ParameterPack?
    @Published private(set) var lastError: String?
    /// 今どのモードで流すか。パックを読み込むたびに、そのパックで
    /// 選べる範囲へ寄せる（validateSelection）。
    @Published private(set) var selectedMode: StreamMode = .t61

    /// 現在のパックで選べるモード。節のある方だけが入る
    /// （本体の既定に合わせて T61 を先に並べる）。
    /// どちらの節も無いパックでは空。
    var availableModes: [StreamMode] {
        guard let pack = currentPack else { return [] }
        var modes: [StreamMode] = []
        if pack.t61 != nil { modes.append(.t61) }
        if pack.t98 != nil { modes.append(.t98) }
        return modes
    }

    /// モードを選ぶ。現在のパックで選べないモードは無視する。
    func selectMode(_ mode: StreamMode) {
        guard availableModes.contains(mode) else { return }
        selectedMode = mode
    }

    /// セッションに残す、そのモードでの方式の識別子。
    /// 節が1つしか無いパックでは従来どおりパックの modeId そのまま。
    /// 両方の節があるパックでは、モードを取り違えないよう
    /// modeId にモードを付けて区別する。
    func modeId(for mode: StreamMode) -> String? {
        guard let pack = currentPack else { return nil }
        if availableModes.count > 1 {
            return "\(pack.modeId)#\(mode.rawValue)"
        }
        return pack.modeId
    }

    /// 選択中のモードでの方式の識別子（セッション用）。
    var effectiveModeId: String? { modeId(for: selectedMode) }

    /// 選択中のモードでの方式名（表示とセッション用）。
    /// 両方の節があるパックでは、方式名の後ろにモードを付ける。
    var effectiveDisplayName: String? {
        guard let pack = currentPack else { return nil }
        if availableModes.count > 1 {
            return "\(pack.displayName)（\(selectedMode.shortName)）"
        }
        return pack.displayName
    }

    /// パックの読み込み後に、選択中のモードがそのパックで
    /// 選べる範囲に収まるよう寄せる。
    private func validateSelection() {
        let modes = availableModes
        if !modes.contains(selectedMode) {
            selectedMode = modes.first ?? .t61
        }
    }

    static var packsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Packs", isDirectory: true)
    }

    /// ファイル取り込みで選ばれた JSON を読み込み、Packs フォルダへ控えを残す。
    func importPack(from url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            importPack(data: data)
        } catch {
            lastError = "方式データを読み込めませんでした: \(error.localizedDescription)"
        }
    }

    /// JSON データから取り込む。中身の検証はここで行うので、
    /// 取り込み経路（ファイル選択、アプリ内フォルダ、「開く」）は
    /// どれでも同じ結果になる。
    func importPack(data: Data) {
        do {
            let pack = try JSONDecoder().decode(ParameterPack.self, from: data)
            guard pack.packFormatVersion == 1 || pack.packFormatVersion == 2 else {
                lastError = "未対応の方式データ形式です（バージョン: \(pack.packFormatVersion)）"
                return
            }
            try FileManager.default.createDirectory(
                at: Self.packsDirectory, withIntermediateDirectories: true)
            let dest = Self.packsDirectory.appendingPathComponent("\(pack.modeId).json")
            try data.write(to: dest, options: .atomic)
            currentPack = pack
            validateSelection()
            lastError = nil
        } catch {
            lastError = "方式データを読み込めませんでした: \(error.localizedDescription)"
        }
    }

    /// 起動時に、前回読み込んだパックがあれば復元する。
    func restoreLastPack() {
        guard currentPack == nil,
              let files = try? FileManager.default.contentsOfDirectory(
                at: Self.packsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]),
              let latest = files
                .filter({ $0.pathExtension == "json" })
                .sorted(by: {
                    ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
                        > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
                }).first,
              let data = try? Data(contentsOf: latest),
              let pack = try? JSONDecoder().decode(ParameterPack.self, from: data)
        else { return }
        currentPack = pack
        validateSelection()
    }
}
