import SwiftUI

/// DJ-X100 などハンディ受信機の前面パネルに寄せたメイン画面。
/// カードの積み重ねではなく、1枚のパネルとして組む。
/// 並びは「表示部 → 機能キー → 情報表示欄 → キー部（テンキー）」。
/// 画面の高さの余りは情報表示欄が伸びて受け持つので、空白はできない。
///
/// 余白と角丸の基準:
/// - 外側の余白 16、節の間隔 12、キーの間隔 8
/// - 角丸はパネル 16、表示部 10、キー 10 でそろえる
struct ReceiverView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
    @EnvironmentObject private var streamController: StreamController
    @EnvironmentObject private var streamReceiver: StreamReceiver
    @ObservedObject var recorder: SessionRecorder
    var onShowSessions: () -> Void

    // パネルの色。前面パネルらしく、画面全体で固定の濃色にする。
    private let bodyColor = Color(red: 0.07, green: 0.07, blue: 0.08)
    private let displayColor = Color(red: 0.10, green: 0.11, blue: 0.12)
    private let keyColor = Color(red: 0.16, green: 0.16, blue: 0.18)
    private let selectedKeyColor = Color(red: 0.16, green: 0.36, blue: 0.55)
    private let entryColor = Color(red: 1.0, green: 0.72, blue: 0.25)

    var body: some View {
        ZStack {
            bodyColor.ignoresSafeArea()
            VStack(spacing: 12) {
                displaySection
                functionKeyRow
                infoSection
                keypadSection
            }
            .padding(16)
        }
    }

    // MARK: - 表示部

    private var displaySection: some View {
        VStack(spacing: 8) {
            // 状態行: 接続状態と方式名（方式名は読み込まれているときだけ出す）
            HStack(spacing: 8) {
                Circle()
                    .fill(connectionColor)
                    .frame(width: 9, height: 9)
                Text(bleManager.connectionState.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                if let modeName {
                    Text(modeName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(white: 0.65))
                }
            }

            // 同調の出どころと RSSI
            HStack {
                Text(tuningLabel)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Text(rssiText)
                    .font(.subheadline)
                    .foregroundStyle(Color(white: 0.65))
            }

            // 周波数。入力中は入力中の数字を琥珀色で出す
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Spacer()
                Text(receiverState.isEnteringFrequency ? receiverState.entryText : receiverState.frequencyText)
                    .font(.system(size: 52, weight: .semibold, design: .monospaced))
                    .foregroundStyle(receiverState.isEnteringFrequency ? entryColor : .white)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                Text("MHz")
                    .font(.headline)
                    .foregroundStyle(Color(white: 0.65))
            }

            // Sメーター
            HStack(spacing: 8) {
                Text("S")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                HStack(spacing: 3) {
                    ForEach(0..<12, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(segmentColor(index))
                            .frame(height: 12)
                    }
                }
            }

            // 受信・保存と直接入力の状態行（バイト数などの数値は情報表示欄へ出す）
            if streamController.isStreaming || recorder.isRecording
                || streamReceiver.triggerArmed || receiverState.isEnteringFrequency {
                HStack(spacing: 8) {
                    if streamController.isStreaming {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 8, height: 8)
                        Text("受信中")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                    if recorder.isRecording {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                        Text("保存中")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    if streamReceiver.triggerArmed && !streamReceiver.triggerInSegment {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 8, height: 8)
                        Text("トリガー待機")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    if receiverState.isEnteringFrequency {
                        Text("ENT: 確定 / CLR: 消去")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(entryColor)
                    }
                }
            }
        }
        .padding(12)
        .background(displayColor, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(white: 0.25), lineWidth: 1))
    }

    private var tuningLabel: String {
        switch receiverState.tuningSource {
        case .vfo:
            return "VFO"
        case .memory:
            return String(format: "MEM %03d", receiverState.memoryChannel)
        }
    }

    private var modeName: String? {
        packStore.effectiveDisplayName
    }

    private var rssiText: String {
        if let rssi = bleManager.lastRSSI {
            return "\(rssi) dBm"
        }
        return "-- dBm"
    }

    private func segmentColor(_ index: Int) -> Color {
        // 仮表示: RSSI を -100〜-40 dBm で線形に割り当てる。実値の換算は後段で差し替える。
        let level: Double
        if let rssi = bleManager.lastRSSI {
            level = min(max((Double(rssi) + 100) / 60, 0), 1)
        } else {
            level = 0
        }
        let threshold = Double(index + 1) / 12.0
        guard level >= threshold else { return Color(white: 0.22) }
        return index >= 9 ? .red : .green
    }

    private var connectionColor: Color {
        switch bleManager.connectionState {
        case .subscribed: return .green
        case .connected, .connecting, .scanning: return .orange
        default: return Color(white: 0.4)
        }
    }

    // MARK: - 機能キー（表示部の下の1段）

    private var functionKeyRow: some View {
        HStack(spacing: 8) {
            functionKey(title: connectionKeyTitle) {
                switch bleManager.connectionState {
                case .idle, .bluetoothUnavailable:
                    bleManager.startScan()
                case .scanning:
                    bleManager.stopScan()
                default:
                    bleManager.disconnect()
                }
            }
            // 本体からのシンボル列の流しの開始・停止。
            // 接続キー（機器を探す操作）とは役割が違うので、文言を分ける。
            functionKey(
                title: streamController.wantsStreaming || streamController.isStreaming
                    ? "受信停止" : "受信開始",
                isEnabled: bleManager.connectionState == .subscribed
            ) {
                if streamController.wantsStreaming || streamController.isStreaming {
                    streamController.stopStreaming()
                } else {
                    streamController.startStreaming()
                }
            }
            functionKey(title: recorder.isRecording ? "保存停止" : "保存開始") {
                if recorder.isRecording {
                    // トリガー保存のセッションを開いている最中は、
                    // 閉じて待機もやめる。
                    if streamReceiver.triggerInSegment {
                        streamReceiver.disarmTrigger()
                    } else {
                        recorder.stop()
                    }
                } else {
                    // 手動の保存を始めるときは、トリガーの待機を
                    // やめて手動（全部録る）を優先する。
                    if streamReceiver.triggerArmed {
                        streamReceiver.disarmTrigger()
                    }
                    try? recorder.start(
                        modeName: packStore.effectiveDisplayName,
                        frequencyHz: receiverState.frequencyHz,
                        modeId: packStore.effectiveModeId,
                        symbolRateHz: packStore.currentPack?.symbolRateHz,
                        recordSymbolDetail: packStore.selectedMode == .t98
                            && packStore.currentPack?.t98 != nil)
                }
            }
            // 信号トリガー保存の待機の入り切り。同期語が一致したら
            // 自動で保存が始まり、途絶えたら閉じる。方式データが
            // 無いときと、手動の保存中は押せない。
            functionKey(
                title: "トリガー",
                isEnabled: packStore.currentPack != nil
                    && !(recorder.isRecording && !streamReceiver.triggerInSegment),
                isSelected: streamReceiver.triggerArmed
            ) {
                if streamReceiver.triggerArmed {
                    streamReceiver.disarmTrigger()
                } else {
                    streamReceiver.armTrigger()
                }
            }
            functionKey(title: "セッション") { onShowSessions() }
        }
    }

    private var connectionKeyTitle: String {
        switch bleManager.connectionState {
        case .idle, .bluetoothUnavailable: return "スキャン"
        case .scanning: return "停止"
        default: return "切断"
        }
    }

    private func functionKey(
        title: String,
        isEnabled: Bool = true,
        isSelected: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
        }
        .buttonStyle(PanelKeyStyle(background: isSelected ? selectedKeyColor : keyColor))
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
    }

    // MARK: - 情報表示欄（表示部の続き。残りの高さはここが受け持つ）

    /// 受信に関する情報を出す欄。方式の詳細、接続の詳細、本体の取り込み状態
    /// （種別723の応答から）、受信・保存のバイト数と、シンボル列を受けている
    /// 間はその受け具合（受信枠、欠け、取りこぼし、CRC不一致）を出す。
    /// 将来は復号で得た情報（ID やコールサインなど）もここの行として増える前提で、
    /// 行を上から積む形にしてある。画面の高さの余りはこの欄が伸びて受け、
    /// 小さい画面では縮むので、空白やはみ出しは出ない。
    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            infoRow(label: "方式", value: modeName ?? "未設定")
            // 方式データに T61 と T98 の両方の節があるときだけ、
            // 流すモードの切り替えを出す。節が1つしか無いときは
            // そのモードに固定で、切り替えは出さない。
            if packStore.availableModes.count > 1 {
                HStack(spacing: 8) {
                    Text("モード")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(white: 0.55))
                        .frame(width: 72, alignment: .leading)
                    Picker("モード", selection: modeSelectionBinding) {
                        ForEach(packStore.availableModes, id: \.self) { mode in
                            Text(mode.shortName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            if let pack = packStore.currentPack {
                infoRow(label: "取り込み", value: "\(pack.captureRateHz) Hz")
                infoRow(label: "チャンネル幅", value: "\(pack.channelWidthHz) Hz")
                infoRow(label: "シンボル", value: "\(pack.symbolRateHz) Hz")
            }
            infoRow(label: "接続", value: connectionDetailText)
            if streamController.lastStatusFlag != nil || streamController.wantsStreaming
                || streamController.isStreaming {
                infoRow(label: "本体", value: deviceStateText)
            }
            infoRow(label: "受信", value: "\(bleManager.receivedByteCount) byte")
            infoRow(label: "保存", value: "\(recorder.recordedByteCount) byte")
            if streamReceiver.triggerArmed {
                infoRow(label: "トリガー",
                        value: streamReceiver.triggerInSegment ? "保存中" : "待機中")
            }
            if streamReceiver.framesReceived > 0 || streamController.isStreaming
                || streamController.wantsStreaming {
                infoRow(label: "受信枠", value: "\(streamReceiver.framesReceived) 枠")
                infoRow(label: "シンボル", value: "\(streamReceiver.totalSymbols)")
                infoRow(label: "枠の欠け", value: "\(streamReceiver.bleLostFrames) 枠")
                infoRow(label: "取りこぼし", value: "\(streamReceiver.deviceDroppedSymbols)")
                infoRow(label: "CRC不一致", value: "\(streamReceiver.crcFailures) 件")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(displayColor, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(white: 0.25), lineWidth: 1))
    }

    /// モード切り替えの Picker 用。選ぶ操作は ParameterPackStore
    /// 側で検証する（選べないモードは無視される）。
    private var modeSelectionBinding: Binding<StreamMode> {
        Binding(
            get: { packStore.selectedMode },
            set: { packStore.selectMode($0) })
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(white: 0.55))
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer()
        }
    }

    /// 種別723の応答フラグから見た、本体の取り込み状態。
    private var deviceStateText: String {
        guard let flag = streamController.lastStatusFlag else { return "未確認" }
        return flag != 0 ? "取り込み中" : "停止中"
    }

    private var connectionDetailText: String {
        if let rssi = bleManager.lastRSSI {
            return "\(bleManager.connectionState.label)（\(rssi) dBm）"
        }
        return bleManager.connectionState.label
    }

    // MARK: - キー部（テンキー）

    private var keypadSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                modeKey(title: "VFO", source: .vfo)
                modeKey(title: "MEM", source: .memory)
                padKey(title: "CH-", sublabel: nil) { changeChannel(by: -1) }
                padKey(title: "CH+", sublabel: nil) { changeChannel(by: 1) }
            }
            ForEach([[1, 2, 3], [4, 5, 6], [7, 8, 9]], id: \.self) { row in
                HStack(spacing: 8) {
                    ForEach(row, id: \.self) { digit in
                        padKey(title: "\(digit)", sublabel: nil) {
                            receiverState.inputDigit(digit)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                // CLR: 短押しで1文字消し、長押しで入力の取り消し
                padKey(title: "CLR", sublabel: "消去") {
                    receiverState.deleteEntryDigit()
                }
                .simultaneousGesture(
                    LongPressGesture().onEnded { _ in receiverState.cancelEntry() })
                padKey(title: "0", sublabel: nil) {
                    receiverState.inputDigit(0)
                }
                padKey(title: "ENT", sublabel: "確定", background: selectedKeyColor) {
                    receiverState.commitEntry()
                }
            }
        }
    }

    private func modeKey(title: String, source: ReceiverState.TuningSource) -> some View {
        padKey(
            title: title,
            sublabel: nil,
            background: receiverState.tuningSource == source ? selectedKeyColor : keyColor
        ) {
            receiverState.tuningSource = source
        }
    }

    private func changeChannel(by delta: Int) {
        receiverState.tuningSource = .memory
        receiverState.memoryChannel = min(max(receiverState.memoryChannel + delta, 1), 99)
    }

    private func padKey(
        title: String,
        sublabel: String?,
        background: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let sublabel {
                    Text(sublabel)
                        .font(.caption2)
                        .foregroundStyle(Color(white: 0.7))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
        }
        .buttonStyle(PanelKeyStyle(background: background ?? keyColor))
    }
}

/// 前面パネルのキーの見た目。角丸 10 でそろえ、押した間だけ暗くする。
private struct PanelKeyStyle: ButtonStyle {
    var background: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                background.opacity(configuration.isPressed ? 0.55 : 1),
                in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
