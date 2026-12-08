import SwiftUI
import UniformTypeIdentifiers

/// DJ-X100 の前面パネルに倣ったメイン画面。
///
/// 構成は実機にそろえる: 左端に側面キー（MONI、FUNC）の縦長キー、
/// その右に表示部（LCD 320×240 の基本表示の再現）と
/// 4列×4行のキー部。表示部の右端には上ダイヤルの置き換えとして
/// 縦ドラッグの領域を置く。SCAN の位置は、スキャンの実装方式が
/// 決まるまで空きにする（押しても動かないキーは置かない）。
///
/// 操作の状態と遷移は ReceiverState が持ち、この画面は状態を
/// 描いてキーの入力を渡すだけにする。設定類は前面に出さず、
/// [SET] キーから入るセットモード（表示部の中に階層で描く）に
/// 集約する。録音データの一覧と方式データの読み込みは、
/// セットモードの項目からシートとファイル選択で開く。
struct ReceiverView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
    @EnvironmentObject private var streamController: StreamController
    @EnvironmentObject private var streamReceiver: StreamReceiver
    @ObservedObject var recorder: SessionRecorder
    @State private var showingRecordings = false
    @State private var importingPack = false

    private let bodyColor = Color(red: 0.07, green: 0.07, blue: 0.08)
    private let keyColor = Color(red: 0.16, green: 0.16, blue: 0.18)
    private let selectedKeyColor = Color(red: 0.16, green: 0.36, blue: 0.55)
    private let lcdBackground = Color(red: 0.02, green: 0.02, blue: 0.03)

    private let tickTimer = Timer.publish(
        every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            bodyColor.ignoresSafeArea()
            HStack(alignment: .top, spacing: 10) {
                sideKeyColumn
                VStack(spacing: 10) {
                    lcdSection
                    keypadSection
                }
            }
            .padding(14)
        }
        .sheet(isPresented: $showingRecordings) {
            SessionListView(recorder: recorder)
        }
        .fileImporter(
            isPresented: $importingPack,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                packStore.importPack(from: url)
            }
            updateSettingsContext()
        }
        .onReceive(tickTimer) { now in
            receiverState.tick(now: now)
        }
        .onAppear {
            updateSettingsContext()
        }
        .onChange(of: bleManager.connectionState) { _, _ in
            updateSettingsContext()
        }
        .onChange(of: streamController.isStreaming) { _, _ in
            updateSettingsContext()
        }
        .onChange(of: recorder.isRecording) { _, _ in
            updateSettingsContext()
        }
        .onChange(of: showingRecordings) { _, showing in
            if !showing { updateSettingsContext() }
        }
        .onChange(of: receiverState.pendingAction) { _, action in
            guard let action else { return }
            execute(action)
            receiverState.consumeAction()
        }
    }

    // MARK: - セットモードの項目の実行

    private func execute(_ action: PanelAction) {
        switch action {
        case .openRecordings:
            showingRecordings = true
        case .importPack:
            importingPack = true
        case .toggleConnection:
            switch bleManager.connectionState {
            case .idle, .bluetoothUnavailable:
                bleManager.startScan()
            case .scanning:
                bleManager.stopScan()
            default:
                bleManager.disconnect()
            }
        case .toggleStreaming:
            if streamController.wantsStreaming || streamController.isStreaming {
                streamController.stopStreaming()
            } else {
                streamController.startStreaming()
            }
        case .toggleManualRecording:
            if recorder.isRecording {
                if streamReceiver.triggerInSegment {
                    streamReceiver.disarmTrigger()
                } else {
                    recorder.stop()
                }
            } else {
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
        case .releaseDongleMode:
            streamController.releaseDongleMode()
            receiverState.setNotice("ドングル解除を送りました")
        }
        updateSettingsContext()
    }

    private func updateSettingsContext() {
        receiverState.settingsContext = PanelSettingsContext(
            connected: bleManager.connectionState == .subscribed,
            connectionLabel: bleManager.connectionState.label,
            streaming: streamController.isStreaming
                || streamController.wantsStreaming,
            manualRecording: recorder.isRecording
                && recorder.currentRecordKind == "manual",
            packName: packStore.currentPack?.displayName,
            recordingsCount: SessionStore.list().count)
    }

    // MARK: - 側面キー（MONI、FUNC）

    private var sideKeyColumn: some View {
        VStack(spacing: 10) {
            PanelKey(
                title: "MONI",
                subtitle: "SQL",
                height: 120,
                isActive: receiverState.monitorHeld,
                onPressDown: { receiverState.pressMoniDown() },
                onPressUp: { receiverState.pressMoniUp() }
            )
            PanelKey(
                title: "FUNC",
                subtitle: "LOCK",
                height: 120,
                isActive: receiverState.funcActive || receiverState.keyLocked,
                onTap: { receiverState.pressFunc() },
                onLongPress: { receiverState.pressFuncLong() }
            )
            Spacer()
        }
        .frame(width: 44)
    }

    // MARK: - 表示部（LCD）

    private var lcdSection: some View {
        ZStack(alignment: .trailing) {
            RoundedRectangle(cornerRadius: 6)
                .fill(lcdBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(white: 0.3), lineWidth: 1))
            Group {
                if receiverState.screen == .receive
                    && !receiverState.isEnteringFrequency {
                    receiveDisplay
                } else if receiverState.isEnteringFrequency {
                    entryDisplay
                } else {
                    listDisplay
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .padding(.trailing, 30)
            dialStrip
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
    }

    /// 上ダイヤルの置き換え。表示部右端の縦ドラッグ領域。
    /// 上下のドラッグ量に応じてクリック相当の変化を発生させる。
    private var dialStrip: some View {
        VStack(spacing: 2) {
            Image(systemName: "chevron.up")
                .font(.system(size: 11, weight: .bold))
            Text("DIAL")
                .font(.system(size: 8, weight: .semibold))
                .rotationEffect(.degrees(90))
                .frame(width: 10, height: 34)
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .bold))
        }
        .foregroundStyle(Color(white: 0.55))
        .frame(width: 30)
        .frame(maxHeight: .infinity)
        .background(Color(white: 0.10))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    dialDragChanged(value.translation.height)
                }
                .onEnded { _ in dialDragRemainder = 0 }
        )
        .onTapGesture { receiverState.dial(1) }
    }

    @State private var dialDragRemainder: CGFloat = 0

    private func dialDragChanged(_ translation: CGFloat) {
        // ドラッグの累積からクリック数を出す。上方向が時計回り。
        let total = -translation
        let clicks = Int((total - dialDragRemainder) / 26)
        if clicks != 0 {
            dialDragRemainder += CGFloat(clicks) * 26
            receiverState.dial(clicks)
        }
    }

    // 基本表示
    private var receiveDisplay: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 最上段: 運用モード、FUNC、ロック、接続状態
            HStack(spacing: 8) {
                Text(receiverState.operatingMode == .memory ? "MEM" : "VFO")
                    .font(.system(size: 17, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .overlay(Rectangle().stroke(Color.white, lineWidth: 1))
                if receiverState.funcActive {
                    Text("FUNC")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4)
                        .background(Color.white)
                }
                if receiverState.keyLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                }
                Spacer()
                // 実機のバッテリーアイコンの位置に、接続状態を出す
                HStack(spacing: 4) {
                    Circle()
                        .fill(connectionColor)
                        .frame(width: 8, height: 8)
                    Text(bleManager.connectionState == .subscribed ? "BLE" : "---")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                }
            }
            // MODE / STEP の行
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("MODE")
                        .lcdLabel()
                    Text(receiverState.modeDisplayName)
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                HStack(spacing: 6) {
                    Text("STEP")
                        .lcdLabel()
                    Text(ReceiverState.stepText(receiverState.effectiveStepHz))
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                if receiverState.offsetStepOn {
                    Text("OFFSET STEP")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                Spacer()
                if receiverState.operatingMode == .memory,
                   let number = receiverState.currentChannelNumber {
                    Text(String(format: "%03d", number))
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                }
            }
            // ネーム表示（メモリーネーム）
            Text(receiverState.currentMemoryName ?? " ")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color(white: 0.75))
                .lineLimit(1)
            // 周波数表示
            frequencyRow(hz: receiverState.frequencyHz)
            // BUSY と S メーター
            HStack(spacing: 10) {
                busyIndicator
                HStack(spacing: 2) {
                    ForEach(0..<12, id: \.self) { index in
                        Rectangle()
                            .fill(segmentColor(index))
                            .frame(width: 9, height: 11)
                    }
                }
                Spacer()
            }
            Spacer(minLength: 0)
            // 左下: 状態・信号情報
            HStack(spacing: 8) {
                Text(statusLine)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(white: 0.8))
                    .lineLimit(1)
                Spacer()
                if streamReceiver.framesReceived > 0 {
                    Text("枠 \(streamReceiver.framesReceived) 欠け \(streamReceiver.bleLostFrames) CRC \(streamReceiver.crcFailures)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color(white: 0.55))
                        .lineLimit(1)
                }
            }
        }
    }

    private func frequencyRow(hz: Double) -> some View {
        let parts = ReceiverState.frequencyParts(hz)
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Spacer()
            Text(parts.integer)
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text(".")
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text(parts.fractionHigh)
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text(parts.fractionLow)
                .font(.system(size: 26, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text("MHz")
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    private var busyIndicator: some View {
        Group {
            if streamReceiver.syncLocked {
                Text("BUSY")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4)
                    .background(Color.white)
            } else {
                Text("BUSY")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(streamReceiver.signalPresent
                        ? .white : Color(white: 0.45))
                    .padding(.horizontal, 4)
                    .overlay(Rectangle().stroke(
                        streamReceiver.signalPresent
                            ? Color.white : Color(white: 0.45),
                        lineWidth: 1))
            }
        }
    }

    private func segmentColor(_ index: Int) -> Color {
        let threshold = Double(index + 1) / 12.0
        return streamReceiver.signalLevel >= threshold
            ? .white : Color(white: 0.25)
    }

    private var connectionColor: Color {
        switch bleManager.connectionState {
        case .subscribed: return .green
        case .connected, .connecting, .scanning: return .orange
        default: return Color(white: 0.4)
        }
    }

    /// 左下の状態・信号情報の行。通知、録音、トリガー、受信の
    /// 順に優先して出す。
    private var statusLine: String {
        if let notice = receiverState.notice {
            return notice
        }
        var parts: [String] = []
        if recorder.isRecording {
            parts.append(recorder.currentRecordKind == "signal" ? "●自動録音中" : "●録音中")
        } else if streamReceiver.triggerArmed {
            parts.append("トリガー待機")
        }
        if streamController.isStreaming {
            parts.append("受信中")
        }
        if receiverState.monitorHeld {
            parts.append("MONI")
        }
        if receiverState.operatingMode == .memory {
            parts.append("SQL \(receiverState.sqlLevel)")
        }
        return parts.isEmpty ? " " : parts.joined(separator: " ")
    }

    // 直接入力中の表示
    private var entryDisplay: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(receiverState.entryTargetIsForm ? "メモリー書込" : "VFO")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                Spacer()
                Text("周波数入力")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(white: 0.7))
            }
            Spacer()
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Spacer()
                Text(receiverState.entryMHzDigits.isEmpty
                    ? "0" : receiverState.entryMHzDigits)
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                Text(".")
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .foregroundStyle(receiverState.entryDotPressed
                        ? .white : Color(white: 0.4))
                Text(entryFractionDisplay)
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                Text("MHz")
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            Spacer()
            Text(receiverState.entryInvalid
                ? "受信できない周波数です"
                : "SET: 確定 / MONI: 取り消し")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(receiverState.entryInvalid
                    ? Color(red: 1.0, green: 0.45, blue: 0.45)
                    : Color(white: 0.8))
        }
    }

    /// 入力中の小数部。打った桁の後ろは "-" で示す。
    private var entryFractionDisplay: String {
        let typed = receiverState.entryFractionDigits
        return typed + String(repeating: "-", count: max(0, 6 - typed.count))
    }

    // 選択画面・セットモードの表示
    private var listDisplay: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(screenTitle)
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                if receiverState.funcActive {
                    Text("FUNC")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 3)
                        .background(Color.white)
                }
                Spacer()
                Text(screenHint)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color(white: 0.6))
            }
            Rectangle()
                .fill(Color(white: 0.35))
                .frame(height: 1)
            if receiverState.screen == .sqlAdjust {
                sqlDisplay
            } else if receiverState.screen == .mhzAdjust {
                mhzDisplay
            } else if receiverState.screen == .memoryFormNumber {
                numberDisplay
            } else {
                rowsDisplay
            }
            Spacer(minLength: 0)
            if let notice = receiverState.notice {
                Text(notice)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(white: 0.8))
                    .lineLimit(1)
            }
        }
    }

    private var rowsDisplay: some View {
        let rows = receiverState.currentRows
        let selection = receiverState.selectionIndex
        // 表示できる行数に合わせて、選択行が見える範囲を出す
        let visibleCount = 6
        let start = min(max(0, selection - visibleCount + 1),
                        max(0, rows.count - visibleCount))
        return VStack(alignment: .leading, spacing: 5) {
            if rows.isEmpty {
                Text("（なし）")
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(Color(white: 0.6))
            }
            ForEach(Array(rows.enumerated()).dropFirst(start).prefix(visibleCount),
                    id: \.offset) { index, row in
                HStack(spacing: 8) {
                    Text(index == selection ? ">" : " ")
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                    Text(row.title)
                        .font(.system(size: 15, design: .monospaced))
                        .foregroundStyle(.white)
                    Spacer()
                    if let detail = row.detail {
                        Text(detail)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Color(white: 0.75))
                    }
                }
            }
        }
    }

    private var sqlDisplay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SQL \(receiverState.sqlLevel)")
                .font(.system(size: 22, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            HStack(spacing: 2) {
                ForEach(0..<16, id: \.self) { index in
                    Rectangle()
                        .fill(receiverState.sqlLevel * 16 / 33 > index
                            ? Color.white : Color(white: 0.25))
                        .frame(height: 12)
                }
            }
            Text("ダイヤルで調整 / MONI: 戻る")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color(white: 0.7))
        }
    }

    private var mhzDisplay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("1MHz ステップ")
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Color(white: 0.8))
            frequencyRow(hz: receiverState.vfoFrequencyHz)
            Text("ダイヤルで調整 / MONI: 確定")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color(white: 0.7))
        }
    }

    private var numberDisplay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("メモリー番号")
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Color(white: 0.8))
            Text(String(format: "%03d", receiverState.memoryForm?.number ?? 0))
                .font(.system(size: 40, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text("ダイヤルで変更 / SET: 戻る")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color(white: 0.7))
        }
    }

    private var screenTitle: String {
        switch receiverState.screen {
        case .receive: return ""
        case .modeGenre: return "MODE"
        case .modeDetail: return "MODE"
        case .stepSelect: return "STEP"
        case .memoryKindSelect: return "メモリー"
        case .memoryForm:
            return receiverState.memoryForm?.isEdit == true ? "EDIT" : "WRITE"
        case .memoryFormNumber: return "WRITE"
        case .memoryFormConfirm:
            return receiverState.memoryForm?.pending == .delete ? "削除" : "書込"
        case .setCategory, .setItems, .setValue: return "SETTING"
        case .sqlAdjust: return "スケルチ"
        case .mhzAdjust: return "MHz"
        case .quickRecallList: return "クイックリコール"
        }
    }

    private var screenHint: String {
        switch receiverState.screen {
        case .setCategory, .setItems, .setValue:
            return "SET: 進む / MONI: 戻る"
        default:
            return "MONI: 戻る"
        }
    }

    // MARK: - キー部（4列×4行）

    private var keypadSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                digitKey(1)
                digitKey(2)
                digitKey(3)
                PanelKey(title: "MODE", subtitle: "CONFIG",
                         background: keyBackground) {
                    receiverState.pressMode()
                }
            }
            HStack(spacing: 8) {
                digitKey(4)
                digitKey(5)
                digitKey(6)
                PanelKey(title: "STEP", subtitle: "MHz",
                         background: keyBackground) {
                    receiverState.pressStep()
                } onLongPress: {
                    receiverState.pressStepLong()
                }
            }
            HStack(spacing: 8) {
                digitKey(7)
                digitKey(8)
                digitKey(9)
                PanelKey(
                    title: "V/M", subtitle: "MW",
                    background: receiverState.operatingMode == .memory
                        ? selectedKeyColor : keyBackground
                ) {
                    receiverState.pressVM()
                } onLongPress: {
                    receiverState.pressVMLong()
                }
            }
            HStack(spacing: 8) {
                digitKey(0)
                PanelKey(title: "SKIP", subtitle: ".",
                         background: keyBackground) {
                    receiverState.pressDot()
                }
                PanelKey(title: "SET", subtitle: "✓",
                         background: keyBackground) {
                    receiverState.pressSet()
                } onLongPress: {
                    receiverState.pressSetLong()
                }
                // SCAN は置かない。スキャンの実装方式が決まるまで
                // 空きにし、他のキーで埋めない。
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
            }
        }
    }

    private var keyBackground: Color { keyColor }

    private func digitKey(_ digit: Int) -> some View {
        PanelKey(
            title: "\(digit)",
            background: keyBackground,
            onTap: { receiverState.pressDigit(digit) },
            onLongPress: { receiverState.pressDigitLong(digit) }
        )
    }
}

/// LCD の見出しラベル（MODE、STEP など）
private extension Text {
    func lcdLabel() -> some View {
        self.font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color(white: 0.7))
    }
}

/// パネルのキー。押している間の見た目と、短押し・長押し・
/// 押し続け（モニター用）の振り分けを持つ。
/// 長押しは、押している時間が 0.6 秒を超えたら離した時点で確定する。
private struct PanelKey: View {
    var title: String
    var subtitle: String? = nil
    var height: CGFloat = 54
    var background: Color = Color(red: 0.16, green: 0.16, blue: 0.18)
    var isActive: Bool = false
    var onTap: (() -> Void)? = nil
    var onLongPress: (() -> Void)? = nil
    var onPressDown: (() -> Void)? = nil
    var onPressUp: (() -> Void)? = nil

    @State private var pressed = false
    @State private var pressStartedAt: Date?

    var body: some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.system(size: height > 60 ? 13 : 16, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 9))
                    .foregroundStyle(Color(white: 0.65))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(
            (isActive ? Color(red: 0.16, green: 0.36, blue: 0.55) : background)
                .opacity(pressed ? 0.55 : 1),
            in: RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !pressed {
                        pressed = true
                        pressStartedAt = Date()
                        onPressDown?()
                    }
                }
                .onEnded { _ in
                    pressed = false
                    let duration = pressStartedAt.map {
                        Date().timeIntervalSince($0)
                    } ?? 0
                    pressStartedAt = nil
                    onPressUp?()
                    if duration >= 0.6, let onLongPress {
                        onLongPress()
                    } else {
                        onTap?()
                    }
                }
        )
    }
}
