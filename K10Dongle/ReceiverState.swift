import Foundation

/// メモリーチャンネル1件。アプリ内に保存し、呼び出すとアプリの
/// 状態（周波数、方式、ステップ）がこの組み合わせになる。
/// 本体への同調送信は本体側の対応（種別723・動作7）がまだ無いため、
/// ここではアプリ内状態までを扱う。
struct MemoryChannel: Codable, Equatable {
    var number: Int
    var frequencyHz: Double
    /// StreamMode の rawValue。方式が無い場合は空文字。
    var modeRaw: String
    var stepHz: Double
    var name: String
}

/// メモリーのグループ（分類）。デジ簡・特小・消防はアプリに
/// あらかじめ入っているプリセットのグループ、r30 は IC-R30
/// プリセットから取り込んだ区間ごとのグループ、ユーザーは
/// 利用者が登録したチャンネル（従来のメモリー）のグループ。
enum MemoryGroup: Equatable {
    case digisimple
    case tokusho
    case fire
    case r30(Int)
    case user

    /// グループ選択に出す並び（デジ簡・特小・消防、R30 の
    /// 区間、ユーザーの順）
    static var all: [MemoryGroup] {
        [.digisimple, .tokusho, .fire]
            + R30Presets.sections.indices.map { .r30($0) }
            + [.user]
    }

    /// グループ選択の画面と、チャンネル一覧の題に出す名前
    var title: String {
        switch self {
        case .digisimple: return "デジ簡"
        case .tokusho: return "特小"
        case .fire: return "消防"
        case .r30(let index): return R30Presets.sections[index].title
        case .user: return "ユーザー"
        }
    }

    /// プリセットのグループかどうか（ユーザーは利用者登録分）
    var isPreset: Bool { self != .user }

    /// 呼び出しでアナログの経路（流し停止・ドングル解除・
    /// 同調）を使うグループ。アナログのチャンネルはドングル
    /// モード中は本体から音が出ないため、デジタルの経路
    /// （周波数と方式の反映）とは分ける。ユーザーグループは
    /// 従来どおり周波数・方式の反映を使う。
    var usesAnalogRecall: Bool {
        switch self {
        case .tokusho, .r30: return true
        default: return false
        }
    }
}

/// プリセットとユーザー登録分を共通に扱うためのチャンネル表現。
struct MemoryEntry: Equatable {
    var group: MemoryGroup
    /// 表示用の番号。ユーザーグループはメモリー番号、
    /// プリセットはグループ内の通し番号（1始まり）。
    var number: Int
    var frequencyHz: Double
    /// 方式。nil はアナログ（方式なし）。
    var mode: StreamMode?
    var stepHz: Double
    var name: String
}

/// プリセットのチャンネル表。周波数は公表されている割り当てで、
/// 復号に要る値ではないため、アプリ側のデータとして持つ。
/// デジ簡の復号には従来どおり方式データ（パック）が別途要る。
enum MemoryPresets {
    /// デジ簡（STD-T98 登録局）のチャンネルプラン。
    /// 出典: ARIB STD-T98 第1分冊 Table 3-5（地上82＋上空15）。
    /// 地上 1〜70 は 351.200000MHz から、71〜82 は
    /// 351.031250MHz から、上空 1〜5 は 351.168750MHz から、
    /// 6〜15 は 351.106250MHz から、それぞれ 6.25kHz 間隔。
    /// 並びは規格の表どおり（地上のあとに上空）。
    static let digisimple: [MemoryEntry] = {
        var entries: [MemoryEntry] = []
        for n in 1...82 {
            let hz = n <= 70
                ? 351_200_000.0 + Double(n - 1) * 6_250
                : 351_031_250.0 + Double(n - 71) * 6_250
            entries.append(MemoryEntry(
                group: .digisimple, number: entries.count + 1,
                frequencyHz: hz, mode: .t98, stepHz: 6_250,
                name: "デジ簡 \(n)"))
        }
        for n in 1...15 {
            let hz = n <= 5
                ? 351_168_750.0 + Double(n - 1) * 6_250
                : 351_106_250.0 + Double(n - 6) * 6_250
            entries.append(MemoryEntry(
                group: .digisimple, number: entries.count + 1,
                frequencyHz: hz, mode: .t98, stepHz: 6_250,
                name: "デジ簡 上空\(n)"))
        }
        return entries
    }()

    /// 特小（特定小電力トランシーバー、422MHz帯）のチャンネル。
    /// 出典: 特小チャンネル互換表（メーカー横断の統一番号）と
    /// 各メーカーの製品仕様で照合した標準の割り当て。
    /// 統一番号 1〜11 は 422.0500MHz から 12.5kHz 間隔、
    /// 12〜20 は 422.2000MHz から 12.5kHz 間隔。
    /// 422.1875MHz は制御チャンネルで音声チャンネルではない
    /// ため含めない。アナログのため方式は無い。
    static let tokusho: [MemoryEntry] = {
        var entries: [MemoryEntry] = []
        for n in 1...20 {
            let hz = n <= 11
                ? 422_050_000.0 + Double(n - 1) * 12_500
                : 422_200_000.0 + Double(n - 12) * 12_500
            entries.append(MemoryEntry(
                group: .tokusho, number: n,
                frequencyHz: hz, mode: nil, stepHz: 12_500,
                name: "特小 \(n)"))
        }
        return entries
    }()

    /// 消防（STD-T61）の下り帯域まるごと。273.000000MHz から
    /// 275.000000MHz までを 6.25kHz で刻み、両端を含む 321 件。
    /// 表示名は周波数そのままにする（一覧で見分けがつく形）。
    static let fire: [MemoryEntry] = {
        var entries: [MemoryEntry] = []
        for i in 0...320 {
            let hz = 273_000_000.0 + Double(i) * 6_250
            entries.append(MemoryEntry(
                group: .fire, number: i + 1,
                frequencyHz: hz, mode: .t61, stepHz: 6_250,
                name: ReceiverState.frequencyText(hz)))
        }
        return entries
    }()

    /// プリセットのグループのチャンネル一覧。
    /// ユーザーグループは利用者登録分が対象なので空を返す。
    static func channels(for group: MemoryGroup) -> [MemoryEntry] {
        switch group {
        case .digisimple: return digisimple
        case .tokusho: return tokusho
        case .fire: return fire
        case .r30(let index):
            let section = R30Presets.sections[index]
            return section.channels.enumerated().map { offset, channel in
                MemoryEntry(
                    group: group, number: offset + 1,
                    frequencyHz: channel.frequencyHz, mode: nil,
                    stepHz: section.stepHz, name: channel.name)
            }
        case .user: return []
        }
    }
}

/// 低群・高群のペア判定。基地局側と移動局側のように、間隔が
/// 決まっている周波数の組について、片方から相方を一意に
/// 求める。ペアが決まらない周波数では nil を返し、その場合は
/// 切り替えボタンも効かない。
/// 判定は整数 Hz で行う（浮動小数の誤差で格子から外れない
/// ようにするため）。
enum FrequencyPairing {
    struct Pair: Equatable {
        /// 相方の周波数（Hz）
        var partnerHz: Double
        /// true はアナログの経路（流し停止→ドングル解除→
        /// 同調）で切り替える組、false はデジタルの経路
        /// （周波数と方式の反映）で切り替える組。
        var isAnalog: Bool
        /// デジタルの組で合わせる方式。アナログの組では nil。
        var digitalMode: StreamMode?
    }

    /// 国際VHF（船舶）のデュプレックスチャンネル。
    /// 出典: ITU 無線通信規則 Appendix 18 のチャンネル表。
    /// 船側と海岸側で周波数が分かれているチャンネルだけを
    /// 入れる（シンプレックスのチャンネルは相方が無い）。
    /// 間隔は 4.6MHz で、低い側が船側、高い側が海岸側。
    private static let marineDuplexChannels: Set<Int> = [
        1, 2, 3, 4, 5, 7, 18, 19, 20, 21, 22, 23, 24, 25, 26,
        27, 28, 60, 61, 62, 63, 64, 65, 66, 78, 79, 80, 81, 82,
        83, 84, 85, 86, 87, 88,
    ]

    /// 国際VHF の格子（船側 156.025MHz 起点、海岸側
    /// 160.625MHz 起点、どちらも 25kHz 刻みで 60 系と
    /// 1 系が交互に並ぶ）からチャンネル番号を求める。
    /// 格子に乗らなければ nil。
    private static func marineChannel(_ hz: Int, base: Int) -> Int? {
        let offset = hz - base
        guard offset >= 0, offset <= 56 * 25_000,
              offset % 25_000 == 0 else { return nil }
        let k = offset / 25_000
        return k % 2 == 0 ? 60 + k / 2 : 1 + (k - 1) / 2
    }

    static func pair(for frequencyHz: Double) -> Pair? {
        let hz = Int(frequencyHz.rounded())

        // 消防（STD-T61）: 下り 273〜275MHz と上り
        // 264〜266MHz の組、間隔 9MHz。チャンネルプランの
        // 6.25kHz の格子に乗る周波数だけを対象にする。
        // 出典: サーベイの窓の実測（下り中心 274.56875MHz／
        // 上り中心 265.56875MHz で間隔 9MHz）。
        if (273_000_000...275_000_000).contains(hz),
           (hz - 273_000_000) % 6_250 == 0 {
            return Pair(partnerHz: Double(hz - 9_000_000),
                        isAnalog: false, digitalMode: .t61)
        }
        if (264_000_000...266_000_000).contains(hz),
           (hz - 264_000_000) % 6_250 == 0 {
            return Pair(partnerHz: Double(hz + 9_000_000),
                        isAnalog: false, digitalMode: .t61)
        }

        // 国際VHF（船舶）: デュプレックスの組、間隔 4.6MHz。
        // IC-R30 プリセットの抽出データでは全件シンプレックス
        // 扱い（オフセット 0）だったため、組は上記の規格表で
        // 決める。船側（低い側）からも海岸側（高い側）からも
        // 相方が求まる。
        if let channel = marineChannel(hz, base: 156_025_000),
           marineDuplexChannels.contains(channel) {
            return Pair(partnerHz: Double(hz + 4_600_000),
                        isAnalog: true, digitalMode: nil)
        }
        if let channel = marineChannel(hz, base: 160_625_000),
           marineDuplexChannels.contains(channel) {
            return Pair(partnerHz: Double(hz - 4_600_000),
                        isAnalog: true, digitalMode: nil)
        }

        // アマチュア無線レピータ（430 帯）: 434.000〜
        // 434.990MHz と 439.000〜439.990MHz の組、間隔
        // 5MHz。出典: IC-R30 プリセットの抽出データ
        // （430 帯の全件に 5MHz のオフセットがあり、並びも
        // この2つの帯に収まっていた）。
        if (434_000_000..<435_000_000).contains(hz) {
            return Pair(partnerHz: Double(hz + 5_000_000),
                        isAnalog: true, digitalMode: nil)
        }
        if (439_000_000..<440_000_000).contains(hz) {
            return Pair(partnerHz: Double(hz - 5_000_000),
                        isAnalog: true, digitalMode: nil)
        }

        return nil
    }
}

/// クイックリコール1件（数字キー 1〜9 への受信状態の登録）。
struct QuickRecall: Codable, Equatable {
    var frequencyHz: Double
    var modeRaw: String
    var stepHz: Double
}

/// パネルから外部（接続、保存、方式データ等）への依頼。
/// ReceiverState は通信や保存を持たないので、依頼だけを積み、
/// ReceiverView が環境オブジェクトで実行する。
enum PanelAction: Equatable {
    /// 録音データの一覧で選んだデータを、操作用のシートで開く
    case openRecording(String)
    /// アプリ内フォルダの一覧で選んだファイル (名前) を取り込む
    case importFile(String)
    case importPack
    case importFont
    case toggleConnection
    /// 機器の一覧で選んだ端末（識別子の文字列）へ接続する
    case selectDevice(String)
    /// 保存した接続先を消して、一覧から選び直す
    case reselectDevice
    case toggleStreaming
    case toggleManualRecording
    case releaseDongleMode
    /// BLE の診断記録（ble-log.jsonl）を共有シートで書き出す
    case exportBLELog
    /// PC の統合受信アプリをスマホ用ページで操作し、音をアプリで鳴らす
    case openPCReceiver
}

/// セットモードの表示に要る、アプリ側の現在状態。
/// ReceiverView が環境オブジェクトから組み立てて渡す。
struct PanelSettingsContext: Equatable {
    var connected = false
    var connectionLabel = "未接続"
    var streaming = false
    var manualRecording = false
    var packName: String? = nil
    var fontName: String? = nil
    var recordingsCount = 0
}

/// DJ-X100 の操作の組み立てを K10Dongle に写した、受信パネルの
/// 状態機械。画面（ReceiverView）はこの状態を描き、キーの入力を
/// ここのメソッドへ渡すだけにする。
///
/// 写した作法（仕様書 DJX100-UI-SPEC.md 第1部）:
/// - VFO モードとメモリーモードは [V/M] 短押しで切り替える
/// - 周波数の直接入力は、MHz 桁 → [SKIP（.）] → kHz 桁の順で、
///   [SET] または kHz 桁6桁で確定する。取り消しは [MONI]
/// - 選択画面では、入ったキーが確定を兼ね、数字キーがカーソルに
///   なる（2=上、8=下、4=左、6=右、5=確定、7=戻る、1=抜ける）
/// - メモリー登録は「書込→はい」をするまで保持されない
/// - [FUNC] は保持時間（初期値5秒）つきの状態として持つ
final class ReceiverState: ObservableObject {
    enum OperatingMode: Equatable {
        case vfo
        case memory
    }

    enum Screen: Equatable {
        case receive
        case modeGenre
        case modeDetail
        case stepSelect
        case memoryKindSelect
        case memoryChannelList
        case memoryForm
        case memoryFormNumber
        case memoryFormConfirm
        case setCategory
        case setItems
        case setValue
        case recordingsList
        case importFileList
        case deviceList
        case sqlAdjust
        case mhzAdjust
        case quickRecallList
    }

    // MARK: - 受信状態

    @Published private(set) var operatingMode: OperatingMode = .vfo
    @Published private(set) var screen: Screen = .receive
    @Published private(set) var vfoFrequencyHz: Double = 145_000_000
    /// メモリーモードで呼び出しているチャンネル番号
    @Published private(set) var currentChannelNumber: Int?
    /// 呼び出し中のチャンネルが属するグループ
    @Published private(set) var memoryGroup: MemoryGroup = .user
    /// プリセットを呼び出し中のときの、グループ内での位置
    @Published private(set) var currentPresetIndex: Int?
    /// チャンネル一覧で表示中のグループ（グループ選択で決まる）
    @Published private(set) var browsingGroup: MemoryGroup = .user
    /// VFO のステップ（Hz）
    @Published private(set) var stepHz: Double = 20_000
    /// メモリーモードで一時的に変えたステップ（チャンネル変更で消える）
    private var memoryStepOverride: Double?
    /// オフセットステップの ON/OFF（表示と状態のみ。本体側の
    /// 対応が無いため、周波数そのものへの加算はまだ行わない）
    @Published private(set) var offsetStepOn = false
    @Published private(set) var funcActive = false
    @Published private(set) var keyLocked = false
    /// [MONI] を押している間だけ立つ（モニター）
    @Published private(set) var monitorHeld = false
    /// スケルチ相当のレベル（0〜32）。信号トリガー保存で、同期語の
    /// 一致が何回そろったら保存を始めるかへ対応づける
    /// （対応づけは ContentView が StreamReceiver へ渡す）。
    @Published private(set) var sqlLevel: Int = 8
    /// 録音（信号トリガー保存）の ON/OFF。セットモードの項目。
    @Published var recordingEnabled: Bool = true {
        didSet { saveSettings() }
    }
    /// ライブ再生（実時間の復号・再生）の ON/OFF。セットモードの
    /// 項目。録音とは独立で、OFF でも録音は続く。
    @Published var livePlaybackEnabled: Bool = true {
        didSet { saveSettings() }
    }

    /// 呼び出し中のチャンネル（全グループ共通の表現）。
    /// メモリーモードでないときは nil。
    var currentEntry: MemoryEntry? {
        guard operatingMode == .memory else { return nil }
        let list = entries(for: memoryGroup)
        switch memoryGroup {
        case .user:
            guard let number = currentChannelNumber else { return nil }
            return list.first { $0.number == number }
        default:
            guard let index = currentPresetIndex,
                  list.indices.contains(index) else { return nil }
            return list[index]
        }
    }

    /// グループのチャンネル一覧。ユーザーグループは登録済みの
    /// メモリーを共通の表現へ写したもの。
    func entries(for group: MemoryGroup) -> [MemoryEntry] {
        if group == .user {
            return memories.map { channel in
                MemoryEntry(
                    group: .user, number: channel.number,
                    frequencyHz: channel.frequencyHz,
                    mode: StreamMode(rawValue: channel.modeRaw),
                    stepHz: channel.stepHz, name: channel.name)
            }
        }
        return MemoryPresets.channels(for: group)
    }

    /// 現在の有効な周波数（Hz）。メモリーモードでは呼び出し中の
    /// チャンネルの周波数、VFO モードでは VFO の周波数。
    var frequencyHz: Double {
        if let entry = currentEntry {
            return entry.frequencyHz
        }
        return vfoFrequencyHz
    }

    /// 現在の有効なステップ（Hz）。
    var effectiveStepHz: Double {
        if let entry = currentEntry {
            return memoryStepOverride ?? entry.stepHz
        }
        return stepHz
    }

    /// 呼び出し中のチャンネルのネーム（無ければ nil）
    var currentMemoryName: String? {
        guard let entry = currentEntry, !entry.name.isEmpty else { return nil }
        return entry.name
    }

    // MARK: - 方式（モード）の写し

    /// 方式データで選べるモード。ContentView がパックから写す。
    @Published private(set) var availableModes: [StreamMode] = []
    /// 選択中のモードの写し（実際の選択は ParameterPackStore が持つ）
    @Published private(set) var selectedMode: StreamMode = .t61
    /// パックの方式名（モードが無いパック向けの表示用）
    @Published private(set) var packDisplayName: String?
    /// 方式データが読み込まれていないときに状態行へ出す文言。
    /// 選べる方式が無い理由と、読み込み先をあわせて伝える。
    static let noPackNotice =
        "方式データが読み込まれていません。セットモードの「方式データ」→「フォルダから読み込み」で読み込んでください"
    /// モード選択が決まったときの依頼先。ContentView が
    /// ParameterPackStore へつなぐ。
    var onStreamModeRequested: ((StreamMode) -> Void)?
    /// 周波数が確定・変更されたときの依頼先。ContentView が
    /// 本体への反映（StreamController の動作7）へつなぐ。
    /// 対象は手打ちの確定（FM ラジオ帯を除く）、メモリー
    /// 呼び出し、受信画面でのダイヤルのステップ送り。
    /// メモリーフォームの編集中の周波数は、登録が確定する
    /// まで本体へは送らない。
    var onFrequencyChangeRequested: ((Double) -> Void)?
    /// アナログのチャンネル（特小）を呼び出したときと、
    /// 手打ちで FM ラジオ帯の周波数を確定したときの依頼先。
    /// デジタルの呼び出しとは別にしているのは、ドングルモード
    /// 中は本体から音が出ないため、アナログでは流しを止めて
    /// ドングルモードを解除してから同調する必要があるため。
    /// 実行順（流し停止→ドングル解除→動作7で同調）は
    /// ContentView が担う。
    var onAnalogChannelRequested: ((Double) -> Void)?

    /// LCD の MODE 表示に出す名前。
    var modeDisplayName: String {
        if !availableModes.isEmpty {
            return selectedMode.shortName
        }
        return packDisplayName ?? "----"
    }

    func configureModes(available: [StreamMode], selected: StreamMode,
                        displayName: String?) {
        availableModes = available
        selectedMode = selected
        packDisplayName = displayName
    }

    /// 接続時に本体から読み取れた現在の周波数を、表示へ
    /// 反映する。本体の現用レコード（いま表示している側）の
    /// 値なので、VFO モードとして表示し、読み取れた値を
    /// アプリ側の保持値より優先する。本体へ送り返す依頼
    /// （onFrequencyChangeRequested）は出さない。
    func applyDeviceFrequency(_ hz: Double) {
        operatingMode = .vfo
        vfoFrequencyHz = hz
    }

    // MARK: - ステップの候補

    /// ステップの候補（表示名と Hz）。実機の一覧に倣う。
    static let stepOptions: [(label: String, hz: Double)] = [
        ("1.00", 1_000), ("5.00", 5_000), ("6.25", 6_250),
        ("8.33", 25_000.0 / 3.0), ("10.00", 10_000), ("12.50", 12_500),
        ("15.00", 15_000), ("20.00", 20_000), ("25.00", 25_000),
        ("30.00", 30_000), ("50.00", 50_000), ("100.0", 100_000),
        ("125.0", 125_000), ("200.0", 200_000),
    ]

    /// ステップの表示（kHz。100kHz 未満は小数2桁、以上は1桁）
    static func stepText(_ hz: Double) -> String {
        let khz = hz / 1_000
        if khz < 100 {
            return String(format: "%.2f", khz)
        }
        return String(format: "%.1f", khz)
    }

    // MARK: - 周波数の表示組み立て

    /// 周波数表示の部品（整数部、小数部の上4桁、下2桁）。
    /// 実機の表示に倣い、下2桁を小さく出すために分ける。
    static func frequencyParts(_ hz: Double)
        -> (integer: String, fractionHigh: String, fractionLow: String) {
        let totalHz = Int(hz.rounded())
        let integer = totalHz / 1_000_000
        let fraction = totalHz % 1_000_000
        let digits = String(format: "%06d", fraction)
        return (String(integer),
                String(digits.prefix(4)),
                String(digits.suffix(2)))
    }

    /// 周波数の短い表示（選択画面の詳細欄用）
    static func frequencyText(_ hz: Double) -> String {
        let parts = frequencyParts(hz)
        return "\(parts.integer).\(parts.fractionHigh)\(parts.fractionLow)"
    }

    // MARK: - 周波数の直接入力

    private enum EntryTarget { case vfo, memoryForm }

    @Published private(set) var entryMHzDigits = ""
    @Published private(set) var entryDotPressed = false
    @Published private(set) var entryFractionDigits = ""
    /// 受信できない周波数で確定しようとした（エラー表示用）
    @Published private(set) var entryInvalid = false
    private var entryTarget: EntryTarget = .vfo

    var isEnteringFrequency: Bool { !entryMHzDigits.isEmpty || entryDotPressed }

    /// 入力の確定先がメモリーフォームかどうか（表示の振り分け用）
    var entryTargetIsForm: Bool { entryTarget == .memoryForm }

    private func startEntry(target: EntryTarget) {
        entryMHzDigits = ""
        entryDotPressed = false
        entryFractionDigits = ""
        entryInvalid = false
        entryTarget = target
    }

    private func clearEntry() {
        entryMHzDigits = ""
        entryDotPressed = false
        entryFractionDigits = ""
        entryInvalid = false
    }

    /// 入力中の値（Hz）。MHz 桁だけの途中でも値として読める。
    private var entryValueHz: Double {
        let mhz = Double(entryMHzDigits) ?? 0
        var fraction = entryFractionDigits
        while fraction.count < 6 { fraction += "0" }
        return mhz * 1_000_000 + (Double(fraction) ?? 0)
    }

    /// 受信できる周波数かどうか（本体 BK4829 の同調範囲に倣う）
    static func isReceivable(_ hz: Double) -> Bool {
        (18_000_000...580_000_000).contains(hz)
            || (760_000_000...1_160_000_000).contains(hz)
    }

    /// FM ラジオ帯の内側かどうか（76.0000MHz より大きく
    /// 108.0000MHz より小さい）。ちょうどの端（76.0000／
    /// 108.0000）は本体側の表で VFO 扱いのため含めない。
    static func isFMBand(_ hz: Double) -> Bool {
        hz > 76_000_000 && hz < 108_000_000
    }

    private func confirmEntry() {
        let value = entryValueHz
        guard Self.isReceivable(value) else {
            // 受信できない周波数は確定しない（実機のエラー音相当）
            entryInvalid = true
            return
        }
        switch entryTarget {
        case .vfo:
            operatingMode = .vfo
            vfoFrequencyHz = value
            if Self.isFMBand(value) {
                // FM ラジオ帯は、手打ちでも FM のメモリー呼び出しと
                // 同じアナログの経路（流し停止→ドングル解除→同調）
                // へ回す。通常の同調経路では、本体がラジオモードへ
                // 入ったあともアプリが流しを再開しようとして合わない。
                onAnalogChannelRequested?(value)
            } else {
                onFrequencyChangeRequested?(value)
            }
        case .memoryForm:
            memoryForm?.frequencyHz = value
        }
        clearEntry()
    }

    // MARK: - メモリー

    @Published private(set) var memories: [MemoryChannel] = []
    @Published private(set) var quickRecalls: [Int: QuickRecall] = [:]

    /// メモリー登録の編集中の内容。「書込→はい」をするまで
    /// memories へは反映されない。
    struct MemoryForm: Equatable {
        var isEdit: Bool
        var number: Int
        var frequencyHz: Double
        var mode: StreamMode?
        var stepHz: Double
        var pending: Pending?
        enum Pending: Equatable { case write, delete }
    }
    @Published private(set) var memoryForm: MemoryForm?

    func channel(number: Int) -> MemoryChannel? {
        memories.first { $0.number == number }
    }

    /// 空いている一番小さい番号（1〜999）
    private var smallestFreeNumber: Int {
        let used = Set(memories.map(\.number))
        return (1...999).first { !used.contains($0) } ?? 999
    }

    private func persistFormWrite() {
        guard let form = memoryForm else { return }
        let existing = channel(number: form.number)
        let channel = MemoryChannel(
            number: form.number,
            frequencyHz: form.frequencyHz,
            modeRaw: form.mode?.rawValue ?? "",
            stepHz: form.stepHz,
            name: existing?.name ?? "")
        memories.removeAll { $0.number == form.number }
        memories.append(channel)
        memories.sort { $0.number < $1.number }
        saveMemories()
    }

    /// チャンネルを呼び出す。周波数は本体への反映を依頼し、
    /// 方式が今と違えば切り替えも依頼する。
    private func recallChannel(_ number: Int) {
        guard let channel = channel(number: number) else { return }
        operatingMode = .memory
        memoryGroup = .user
        currentChannelNumber = number
        currentPresetIndex = nil
        memoryStepOverride = nil
        onFrequencyChangeRequested?(channel.frequencyHz)
        if let mode = StreamMode(rawValue: channel.modeRaw),
           mode != selectedMode {
            onStreamModeRequested?(mode)
        }
    }

    /// プリセットのチャンネルを呼び出す。デジタルのグループは
    /// 従来のメモリー呼び出しと同じく周波数と方式を反映する。
    /// アナログのグループ（特小と R30）は、ドングルモード中は
    /// 本体から音が出ないため、専用の依頼
    /// （onAnalogChannelRequested）へ回す。
    private func recallPreset(group: MemoryGroup, index: Int) {
        let list = MemoryPresets.channels(for: group)
        guard list.indices.contains(index) else { return }
        let entry = list[index]
        operatingMode = .memory
        memoryGroup = group
        currentChannelNumber = nil
        currentPresetIndex = index
        memoryStepOverride = nil
        if group.usesAnalogRecall {
            onAnalogChannelRequested?(entry.frequencyHz)
        } else {
            onFrequencyChangeRequested?(entry.frequencyHz)
            if let mode = entry.mode, mode != selectedMode {
                onStreamModeRequested?(mode)
            }
        }
    }

    /// VFO モードからメモリーモードへ移る。使用中のグループの
    /// 呼び出し中（または先頭）のチャンネルを呼び出す。
    /// グループにチャンネルが無ければ移らない。
    private func enterMemoryMode() {
        switch memoryGroup {
        case .user:
            guard let first = memories.first else { return }
            recallChannel(currentChannelNumber
                .flatMap { channel(number: $0) != nil ? $0 : nil }
                ?? first.number)
        default:
            let list = MemoryPresets.channels(for: memoryGroup)
            guard !list.isEmpty else { return }
            let index = currentPresetIndex
                .flatMap { list.indices.contains($0) ? $0 : nil } ?? 0
            recallPreset(group: memoryGroup, index: index)
        }
    }

    // MARK: - 低群・高群の切り替え

    /// 現在の周波数のペア（低群・高群の相方）。ペアが決まら
    /// ない周波数では nil で、切り替えボタンは効かない
    /// （画面側は薄く出す）。
    var currentPair: FrequencyPairing.Pair? {
        FrequencyPairing.pair(for: frequencyHz)
    }

    /// 低群・高群の切り替えボタンが効くかどうか。
    var pairAvailable: Bool { currentPair != nil }

    /// 低群・高群のワンタッチ切り替え。相方の周波数へ移る。
    /// もう一度押すと元の周波数へ戻る（判定が対称なため）。
    /// 切り替え後は VFO モードになる。メモリーの一覧には
    /// 相方が入っていない組が多い（国際VHF の海岸側、
    /// 消防の上りなど）ためで、ステップは呼び出し中の
    /// ものを引き継ぐ。経路は組の種類で分ける: デジタル
    /// （消防）は従来の呼び出しと同じく周波数と方式の
    /// 反映、アナログ（国際VHF、レピータ）はアナログの
    /// 呼び出しと同じく専用の依頼へ回す。
    func pressPairFlip() {
        guard !keyLocked, screen == .receive,
              !isEnteringFrequency else { return }
        guard let pair = currentPair else { return }
        let step = effectiveStepHz
        operatingMode = .vfo
        currentChannelNumber = nil
        currentPresetIndex = nil
        memoryStepOverride = nil
        vfoFrequencyHz = pair.partnerHz
        stepHz = step
        if pair.isAnalog {
            onAnalogChannelRequested?(pair.partnerHz)
        } else {
            onFrequencyChangeRequested?(pair.partnerHz)
            if let mode = pair.digitalMode, mode != selectedMode {
                onStreamModeRequested?(mode)
            }
        }
    }

    // MARK: - 選択画面の共通処理

    @Published private(set) var selectionIndex = 0
    private var stepReturnToForm = false
    private var sqlReturnToSetItems = false

    /// 選択画面に出す行（題と詳細）
    struct ListRow: Equatable {
        var title: String
        var detail: String? = nil
    }

    /// チャンネル一覧の1行の題。プリセットは名前と周波数、
    /// 消防は名前そのものが周波数、ユーザー登録分は番号と
    /// 名前（無ければ周波数）で出す。
    static func channelListTitle(_ entry: MemoryEntry) -> String {
        let frequency = frequencyText(entry.frequencyHz)
        switch entry.group {
        case .fire:
            return entry.name
        case .user:
            let number = String(format: "%03d", entry.number)
            return entry.name.isEmpty
                ? "\(number) \(frequency)" : "\(number) \(entry.name)"
        default:
            return "\(entry.name) \(frequency)"
        }
    }

    /// 現在の画面の行一覧。選択画面でない画面では空。
    var currentRows: [ListRow] {
        switch screen {
        case .receive, .sqlAdjust, .mhzAdjust, .memoryFormNumber:
            return []
        case .modeGenre:
            return [ListRow(title: "デジタル")]
        case .modeDetail:
            return availableModes.map { mode in
                ListRow(title: mode.longName)
            }
        case .stepSelect:
            // 実機の STEP 選択画面の表記は「6.25k」の形
            // (数字 + k のみ、Hz は付けない)。現在の値への
            // 印も実機には無い (現在の値は開いたときの
            // 選択位置で示される)。
            return Self.stepOptions.map { option in
                ListRow(title: "\(option.label)k")
            }
        case .memoryKindSelect:
            return MemoryGroup.all.map { group in
                ListRow(title: group.title,
                        detail: group == memoryGroup ? "●" : nil)
            }
        case .memoryChannelList:
            return entries(for: browsingGroup).map { entry in
                ListRow(title: Self.channelListTitle(entry))
            }
        case .memoryForm:
            guard let form = memoryForm else { return [] }
            var rows = [
                ListRow(title: "メモリー番号",
                        detail: String(format: "%03d", form.number)),
                ListRow(title: "周波数",
                        detail: Self.frequencyText(form.frequencyHz)),
                ListRow(title: "方式",
                        detail: form.mode?.shortName ?? "なし"),
                ListRow(title: "ステップ",
                        detail: "\(Self.stepText(form.stepHz)) kHz"),
                ListRow(title: "書込"),
            ]
            if form.isEdit {
                rows.append(ListRow(title: "削除"))
            }
            return rows
        case .memoryFormConfirm:
            return [ListRow(title: "はい"), ListRow(title: "いいえ")]
        case .setCategory:
            return PanelSettings.categories.map { ListRow(title: $0) }
        case .setItems:
            return settingsItems.map {
                ListRow(title: $0.title, detail: $0.detail)
            }
        case .setValue:
            // 実機の値の選択画面には現在の値の印は無く、開いた
            // ときの選択位置が現在の値を示す。
            return [ListRow(title: "OFF"), ListRow(title: "ON")]
        case .recordingsList:
            return recordings.map {
                ListRow(title: $0.title, detail: $0.detail)
            }
        case .importFileList:
            return importFiles.map {
                ListRow(title: $0.name, detail: $0.detail)
            }
        case .deviceList:
            return devices.map {
                ListRow(title: $0.title, detail: $0.detail)
            }
        case .quickRecallList:
            return quickRecalls.keys.sorted().map { digit in
                let recall = quickRecalls[digit]!
                return ListRow(
                    title: "\(digit)",
                    detail: Self.frequencyText(recall.frequencyHz))
            }
        }
    }

    private func openScreen(_ next: Screen, selection: Int = 0) {
        screen = next
        selectionIndex = selection
    }

    /// 1つ前の階層へ戻る。フォームや入力の編集中の内容は捨てる。
    private func goBack() {
        switch screen {
        case .receive:
            break
        case .modeDetail:
            openScreen(.modeGenre)
        case .stepSelect:
            openScreen(stepReturnToForm ? .memoryForm : .receive)
        case .memoryForm:
            memoryForm = nil
            openScreen(.receive)
        case .memoryFormNumber, .memoryFormConfirm:
            openScreen(.memoryForm, selection: selectionIndex)
        case .setItems:
            openScreen(.setCategory, selection: setCategoryIndex)
        case .setValue:
            openScreen(.setItems)
        case .recordingsList, .importFileList:
            openScreen(.setItems)
        case .deviceList:
            openScreen(.receive)
        case .sqlAdjust:
            openScreen(sqlReturnToSetItems ? .setItems : .receive)
        case .mhzAdjust:
            confirmMHzAdjust()
            openScreen(.receive)
        case .modeGenre, .memoryKindSelect, .setCategory, .quickRecallList:
            openScreen(.receive)
        case .memoryChannelList:
            openScreen(.memoryKindSelect,
                       selection: MemoryGroup.all.firstIndex(of: browsingGroup) ?? 0)
        }
    }

    /// 選択画面から受信画面へ抜ける（数字キー 1 の作法）
    private func exitToReceive() {
        if screen == .memoryForm || screen == .memoryFormNumber
            || screen == .memoryFormConfirm {
            memoryForm = nil
        }
        openScreen(.receive)
    }

    /// 選択の確定。今いる画面ごとに行き先が決まる。
    private func confirmSelection() {
        let rows = currentRows
        guard rows.indices.contains(selectionIndex) else { return }
        switch screen {
        case .modeGenre:
            let index = availableModes.firstIndex(of: selectedMode) ?? 0
            openScreen(.modeDetail, selection: index)
            if availableModes.isEmpty {
                // 方式データが無いときも詳細画面は出す。選べる
                // 方式が無いことは一覧の空きで、理由と読み込み先は
                // 通知で伝える。
                setNotice(Self.noPackNotice)
            }
        case .modeDetail:
            let mode = availableModes[selectionIndex]
            selectedMode = mode
            onStreamModeRequested?(mode)
            openScreen(.receive)
        case .stepSelect:
            let hz = Self.stepOptions[selectionIndex].hz
            if stepReturnToForm {
                memoryForm?.stepHz = hz
                openScreen(.memoryForm, selection: 3)
            } else if operatingMode == .memory {
                memoryStepOverride = hz
                openScreen(.receive)
            } else {
                stepHz = hz
                openScreen(.receive)
            }
        case .memoryKindSelect:
            browsingGroup = MemoryGroup.all[selectionIndex]
            // 使用中のグループを開いたら、呼び出し中の位置から
            // 一覧を始める。
            var initial = 0
            if browsingGroup == memoryGroup, let entry = currentEntry {
                let list = entries(for: browsingGroup)
                if let position = list.firstIndex(of: entry) {
                    initial = position
                }
            }
            openScreen(.memoryChannelList, selection: initial)
        case .memoryChannelList:
            let list = entries(for: browsingGroup)
            guard list.indices.contains(selectionIndex) else { return }
            let entry = list[selectionIndex]
            if entry.group == .user {
                recallChannel(entry.number)
            } else {
                recallPreset(group: entry.group, index: selectionIndex)
            }
            openScreen(.receive)
        case .memoryForm:
            confirmFormItem(selectionIndex)
        case .memoryFormConfirm:
            confirmFormPending(selectionIndex == 0)
        case .setCategory:
            setCategoryIndex = selectionIndex
            openScreen(.setItems)
        case .setItems:
            confirmSettingsItem(selectionIndex)
        case .setValue:
            switch setValueTarget {
            case .recording:
                recordingEnabled = (selectionIndex == 1)
            case .livePlayback:
                livePlaybackEnabled = (selectionIndex == 1)
            }
            openScreen(.setItems)
        case .recordingsList:
            // 選んだデータは操作用のシートで開く。一覧の画面は
            // 残し、シートを閉じたら一覧に戻る。
            pendingAction = .openRecording(recordings[selectionIndex].id)
        case .importFileList:
            // 選んだファイルを取り込む。一覧の画面は残し、
            // 結果は通知で伝える (方式データとフォントデータの
            // 両方を続けて取り込めるように)。
            pendingAction = .importFile(importFiles[selectionIndex].name)
        case .deviceList:
            // 選んだ機器への接続を依頼する。接続の確認が
            // 済むまで一覧の画面は残し、確認できたら画面側が
            // 受信画面へ戻す。違う機器だった場合は一覧へ
            // 戻ったまま、その旨が通知に出る。
            pendingAction = .selectDevice(devices[selectionIndex].id)
        case .quickRecallList:
            let digits = quickRecalls.keys.sorted()
            applyQuickRecall(digits[selectionIndex])
            openScreen(.receive)
        default:
            break
        }
    }

    // MARK: - メモリーフォームの操作

    private func confirmFormItem(_ index: Int) {
        guard memoryForm != nil else { return }
        switch index {
        case 0:
            openScreen(.memoryFormNumber)
        case 1:
            // 周波数は直接入力で編集する。確定先はフォーム。
            startEntry(target: .memoryForm)
        case 2:
            // 方式は選べる範囲で順に切り替える。方式データが
            // 無いときは、切り替えられない理由を通知で伝える。
            if !availableModes.isEmpty {
                let current = memoryForm?.mode
                let next: StreamMode?
                if let current,
                   let position = availableModes.firstIndex(of: current) {
                    next = availableModes[(position + 1) % availableModes.count]
                } else {
                    next = availableModes.first
                }
                memoryForm?.mode = next
            } else {
                setNotice(Self.noPackNotice)
            }
        case 3:
            stepReturnToForm = true
            let current = memoryForm?.stepHz ?? stepHz
            let index = Self.stepOptions.firstIndex { $0.hz == current } ?? 0
            openScreen(.stepSelect, selection: index)
        case 4:
            memoryForm?.pending = .write
            openScreen(.memoryFormConfirm, selection: 0)
        case 5:
            memoryForm?.pending = .delete
            openScreen(.memoryFormConfirm, selection: 0)
        default:
            break
        }
    }

    private func confirmFormPending(_ yes: Bool) {
        guard let form = memoryForm else { return }
        guard yes, let pending = form.pending else {
            openScreen(.memoryForm, selection: form.pending == .delete ? 5 : 4)
            return
        }
        switch pending {
        case .write:
            persistFormWrite()
            let wasEdit = form.isEdit
            let number = form.number
            memoryForm = nil
            if wasEdit {
                operatingMode = .memory
                memoryGroup = .user
                currentChannelNumber = number
                currentPresetIndex = nil
                memoryStepOverride = nil
            } else {
                // 書き込み後は VFO モードに戻る（実機の作法）
                operatingMode = .vfo
            }
            setNotice("メモリー \(String(format: "%03d", number)) に書き込みました")
            openScreen(.receive)
        case .delete:
            memories.removeAll { $0.number == form.number }
            saveMemories()
            if currentChannelNumber == form.number {
                currentChannelNumber = nil
                if operatingMode == .memory {
                    operatingMode = .vfo
                }
            }
            memoryForm = nil
            setNotice("メモリー \(String(format: "%03d", form.number)) を削除しました")
            openScreen(.receive)
        }
    }

    // MARK: - セットモード

    /// セットモードの分類（K10Dongle に意味のあるものだけ）
    private enum PanelSettings {
        static let categories = ["録音", "接続", "方式データ", "確認"]
    }

    /// アプリのバージョン（バンドルの Info.plist から実行時に
    /// 読む。ビルドのたびに CI が CFBundleShortVersionString へ
    /// 実行番号の版を書き込むので、画面に出る値は入れた IPA の
    /// 版と一致する）
    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "不明"
    }

    private var setCategoryIndex = 0
    /// ReceiverView が渡す現在状態（項目の詳細表示に使う）
    @Published var settingsContext = PanelSettingsContext()
    /// 録音データの一覧（1件分）。ReceiverView が保存先から
    /// 写して渡す。
    struct RecordingRow: Equatable {
        var id: String
        var title: String
        var detail: String?
    }
    @Published var recordings: [RecordingRow] = []
    /// アプリ内フォルダのファイル一覧（1件分）。ReceiverView が
    /// フォルダの中身を写して渡す（録音データの一覧と同じ作り）。
    struct ImportFileRow: Equatable {
        var name: String
        var detail: String?
    }
    @Published var importFiles: [ImportFileRow] = []
    /// 接続先の機器の一覧（1件分）。ReceiverView が BLE の
    /// 発見結果を写して渡す（録音データの一覧と同じ作り）。
    struct DeviceRow: Equatable {
        var id: String
        var title: String
        var detail: String?
    }
    @Published var devices: [DeviceRow] = []
    /// 外部への依頼（ReceiverView が実行する）
    @Published private(set) var pendingAction: PanelAction?
    /// 実行結果など、状態行へ一時的に出す文言
    @Published private(set) var notice: String?
    private var noticeAt: Date?

    private struct SettingsItem {
        var title: String
        var detail: String?
        var action: Action
        enum Action {
            case none
            case valueRecording
            case valueLivePlayback
            case panel(PanelAction)
            case sql
            case modeSelect
            case recordings
            case importFiles
        }
    }

    private var settingsItems: [SettingsItem] {
        let context = settingsContext
        switch PanelSettings.categories[setCategoryIndex] {
        case "録音":
            return [
                SettingsItem(title: "録音",
                             detail: recordingEnabled ? "ON" : "OFF",
                             action: .valueRecording),
                SettingsItem(title: "手動録音",
                             detail: context.manualRecording ? "停止する" : "開始する",
                             action: .panel(.toggleManualRecording)),
                SettingsItem(title: "スケルチ",
                             detail: "SQL \(sqlLevel)",
                             action: .sql),
                SettingsItem(title: "録音データ",
                             detail: "\(context.recordingsCount) 件",
                             action: .recordings),
                SettingsItem(title: "ライブ再生",
                             detail: livePlaybackEnabled ? "ON" : "OFF",
                             action: .valueLivePlayback),
            ]
        case "接続":
            return [
                SettingsItem(title: "接続",
                             detail: context.connected ? "切断する" : "接続する",
                             action: .panel(.toggleConnection)),
                SettingsItem(title: "流し",
                             detail: context.streaming ? "停止する" : "開始する",
                             action: .panel(.toggleStreaming)),
                SettingsItem(title: "ドングル解除",
                             detail: nil,
                             action: .panel(.releaseDongleMode)),
                SettingsItem(title: "接続先の選び直し",
                             detail: nil,
                             action: .panel(.reselectDevice)),
                SettingsItem(title: "PC受信",
                             detail: "PCの統合受信アプリ",
                             action: .panel(.openPCReceiver)),
            ]
        case "方式データ":
            // 取り込みの主経路は、ピッカーを通らない「フォルダ
            // から読み込み」(ファイルアプリでアプリ内フォルダへ
            // 入れたファイルを選ぶ) と「K10Dongle で開く」。
            // ファイル選択 (ピッカー) の2項目は予備として残す。
            return [
                SettingsItem(title: "フォルダから読み込み",
                             detail: importFiles.isEmpty
                                ? "ファイルアプリで入れる" : "\(importFiles.count) 件",
                             action: .importFiles),
                SettingsItem(title: "方式の切り替え",
                             detail: modeDisplayName,
                             action: .modeSelect),
                SettingsItem(title: "読み込み",
                             detail: nil,
                             action: .panel(.importPack)),
                SettingsItem(title: "フォントデータ",
                             detail: context.fontName ?? "未読込",
                             action: .panel(.importFont)),
            ]
        default: // 確認
            return [
                SettingsItem(title: "現在の方式データ",
                             detail: context.packName ?? "未読込",
                             action: .none),
                SettingsItem(title: "フォントデータ",
                             detail: context.fontName ?? "未読込",
                             action: .none),
                SettingsItem(title: "接続状態",
                             detail: context.connectionLabel,
                             action: .none),
                SettingsItem(title: "録音データ",
                             detail: "\(context.recordingsCount) 件",
                             action: .none),
                SettingsItem(title: "バージョン",
                             detail: Self.appVersion,
                             action: .none),
                SettingsItem(title: "BLEログ",
                             detail: "書き出し",
                             action: .panel(.exportBLELog)),
            ]
        }
    }

    /// 値の選択画面で、どの設定の値を選んでいるか。
    /// 録音とライブ再生で同じ画面（OFF/ON の2行）を使うため、
    /// 開いた項目側で対象を覚えておく。
    private enum SetValueTarget {
        case recording
        case livePlayback
    }
    private var setValueTarget: SetValueTarget = .recording

    private func confirmSettingsItem(_ index: Int) {
        let items = settingsItems
        guard items.indices.contains(index) else { return }
        switch items[index].action {
        case .none:
            break
        case .valueRecording:
            setValueTarget = .recording
            openScreen(.setValue, selection: recordingEnabled ? 1 : 0)
        case .valueLivePlayback:
            setValueTarget = .livePlayback
            openScreen(.setValue, selection: livePlaybackEnabled ? 1 : 0)
        case .sql:
            sqlReturnToSetItems = true
            openScreen(.sqlAdjust)
        case .modeSelect:
            // 方式データが無くてもジャンル選択は出す（MODE
            // キーと同じ扱い）。
            openScreen(.modeGenre)
        case .recordings:
            openScreen(.recordingsList)
        case .importFiles:
            openScreen(.importFileList)
        case .panel(let action):
            pendingAction = action
            if action == .importPack || action == .importFont
                || action == .exportBLELog || action == .openPCReceiver {
                // ファイル選択や共有シートで開くので、セット
                // モードは抜けてから実行させる。
                openScreen(.receive)
            }
        }
    }

    /// ReceiverView が依頼を実行し終えたら呼ぶ。
    func consumeAction() -> PanelAction? {
        defer { pendingAction = nil }
        return pendingAction
    }

    /// 機器の一覧を開く。選択式スキャンの開始に合わせて
    /// 画面側（ReceiverView）が呼ぶ。
    func presentDeviceList() {
        if screen != .deviceList {
            openScreen(.deviceList)
        }
    }

    /// 機器の一覧を閉じる。候補の接続が始まったときや
    /// スキャンが止まったときに画面側が呼ぶ。
    func dismissDeviceList() {
        if screen == .deviceList {
            openScreen(.receive)
        }
    }

    func setNotice(_ text: String) {
        notice = text
        noticeAt = Date()
    }

    // MARK: - キー入力

    /// FUNC の保持時間の経過と、通知の消去を進める。
    /// 画面側のタイマーから定期的に呼ばれる。
    func tick(now: Date) {
        if funcActive, let at = funcSetAt, now.timeIntervalSince(at) > 5.0 {
            funcActive = false
            funcSetAt = nil
        }
        if let noticeAt, now.timeIntervalSince(noticeAt) > 4.0 {
            notice = nil
            self.noticeAt = nil
        }
    }

    private var funcSetAt: Date?

    private func activateFunc() {
        funcActive = true
        funcSetAt = Date()
    }

    private func clearFunc() {
        funcActive = false
        funcSetAt = nil
    }

    /// 選択画面での数字キー（2=上、8=下、4=左、6=右、5=確定、
    /// 7=戻る、1=抜ける、3/9=ページ送り）
    private func listDigit(_ digit: Int) {
        let count = currentRows.count
        switch digit {
        case 2, 4:
            if count > 0 { selectionIndex = max(0, selectionIndex - 1) }
        case 8, 6:
            if count > 0 { selectionIndex = min(count - 1, selectionIndex + 1) }
        case 3:
            if count > 0 { selectionIndex = max(0, selectionIndex - 5) }
        case 9:
            if count > 0 { selectionIndex = min(count - 1, selectionIndex + 5) }
        case 5:
            confirmSelection()
        case 7:
            goBack()
        case 1:
            exitToReceive()
        default:
            break
        }
    }

    private var isListScreen: Bool {
        switch screen {
        case .receive, .sqlAdjust, .mhzAdjust, .memoryFormNumber:
            return false
        default:
            return true
        }
    }

    /// 値の増減で調整する画面（スケルチ、1MHz、メモリー番号）
    private var isAdjustScreen: Bool {
        switch screen {
        case .sqlAdjust, .mhzAdjust, .memoryFormNumber:
            return true
        default:
            return false
        }
    }

    func pressDigit(_ digit: Int) {
        guard (0...9).contains(digit), !keyLocked else { return }
        if isEnteringFrequency {
            entryInvalid = false
            if entryDotPressed {
                if entryFractionDigits.count < 6 {
                    entryFractionDigits.append(String(digit))
                    if entryFractionDigits.count == 6 {
                        confirmEntry()
                    }
                }
            } else if entryMHzDigits.count < 4 {
                entryMHzDigits.append(String(digit))
            }
            return
        }
        if isListScreen {
            listDigit(digit)
            return
        }
        if isAdjustScreen {
            // 調整画面では、数字キーが値の増減になる
            // （2/4=減、8/6=増。選択画面のカーソルと同じ作法）
            switch digit {
            case 2, 4: adjustValue(by: -1)
            case 8, 6: adjustValue(by: 1)
            default: break
            }
            return
        }
        guard screen == .receive else { return }
        // 受信画面: 直接入力を始める。メモリーモードで数字を
        // 打ったら VFO の入力になる。
        if operatingMode == .memory {
            operatingMode = .vfo
        }
        startEntry(target: .vfo)
        entryMHzDigits = String(digit)
    }

    func pressDigitLong(_ digit: Int) {
        guard (0...9).contains(digit), !keyLocked else { return }
        guard screen == .receive, !isEnteringFrequency else { return }
        if digit == 0 {
            // 0 長押し: クイックリコール一覧
            if !quickRecalls.isEmpty {
                openScreen(.quickRecallList)
            }
            return
        }
        if funcActive {
            // FUNC 点灯中の長押し: クイックリコールを登録する
            quickRecalls[digit] = QuickRecall(
                frequencyHz: frequencyHz,
                modeRaw: availableModes.isEmpty ? "" : selectedMode.rawValue,
                stepHz: effectiveStepHz)
            saveQuickRecalls()
            clearFunc()
            setNotice("クイックリコール \(digit) に登録しました")
        } else if let recall = quickRecalls[digit] {
            applyQuickRecall(digit, recall: recall)
        }
    }

    private func applyQuickRecall(_ digit: Int, recall: QuickRecall? = nil) {
        guard let recall = recall ?? quickRecalls[digit] else { return }
        operatingMode = .vfo
        vfoFrequencyHz = recall.frequencyHz
        stepHz = recall.stepHz
        if let mode = StreamMode(rawValue: recall.modeRaw),
           mode != selectedMode {
            onStreamModeRequested?(mode)
        }
    }

    /// [SKIP（.）] キー。入力中は小数点、それ以外では入力の開始。
    /// スキップ登録はスキャン未実装のため持たない。
    func pressDot() {
        guard !keyLocked else { return }
        if isEnteringFrequency {
            if !entryDotPressed {
                entryDotPressed = true
                entryInvalid = false
            }
            return
        }
        guard screen == .receive else { return }
        if operatingMode == .memory {
            operatingMode = .vfo
        }
        startEntry(target: .vfo)
        entryDotPressed = true
    }

    func pressSet() {
        guard !keyLocked else { return }
        if isEnteringFrequency {
            confirmEntry()
            return
        }
        switch screen {
        case .receive:
            if !funcActive {
                setCategoryIndex = 0
                openScreen(.setCategory)
            }
            // FUNC のあとの SET は F-COUNT で、ドングルでは
            // 相当する情報が得られないため持たない。
        case .sqlAdjust:
            openScreen(sqlReturnToSetItems ? .setItems : .receive)
        case .mhzAdjust:
            confirmMHzAdjust()
            openScreen(.receive)
        case .memoryFormNumber:
            openScreen(.memoryForm, selection: 0)
        default:
            if isListScreen { confirmSelection() }
        }
    }

    /// [SET] 長押し。メモリーモードでは、呼び出し中のチャンネルの
    /// 情報を VFO へ移す（全グループ共通）。
    func pressSetLong() {
        guard !keyLocked else { return }
        guard screen == .receive, operatingMode == .memory,
              let entry = currentEntry else { return }
        vfoFrequencyHz = entry.frequencyHz
        stepHz = entry.stepHz
        operatingMode = .vfo
        currentChannelNumber = nil
        currentPresetIndex = nil
        if let mode = entry.mode, mode != selectedMode {
            onStreamModeRequested?(mode)
        }
        let label = entry.group == .user
            ? "メモリー \(String(format: "%03d", entry.number))"
            : entry.name
        setNotice("\(label) を VFO に移しました")
    }

    func pressMode() {
        guard !keyLocked else { return }
        guard !isEnteringFrequency else { return }
        switch screen {
        case .modeGenre, .modeDetail:
            // 入ったキーが確定を兼ねる
            confirmSelection()
        case .receive:
            if funcActive {
                // FUNC のあとの MODE は通信設定（CONFIG）。
                // 方式ごとの設定値の置き場がまだ無いため持たない。
                return
            }
            // 方式データの有無にかかわらず、ジャンル選択は
            // 必ず出す。方式データが無いときは、詳細画面で
            // 選べる方式が無いことが分かるようにする。
            openScreen(.modeGenre)
        default:
            break
        }
    }

    func pressStep() {
        guard !keyLocked else { return }
        guard !isEnteringFrequency else { return }
        switch screen {
        case .stepSelect:
            confirmSelection()
        case .receive:
            if funcActive {
                // FUNC のあとの STEP: 1MHz ステップ調整
                clearFunc()
                openScreen(.mhzAdjust)
            } else {
                stepReturnToForm = false
                let index = Self.stepOptions.firstIndex {
                    $0.hz == effectiveStepHz
                } ?? 0
                openScreen(.stepSelect, selection: index)
            }
        default:
            break
        }
    }

    /// [STEP] 長押し: オフセットステップの ON/OFF
    func pressStepLong() {
        guard !keyLocked else { return }
        guard screen == .receive, !isEnteringFrequency else { return }
        offsetStepOn.toggle()
    }

    func pressVM() {
        guard !keyLocked else { return }
        guard !isEnteringFrequency else { return }
        switch screen {
        case .memoryKindSelect, .memoryChannelList:
            confirmSelection()
        case .receive:
            if funcActive {
                clearFunc()
                openMemoryForm()
            } else if operatingMode == .vfo {
                // 使用中のグループにチャンネルが無ければ
                // メモリーモードへは移らない
                enterMemoryMode()
            } else {
                operatingMode = .vfo
            }
        default:
            break
        }
    }

    /// [V/M] 長押し。メモリーモードでは種類の選択、
    /// FUNC のあとならクイックメモリー（即登録）。
    func pressVMLong() {
        guard !keyLocked else { return }
        guard screen == .receive, !isEnteringFrequency else { return }
        if funcActive {
            clearFunc()
            guard operatingMode == .vfo else { return }
            let number = smallestFreeNumber
            memories.append(MemoryChannel(
                number: number,
                frequencyHz: vfoFrequencyHz,
                modeRaw: availableModes.isEmpty ? "" : selectedMode.rawValue,
                stepHz: stepHz,
                name: ""))
            memories.sort { $0.number < $1.number }
            saveMemories()
            setNotice("メモリー \(String(format: "%03d", number)) に登録しました")
        } else {
            // グループの選択。メモリーモードでは実機の作法どおり、
            // VFO モードでも開けるようにしているのは、ユーザー
            // グループが空でもプリセットへ辿り着けるようにする
            // ため。
            openScreen(.memoryKindSelect,
                       selection: MemoryGroup.all.firstIndex(of: memoryGroup) ?? 0)
        }
    }

    private func openMemoryForm() {
        if operatingMode == .memory, let entry = currentEntry,
           entry.group == .user,
           let channel = channel(number: entry.number) {
            memoryForm = MemoryForm(
                isEdit: true,
                number: entry.number,
                frequencyHz: channel.frequencyHz,
                mode: StreamMode(rawValue: channel.modeRaw),
                stepHz: channel.stepHz,
                pending: nil)
        } else if operatingMode == .memory, let entry = currentEntry {
            // プリセットを呼び出し中は、その内容を初期値にして
            // 新しいユーザー登録として開く（プリセット自体は
            // 編集できない）。
            memoryForm = MemoryForm(
                isEdit: false,
                number: smallestFreeNumber,
                frequencyHz: entry.frequencyHz,
                mode: entry.mode,
                stepHz: entry.stepHz,
                pending: nil)
        } else {
            memoryForm = MemoryForm(
                isEdit: false,
                number: smallestFreeNumber,
                frequencyHz: vfoFrequencyHz,
                mode: availableModes.isEmpty ? nil : selectedMode,
                stepHz: stepHz,
                pending: nil)
        }
        openScreen(.memoryForm)
    }

    /// [FUNC] 短押し: FUNC 状態の入り切り
    func pressFunc() {
        guard !keyLocked else { return }
        if funcActive {
            clearFunc()
        } else {
            activateFunc()
        }
    }

    /// [FUNC] 長押し: キーロックの入り切り
    func pressFuncLong() {
        keyLocked.toggle()
        if keyLocked {
            clearFunc()
        }
    }

    /// [MONI] を押し始めた。受信画面ではモニター、
    /// 入力中は取り消し、選択画面では戻る。
    func pressMoniDown() {
        if isEnteringFrequency {
            clearEntry()
            return
        }
        switch screen {
        case .receive:
            if keyLocked {
                monitorHeld = true
            } else if funcActive {
                // FUNC のあとの MONI: スケルチ設定
                clearFunc()
                sqlReturnToSetItems = false
                openScreen(.sqlAdjust)
            } else {
                monitorHeld = true
            }
        case .mhzAdjust:
            confirmMHzAdjust()
            openScreen(.receive)
        case .sqlAdjust:
            openScreen(sqlReturnToSetItems ? .setItems : .receive)
        case .memoryFormNumber:
            openScreen(.memoryForm, selection: 0)
        default:
            if isListScreen { goBack() }
        }
    }

    /// [MONI] を離した。モニターを終える。
    func pressMoniUp() {
        monitorHeld = false
    }

    // MARK: - 調整画面での値の増減

    /// 調整画面（スケルチ、1MHz、メモリー番号）での値の増減。
    /// 数字キー（2/4=減、8/6=増）から pressDigit 経由で呼ばれる。
    /// ダイヤルボタンからも同じ画面を調整できる（dial を参照）。
    private func adjustValue(by delta: Int) {
        guard delta != 0, !keyLocked, !isEnteringFrequency else { return }
        switch screen {
        case .sqlAdjust:
            sqlLevel = min(max(sqlLevel + delta, 0), 32)
            saveSettings()
        case .mhzAdjust:
            let next = vfoFrequencyHz + Double(delta) * 1_000_000
            vfoFrequencyHz = min(max(next, 18_000_000), 1_160_000_000)
        case .memoryFormNumber:
            if let form = memoryForm {
                memoryForm?.number = min(max(form.number + delta, 1), 999)
            }
        default:
            break
        }
    }

    // MARK: - ダイヤルボタン

    /// ダイヤルボタン（画面下の左右独立したボタン）からの
    /// ステップ操作。プラスが時計回り（右ボタン）。
    /// 働きは DJ-X100 の上ダイヤルの仕様どおり：受信画面では
    /// ステップ幅で周波数が動き（FUNC 中は10倍ステップ）、
    /// メモリーモードではチャンネル送り、選択画面ではカーソル
    /// 移動、調整画面では値の増減になる。
    func dial(_ clicks: Int) {
        guard clicks != 0, !keyLocked, !isEnteringFrequency else { return }
        switch screen {
        case .receive:
            if operatingMode == .vfo {
                let factor = funcActive ? 10.0 : 1.0
                let next = vfoFrequencyHz + Double(clicks) * stepHz * factor
                let clamped = min(max(next, 18_000_000), 1_160_000_000)
                if clamped != vfoFrequencyHz {
                    vfoFrequencyHz = clamped
                    onFrequencyChangeRequested?(clamped)
                }
            } else {
                moveChannel(by: clicks * (funcActive ? 10 : 1))
            }
        case .sqlAdjust:
            sqlLevel = min(max(sqlLevel + clicks, 0), 32)
            saveSettings()
        case .mhzAdjust:
            let next = vfoFrequencyHz + Double(clicks) * 1_000_000
            vfoFrequencyHz = min(max(next, 18_000_000), 1_160_000_000)
        case .memoryFormNumber:
            if let form = memoryForm {
                memoryForm?.number = min(max(form.number + clicks, 1), 999)
            }
        default:
            if isListScreen {
                let count = currentRows.count
                if count > 0 {
                    selectionIndex = min(max(selectionIndex + clicks, 0), count - 1)
                }
            }
        }
    }

    /// メモリーモードでのチャンネル送り。使用中のグループの
    /// チャンネルの並びを循環する。
    private func moveChannel(by delta: Int) {
        switch memoryGroup {
        case .user:
            guard !memories.isEmpty else { return }
            let numbers = memories.map(\.number)
            let current = currentChannelNumber.flatMap {
                numbers.firstIndex(of: $0)
            } ?? 0
            var next = (current + delta) % numbers.count
            if next < 0 { next += numbers.count }
            recallChannel(numbers[next])
        default:
            let list = MemoryPresets.channels(for: memoryGroup)
            guard !list.isEmpty else { return }
            let current = currentPresetIndex ?? 0
            var next = (current + delta) % list.count
            if next < 0 { next += list.count }
            recallPreset(group: memoryGroup, index: next)
        }
    }

    // MARK: - 1MHz ステップ調整

    private func confirmMHzAdjust() {
        // 調整はキーを押した時点で周波数へ反映済み。確定は画面を
        // 閉じるだけ（実機では MONI で確定する作法）。
    }

    // MARK: - 保存（アプリ内の設定とメモリー）

    private static let memoriesKey = "k10dongle.memories.v1"
    private static let quickRecallsKey = "k10dongle.quickrecalls.v1"
    private static let recordingKey = "k10dongle.recordingEnabled.v1"
    private static let livePlaybackKey = "k10dongle.livePlaybackEnabled.v1"
    private static let sqlKey = "k10dongle.sqlLevel.v1"

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.memoriesKey),
           let decoded = try? JSONDecoder().decode([MemoryChannel].self, from: data) {
            memories = decoded.sorted { $0.number < $1.number }
        }
        if let data = defaults.data(forKey: Self.quickRecallsKey),
           let decoded = try? JSONDecoder().decode([Int: QuickRecall].self, from: data) {
            quickRecalls = decoded
        }
        // 設定値は、代入より前に全部読み出しておく。
        // ラッパー付きのプロパティは init の中の代入でも
        // didSet（saveSettings）が動くため、項目ごとに
        // 読んで代入する進め方だと、まだ読み込んでいない
        // 項目の保存値が初期値で上書きされてしまう。
        let storedRecording = defaults.object(forKey: Self.recordingKey) != nil
            ? defaults.bool(forKey: Self.recordingKey) : nil
        let storedLivePlayback = defaults.object(forKey: Self.livePlaybackKey) != nil
            ? defaults.bool(forKey: Self.livePlaybackKey) : nil
        let storedSql = defaults.object(forKey: Self.sqlKey) != nil
            ? defaults.integer(forKey: Self.sqlKey) : nil
        if let storedSql {
            sqlLevel = min(max(storedSql, 0), 32)
        }
        if let storedRecording {
            recordingEnabled = storedRecording
        }
        if let storedLivePlayback {
            livePlaybackEnabled = storedLivePlayback
        }
    }

    private func saveMemories() {
        if let data = try? JSONEncoder().encode(memories) {
            UserDefaults.standard.set(data, forKey: Self.memoriesKey)
        }
    }

    private func saveQuickRecalls() {
        if let data = try? JSONEncoder().encode(quickRecalls) {
            UserDefaults.standard.set(data, forKey: Self.quickRecallsKey)
        }
    }

    private func saveSettings() {
        UserDefaults.standard.set(recordingEnabled, forKey: Self.recordingKey)
        UserDefaults.standard.set(livePlaybackEnabled, forKey: Self.livePlaybackKey)
        UserDefaults.standard.set(sqlLevel, forKey: Self.sqlKey)
    }
}
