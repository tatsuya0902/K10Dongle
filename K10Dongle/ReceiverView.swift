import SwiftUI
import UniformTypeIdentifiers

/// DJ-X100 の前面パネルに倣ったメイン画面。
///
/// 配置は、画面の上寄りに表示部（LCD 320×240 の再現）と
/// 4列×4行のキー部を置き、その下にダイヤルボタン（左右独立）、
/// 画面の下に MONI と FUNC の幅広ボタンを横並びで置く。
/// 周波数の変更はテンキーの直接入力、メモリー呼び出し、
/// ダイヤルボタンでのステップ移動。調整画面（スケルチ、1MHz、
/// メモリー番号）での値の増減はダイヤルボタンと数字キー
/// （2/4で減、8/6で増）の両方で行う。
/// SCAN の位置は、スキャンの実装方式が決まるまで空きにする
/// （押しても動かないキーは置かない）。
///
/// 表示部の描き方は、エミュレータの実画面（基本表示、モード
/// 選択、ステップ選択、セットモード、メモリー書込）と照合して
/// 寄せてある。タイトル行＋実線、右寄せの値と点線の区切り、
/// 選択行の反転、下段のキーガイド（SET 決定／MONI 戻る／
/// DIAL 選択）が実機の作法。フォントは、数字は角の丸い書体
/// （SF Rounded）、見出しは幅の狭い書体で寄せる。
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
                // 表示部とキー部は上寄り、ダイヤルボタンと
                // MONI・FUNC は画面の下に置く
                lcdSection
                keypadSection
                dialButtonRow
                Spacer(minLength: 12)
                bottomControlRow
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

    // MARK: - 下の操作子（ダイヤルボタン、MONI、FUNC）

    /// ダイヤルボタン。MONI・FUNC の行の上に置く、左右独立した
    /// 2つのボタン。左が反時計回り（下げる）、右が時計回り
    /// （上げる）で、働きは ReceiverState.dial が持つ。
    /// 短押しで1クリック分、長押しで5クリック分を送る。
    private var dialButtonRow: some View {
        HStack(spacing: 8) {
            PanelKey(
                title: "↺",
                subtitle: "DIAL",
                height: 54,
                background: keyBackground,
                onTap: { receiverState.dial(-1) },
                onLongPress: { receiverState.dial(-5) }
            )
            PanelKey(
                title: "↻",
                subtitle: "DIAL",
                height: 54,
                background: keyBackground,
                onTap: { receiverState.dial(1) },
                onLongPress: { receiverState.dial(5) }
            )
        }
    }

    /// テンキーの下、画面の下端に横並びで置く幅広ボタン。
    /// MONI は押し続けの操作なので、下の余白（パディングと
    /// セーフエリア）でホームインジケーターと干渉しないように
    /// してある。
    private var bottomControlRow: some View {
        HStack(spacing: 8) {
            PanelKey(
                title: "MONI",
                subtitle: "SQL",
                height: 54,
                isActive: receiverState.monitorHeld,
                onPressDown: { receiverState.pressMoniDown() },
                onPressUp: { receiverState.pressMoniUp() }
            )
            PanelKey(
                title: "FUNC",
                subtitle: "LOCK",
                height: 54,
                isActive: receiverState.funcActive || receiverState.keyLocked,
                onTap: { receiverState.pressFunc() },
                onLongPress: { receiverState.pressFuncLong() }
            )
        }
    }

    // MARK: - 表示部（LCD）の共通部品

    /// 実機の見出し（VFO、MODE、SETTING など）の書体。
    /// 幅の狭い太字で寄せる。
    private var lcdTitleFont: Font {
        .system(size: 19, weight: .bold).width(.condensed)
    }

    /// 実機の数字の書体。角の丸い書体で、桁の幅をそろえる。
    private func lcdDigitFont(_ size: CGFloat,
                              weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
            .monospacedDigit()
    }

    /// 実機の値（モード名、ステップ値など）の書体。
    private func lcdValueFont(_ size: CGFloat,
                              weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }

    /// 実機の小さい文字（状態表示など）の書体。
    private func lcdTextFont(_ size: CGFloat,
                             weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    /// タイトル行＋実線。全画面で共通（実機の作法）。
    /// 右上は実機の USB アイコンの位置に、接続状態を出す。
    private func lcdHeader(_ title: String) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 3, height: 20)
                Text(title)
                    .font(lcdTitleFont)
                    .foregroundStyle(.white)
                if receiverState.funcActive {
                    Text("FUNC")
                        .font(lcdValueFont(10, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.white)
                }
                if receiverState.keyLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                }
                Spacer()
                connectionIndicator
            }
            Rectangle()
                .fill(Color(white: 0.85))
                .frame(height: 1)
        }
    }

    private var connectionIndicator: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(connectionColor)
                .frame(width: 8, height: 8)
            Text(bleManager.connectionState == .subscribed ? "BLE" : "---")
                .font(lcdValueFont(11))
                .foregroundStyle(.white)
        }
    }

    /// 実機の基本表示にある点線の区切り（横）。
    private var dottedLine: some View {
        DottedLine()
            .stroke(Color(white: 0.7),
                    style: StrokeStyle(lineWidth: 1, dash: [1.5, 3]))
            .frame(height: 1)
    }

    /// 点線の区切り（縦）。MODE と STEP の間の仕切り。
    private var verticalDottedLine: some View {
        VerticalDottedLine()
            .stroke(Color(white: 0.7),
                    style: StrokeStyle(lineWidth: 1, dash: [1.5, 2.5]))
            .frame(width: 1, height: 15)
    }

    /// MODE / STEP の行（基本表示と入力中表示で共通）。
    /// STEP の値は実機どおり右端にそろえる。
    private var modeStepRow: some View {
        HStack(spacing: 10) {
            Text("MODE")
                .lcdLabel()
            Text(receiverState.modeDisplayName)
                .font(lcdValueFont(16))
                .foregroundStyle(.white)
            verticalDottedLine
            Text("STEP")
                .lcdLabel()
            Spacer()
            Text(ReceiverState.stepText(receiverState.effectiveStepHz))
                .font(lcdValueFont(16))
                .foregroundStyle(.white)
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

    // 基本表示
    private var receiveDisplay: some View {
        VStack(alignment: .leading, spacing: 5) {
            lcdHeader(receiverState.operatingMode == .memory ? "MEM" : "VFO")
            modeStepRow
            dottedLine
            // ネーム表示（メモリーネーム）。右端にチャンネル番号と
            // オフセットステップの表示を出す
            HStack(spacing: 8) {
                Text(receiverState.currentMemoryName ?? " ")
                    .font(lcdTextFont(12))
                    .foregroundStyle(Color(white: 0.8))
                    .lineLimit(1)
                Spacer()
                if receiverState.offsetStepOn {
                    Text("OFFSET STEP")
                        .font(lcdValueFont(10))
                        .foregroundStyle(.white)
                }
                if receiverState.operatingMode == .memory,
                   let number = receiverState.currentChannelNumber {
                    Text(String(format: "%03d", number))
                        .font(lcdValueFont(13))
                        .foregroundStyle(.white)
                }
            }
            dottedLine
            Spacer(minLength: 2)
            // 周波数表示（実機どおり左から出す）
            frequencyRow(hz: receiverState.frequencyHz)
            // BUSY と S メーター（実機のように横に伸びる帯）
            HStack(spacing: 8) {
                busyIndicator
                meterBand
            }
            dottedLine
            Spacer(minLength: 2)
            // 左下: 状態・信号情報。実機の復号情報の枠に倣い、
            // 点線の枠で囲んで出す
            HStack(alignment: .top, spacing: 8) {
                Text(statusLine)
                    .font(lcdTextFont(11))
                    .foregroundStyle(Color(white: 0.9))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(Color(white: 0.65),
                                    style: StrokeStyle(
                                        lineWidth: 1, dash: [2, 2.5])))
                Spacer()
                if streamReceiver.framesReceived > 0 {
                    Text("枠 \(streamReceiver.framesReceived) 欠け \(streamReceiver.bleLostFrames) CRC \(streamReceiver.crcFailures)")
                        .font(lcdValueFont(10, weight: .regular))
                        .foregroundStyle(Color(white: 0.55))
                        .lineLimit(1)
                }
            }
        }
    }

    /// S メーター。BUSY の右に、幅いっぱいへ伸びる細い
    /// セグメントの帯で出す（実機の基本表示の形）。
    private var meterBand: some View {
        VStack(spacing: 2) {
            HStack(spacing: 1.5) {
                ForEach(0..<28, id: \.self) { index in
                    Rectangle()
                        .fill(segmentColor(index, count: 28))
                        .frame(height: 4)
                }
            }
            Rectangle()
                .fill(Color(white: 0.4))
                .frame(height: 1)
        }
    }

    private func frequencyRow(hz: Double) -> some View {
        let parts = ReceiverState.frequencyParts(hz)
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(parts.integer)
                .font(lcdDigitFont(50))
                .foregroundStyle(.white)
            Text(".")
                .font(lcdDigitFont(50))
                .foregroundStyle(.white)
            Text(parts.fractionHigh)
                .font(lcdDigitFont(50))
                .foregroundStyle(.white)
            Text(parts.fractionLow)
                .font(lcdDigitFont(26))
                .foregroundStyle(.white)
            Text("MHz")
                .font(lcdDigitFont(15))
                .foregroundStyle(.white)
            Spacer()
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    private var busyIndicator: some View {
        Group {
            if streamReceiver.syncLocked {
                Text("BUSY")
                    .font(lcdValueFont(11, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.white)
            } else {
                Text("BUSY")
                    .font(lcdValueFont(11, weight: .bold))
                    .foregroundStyle(streamReceiver.signalPresent
                        ? .white : Color(white: 0.45))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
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

    // 直接入力中の表示。実機では基本表示のまま、周波数の位置に
    // 打った桁だけが左から出るので、同じ骨格で描く。
    private var entryDisplay: some View {
        VStack(alignment: .leading, spacing: 5) {
            lcdHeader(receiverState.entryTargetIsForm
                      ? "WRITE"
                      : (receiverState.operatingMode == .memory ? "MEM" : "VFO"))
            modeStepRow
            dottedLine
            Text(" ")
                .font(lcdTextFont(12))
            dottedLine
            Spacer(minLength: 2)
            HStack(spacing: 3) {
                Text(entryTypedText)
                    .font(lcdDigitFont(50))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
            }
            HStack(spacing: 8) {
                busyIndicator
                meterBand
            }
            dottedLine
            Spacer(minLength: 2)
            Text(receiverState.entryInvalid
                ? "受信できない周波数です"
                : "SET: 確定 / MONI: 取り消し")
                .font(lcdTextFont(11))
                .foregroundStyle(receiverState.entryInvalid
                    ? Color(red: 1.0, green: 0.45, blue: 0.45)
                    : Color(white: 0.8))
        }
    }

    /// 入力中の桁。打った分だけを左から出す（実機の表示どおり）。
    private var entryTypedText: String {
        var text = receiverState.entryMHzDigits
        if receiverState.entryDotPressed {
            text += "." + receiverState.entryFractionDigits
        }
        return text
    }

    // MARK: - 選択画面・セットモードの表示

    private var listDisplay: some View {
        VStack(alignment: .leading, spacing: 5) {
            lcdHeader(screenTitle)
            if receiverState.screen == .sqlAdjust {
                sqlDisplay
            } else if receiverState.screen == .mhzAdjust {
                mhzDisplay
            } else if receiverState.screen == .memoryFormNumber {
                numberDisplay
            } else if receiverState.screen == .stepSelect
                        || receiverState.screen == .setCategory {
                gridDisplay
            } else if receiverState.screen == .memoryForm {
                formDisplay
            } else {
                singleColumnDisplay
            }
            Spacer(minLength: 0)
            if let notice = receiverState.notice {
                Text(notice)
                    .font(lcdTextFont(11))
                    .foregroundStyle(Color(white: 0.8))
                    // 方式データ未読込の通知など、案内が長い
                    // ときは2行まで出す（途中で切らない）。
                    .lineLimit(2)
            }
            guideBar
        }
    }

    /// 下段のキーガイド（実機の作法）。白い箱にキー名、
    /// その右に働きを出す。
    private var guideBar: some View {
        HStack(spacing: 14) {
            guideItem(boxTop: "SET", boxBottom: "⏎", label: "決定")
            guideItem(boxTop: "MONI", boxBottom: "SQL", label: guideBackLabel)
            guideItem(boxTop: "DIAL", boxBottom: nil, label: "選択")
            Spacer()
        }
    }

    private func guideItem(boxTop: String, boxBottom: String?,
                           label: String) -> some View {
        HStack(spacing: 5) {
            VStack(spacing: 0) {
                Text(boxTop)
                    .font(.system(size: 10, weight: .bold))
                if let boxBottom {
                    Text(boxBottom)
                        .font(.system(size: 8, weight: .bold))
                }
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4).fill(Color.white))
            Text(label)
                .font(lcdTextFont(12))
                .foregroundStyle(.white)
        }
    }

    /// MONI のガイドの文言。分類一覧とフォーム、調整画面では
    /// 「戻る」、値の選択画面では実機どおり「キャンセル」。
    private var guideBackLabel: String {
        switch receiverState.screen {
        case .setCategory, .memoryForm, .sqlAdjust, .mhzAdjust,
             .memoryFormNumber:
            return "戻る"
        default:
            return "キャンセル"
        }
    }

    /// ページの印（「1/ 2」と、続きがある方向の三角）。
    /// 実機の一覧画面の下段に出る。
    private func pageIndicator(page: Int, pages: Int) -> some View {
        HStack {
            Text("\(page + 1)/  \(pages)")
                .font(lcdValueFont(12))
                .foregroundStyle(.white)
            Spacer()
            Text(page < pages - 1 ? "▼" : (page > 0 ? "▲" : " "))
                .font(.system(size: 11))
                .foregroundStyle(.white)
        }
    }

    /// 2列×4行の格子の一覧（ステップ選択、セットモードの分類）。
    /// 実機どおり、左の列を上から埋めて右の列へ続き、値は
    /// 右寄せ、行の下に点線、選択中のマスは反転する。
    private var gridDisplay: some View {
        let rows = receiverState.currentRows
        let perPage = 8
        let pages = max(1, (rows.count + perPage - 1) / perPage)
        let page = min(receiverState.selectionIndex / perPage, pages - 1)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 16) {
                gridColumn(rows: rows, page: page, column: 0)
                gridColumn(rows: rows, page: page, column: 1)
            }
            if pages > 1 {
                pageIndicator(page: page, pages: pages)
            }
        }
    }

    private func gridColumn(rows: [ReceiverState.ListRow], page: Int,
                            column: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<4, id: \.self) { row in
                let index = page * 8 + column * 4 + row
                if index < rows.count {
                    gridCell(title: rows[index].title,
                             selected: index == receiverState.selectionIndex)
                } else {
                    Color.clear.frame(height: 31)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func gridCell(title: String, selected: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Spacer()
                Text(title)
                    .font(lcdValueFont(16))
                    .foregroundStyle(selected ? .black : .white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 4)
            .frame(maxHeight: .infinity)
            .background(selected ? Color.white : Color.clear)
            if !selected {
                dottedLine
            }
        }
        .frame(height: 31)
    }

    /// 右側の1列の一覧（モード選択、セットモードの項目と値、
    /// 確認など）。実機どおり値は右寄せ、行の下に点線、
    /// 選択中の行は反転する。4行を超える場合はページに分ける。
    private var singleColumnDisplay: some View {
        let rows = receiverState.currentRows
        let perPage = 4
        let pages = max(1, (rows.count + perPage - 1) / perPage)
        let page = min(receiverState.selectionIndex / perPage, pages - 1)
        return VStack(alignment: .leading, spacing: 4) {
            VStack(spacing: 0) {
                if rows.isEmpty {
                    HStack {
                        Spacer()
                        Text("（なし）")
                            .font(lcdValueFont(14))
                            .foregroundStyle(Color(white: 0.6))
                    }
                    .frame(height: 31)
                }
                ForEach(0..<perPage, id: \.self) { slot in
                    let index = page * perPage + slot
                    if index < rows.count {
                        singleRow(row: rows[index],
                                  selected: index == receiverState.selectionIndex)
                    } else if !rows.isEmpty {
                        Color.clear.frame(height: 31)
                    }
                }
            }
            .padding(.leading, 118)
            if pages > 1 {
                pageIndicator(page: page, pages: pages)
            }
        }
    }

    private func singleRow(row: ReceiverState.ListRow,
                           selected: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Spacer()
                Text(row.title)
                    .font(lcdValueFont(16))
                    .foregroundStyle(selected ? .black : .white)
                    .lineLimit(1)
                if let detail = row.detail {
                    Text(detail)
                        .font(lcdValueFont(13))
                        .foregroundStyle(selected
                            ? .black : Color(white: 0.7))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 4)
            .frame(maxHeight: .infinity)
            .background(selected ? Color.white : Color.clear)
            if !selected {
                dottedLine
            }
        }
        .frame(height: 31)
    }

    /// メモリー書込フォーム。実機どおり、左に項目名、右に値を
    /// 右寄せで出し、値の下に点線を引く。選択中の行は値が
    /// 反転する（値の無い行は行全体が反転する）。4行を超える
    /// 場合はページに分ける。
    private var formDisplay: some View {
        let rows = receiverState.currentRows
        let perPage = 4
        let pages = max(1, (rows.count + perPage - 1) / perPage)
        let page = min(receiverState.selectionIndex / perPage, pages - 1)
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(0..<perPage, id: \.self) { slot in
                let index = page * perPage + slot
                if index < rows.count {
                    formRow(row: rows[index],
                            selected: index == receiverState.selectionIndex)
                } else {
                    Color.clear.frame(height: 31)
                }
            }
            if pages > 1 {
                pageIndicator(page: page, pages: pages)
            }
        }
    }

    private func formRow(row: ReceiverState.ListRow,
                         selected: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(row.title)
                    .font(lcdTextFont(15))
                    .foregroundStyle(
                        selected && row.detail == nil ? .black : .white)
                    .lineLimit(1)
                Spacer()
                if let detail = row.detail {
                    Text(detail)
                        .font(lcdValueFont(16))
                        .foregroundStyle(selected ? .black : .white)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                        .background(selected ? Color.white : Color.clear)
                }
            }
            .padding(.horizontal, 2)
            .frame(maxHeight: .infinity)
            .background(
                selected && row.detail == nil ? Color.white : Color.clear)
            HStack(spacing: 0) {
                Color.clear.frame(width: 140)
                if !selected {
                    dottedLine
                }
            }
            .frame(height: 1)
        }
        .frame(height: 31)
    }

    private var sqlDisplay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SQL \(receiverState.sqlLevel)")
                .font(lcdDigitFont(24))
                .foregroundStyle(.white)
            HStack(spacing: 2) {
                ForEach(0..<16, id: \.self) { index in
                    Rectangle()
                        .fill(receiverState.sqlLevel * 16 / 33 > index
                            ? Color.white : Color(white: 0.25))
                        .frame(height: 12)
                }
            }
            Text("ダイヤルボタン / 2・8キーで調整 / MONI: 戻る")
                .font(lcdTextFont(11))
                .foregroundStyle(Color(white: 0.7))
        }
    }

    private var mhzDisplay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("1MHz ステップ")
                .font(lcdTextFont(14))
                .foregroundStyle(Color(white: 0.8))
            frequencyRow(hz: receiverState.vfoFrequencyHz)
            Text("ダイヤルボタン / 2・8キーで調整 / MONI: 確定")
                .font(lcdTextFont(11))
                .foregroundStyle(Color(white: 0.7))
        }
    }

    private var numberDisplay: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("メモリー番号")
                .font(lcdTextFont(14))
                .foregroundStyle(Color(white: 0.8))
            Text(String(format: "%03d", receiverState.memoryForm?.number ?? 0))
                .font(lcdDigitFont(40))
                .foregroundStyle(.white)
            Text("ダイヤルボタン / 2・8キーで変更 / SET: 戻る")
                .font(lcdTextFont(11))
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
        case .sqlAdjust: return "SQL"
        case .mhzAdjust: return "MHz"
        case .quickRecallList: return "クイックリコール"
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
        self.font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(Color(white: 0.85))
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

/// 縦方向の1本線。点線の仕切りを描くために使う。
private struct VerticalDottedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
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
