import SwiftUI
import UniformTypeIdentifiers

/// DJ-X100 の前面パネルに倣ったメイン画面。
///
/// 配置は実機の「操作子が上、表示とキーが下」の印象にそろえる:
/// 画面の上の領域に MONI、FUNC とダイヤルの帯を横に並べ、
/// その下に表示部（LCD 320×240 の基本表示の再現）と
/// 4列×4行のキー部を置く。受信機ブロック全体は画面の下寄りに
/// 配置し、上に余白を作る。ダイヤルは実機の上面ダイヤルの
/// 置き換えで、横向きの帯を左右にドラッグして回す。
/// SCAN の位置は、スキャンの実装方式が決まるまで空きにする
/// （押しても動かないキーは置かない）。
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
            VStack(spacing: 8) {
                // 全体を下寄りに置き、上に余白を作る
                Spacer(minLength: 16)
                topControlBand
                lcdSection
                keypadSection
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

    // MARK: - 上の操作子（MONI、FUNC、ダイヤル）

    /// 実機では上面にダイヤル、側面の上寄りに MONI、FUNC が
    /// 集まっている。その印象に寄せて、表示部の上に横一列の
    /// 帯として置く。
    private var topControlBand: some View {
        HStack(spacing: 8) {
            PanelKey(
                title: "MONI",
                subtitle: "SQL",
                height: 48,
                isActive: receiverState.monitorHeld,
                onPressDown: { receiverState.pressMoniDown() },
                onPressUp: { receiverState.pressMoniUp() }
            )
            PanelKey(
                title: "FUNC",
                subtitle: "LOCK",
                height: 48,
                isActive: receiverState.funcActive || receiverState.keyLocked,
                onTap: { receiverState.pressFunc() },
                onLongPress: { receiverState.pressFuncLong() }
            )
            dialBand
        }
    }

    // MARK: - 表示部（LCD）

    private var lcdSection: some View {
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
        .frame(maxWidth: .infinity)
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .background(
            RoundedRectangle(cornerRadius: 10).fill(lcdBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(white: 0.3), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// 上ダイヤルの置き換え。上の帯に置く横向きのドラッグ領域。
    /// 左右のドラッグ量に応じてクリック相当の変化を発生させる。
    private var dialBand: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.left")
                .font(.system(size: 12, weight: .bold))
            Text("DIAL")
                .font(.system(size: 11, weight: .semibold))
                .tracking(2)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
        }
        .foregroundStyle(Color(white: 0.6))
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(keyColor, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    dialDragChanged(value.translation.width)
                }
                .onEnded { _ in dialDragRemainder = 0 }
        )
        .onTapGesture { receiverState.dial(1) }
    }

    @State private var dialDragRemainder: CGFloat = 0

    private func dialDragChanged(_ translation: CGFloat) {
        // ドラッグの累積からクリック数を出す。右方向が時計回り。
        let clicks = Int((translation - dialDragRemainder) / 26)
        if clicks != 0 {
            dialDragRemainder += CGFloat(clicks) * 26
            receiverState.dial(clicks)
        }
    }

    // 基本表示
    private var receiveDisplay: some View {
        VStack(alignment: .leading, spacing: 5) {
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
            // 最上段の下の実線（実機の基本表示どおり）
            Rectangle()
                .fill(Color(white: 0.85))
                .frame(height: 1)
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
            dottedLine
            // ネーム表示（メモリーネーム）
            Text(receiverState.currentMemoryName ?? " ")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color(white: 0.75))
                .lineLimit(1)
            dottedLine
            Spacer(minLength: 2)
            // 周波数表示
            frequencyRow(hz: receiverState.frequencyHz)
            // BUSY と S メーター（実機のように横に伸びる帯）
            HStack(spacing: 8) {
                busyIndicator
                meterBand
            }
            dottedLine
            Spacer(minLength: 2)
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

    /// 実機の基本表示にある点線の区切り。
    private var dottedLine: some View {
        DottedLine()
            .stroke(Color(white: 0.7),
                    style: StrokeStyle(lineWidth: 1, dash: [1.5, 3]))
            .frame(height: 1)
    }

    /// S メーター。BUSY の右に、幅いっぱいへ伸びる細い
    /// セグメントの帯で出す（実機の基本表示の形）。
    private var meterBand: some View {
        HStack(spacing: 1.5) {
            ForEach(0..<24, id: \.self) { index in
                Rectangle()
                    .fill(segmentColor(index, count: 24))
                    .frame(height: 8)
            }
        }
    }

    private func frequencyRow(hz: Double) -> some View {
        let parts = ReceiverState.frequencyParts(hz)
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Spacer()
            Text(parts.integer)
                .font(.system(size: 50, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text(".")
                .font(.system(size: 50, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text(parts.fractionHigh)
                .font(.system(size: 50, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text(parts.fractionLow)
                .font(.system(size: 30, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            Text("MHz")
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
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

    private func segmentColor(_ index: Int, count: Int = 12) -> Color {
        let threshold = Double(index + 1) / Double(count)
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

/// 横方向の1本線。点線の区切りを描くために使う。
private struct DottedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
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
