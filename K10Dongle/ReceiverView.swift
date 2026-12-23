import SwiftUI
import UniformTypeIdentifiers

/// DJ-X100 の前面パネルに倣ったメイン画面。
///
/// 配置は、画面の上寄りに表示部（LCD 320×240 の再現）と
/// 4列×4行のキー部を置き、その下にダイヤルボタン（左右独立）
/// と低群/高群ボタンの行、画面の下に MONI と FUNC の幅広
/// ボタンを横並びで置く。
/// 周波数の変更はテンキーの直接入力、メモリー呼び出し、
/// ダイヤルボタンでのステップ移動。調整画面（スケルチ、1MHz、
/// メモリー番号）での値の増減はダイヤルボタンと数字キー
/// （2/4で減、8/6で増）の両方で行う。
/// キー部の右下は、PC の T61受信ソフトの専用画面
/// （T61ReceiverView）へ移るキー。
///
/// 表示部は、実機の 320×240 の座標系で組み、表示部の幅に
/// 比例させる。要素の位置と大きさは、エミュレータのフレーム
/// バッファ画像（基本表示、モード選択、ステップ選択、セット
/// モード、メモリー書込）をピクセル単位で測った実測に基づく。
/// 文字は、フォントデータ（実機フォントの字形ビットマップ、
/// 外付けファイルから読み込む）があればその字形で描き、
/// 無ければ標準フォントで描く（大きさは実測の字形の高さに
/// 合わせてある。数字は角の丸い書体、文字は幅の狭い書体）。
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
    @EnvironmentObject private var fontStore: DeviceFontStore
    @EnvironmentObject private var streamController: StreamController
    @EnvironmentObject private var streamReceiver: StreamReceiver
    @ObservedObject var recorder: SessionRecorder
    @State private var showingRecordings = false
    /// BLE の診断記録の書き出し（共有シート）の表示中かどうか
    @State private var showingBLELogShare = false
    /// PC受信（PCの統合受信アプリの操作と音）の表示中かどうか
    @State private var showingPCReceiver = false
    /// T61受信（PCの T61受信ソフトの専用画面）の表示中かどうか
    @State private var showingT61 = false
    /// ファイル取り込みの対象。ピッカーは1つだけ置き、対象は
    /// この状態で振り分ける。
    private enum ImportTarget {
        case pack
        case font
    }
    @State private var importTarget: ImportTarget = .pack
    @State private var showingImporter = false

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
            // ファイル選択は UIDocumentPickerViewController を
            // 直接出す。SwiftUI の fileImporter では、ピッカーは
            // 開いてファイルも見えるのに、タップが選択に結び
            // つかない症状が実機で出たため (0.21 で確認)。
            // 録音データのシートとは付けるビューを分けている。
            .sheet(isPresented: $showingImporter) {
                DocumentPicker(
                    contentTypes: [.json, .data, .item],
                    onPick: { url in
                        showingImporter = false
                        handlePickedFile(url)
                    },
                    onCancel: {
                        showingImporter = false
                    }
                )
                .ignoresSafeArea()
            }
        }
        .sheet(isPresented: $showingRecordings) {
            SessionListView(recorder: recorder)
        }
        .sheet(isPresented: $showingBLELogShare) {
            ActivityViewController(
                items: [BLELogStore.shared.fileURL as Any])
        }
        .fullScreenCover(isPresented: $showingPCReceiver) {
            PCReceiverView()
        }
        .fullScreenCover(isPresented: $showingT61) {
            T61ReceiverView()
        }
        .onReceive(tickTimer) { now in
            receiverState.tick(now: now)
        }
        .onAppear {
            updateSettingsContext()
            // 候補の棄却は状態行の通知で伝える（一覧へは
            // selectionActive の変化で自動で戻る）。
            bleManager.onCandidateRejected = {
                receiverState.setNotice(
                    "選択した機器は本体ではありませんでした")
            }
        }
        .onChange(of: bleManager.connectionState) { _, _ in
            updateSettingsContext()
        }
        .onChange(of: bleManager.selectionActive) { _, active in
            // 選択式スキャンの間は機器の一覧を出し、候補の
            // 接続が始まったら受信画面へ戻す。
            if active {
                receiverState.presentDeviceList()
            } else {
                receiverState.dismissDeviceList()
            }
        }
        .onChange(of: bleManager.discoveredDevices) { _, devices in
            receiverState.devices = devices.map { device in
                ReceiverState.DeviceRow(
                    id: device.id.uuidString,
                    title: device.name,
                    detail: "\(device.rssi) dBm")
            }
        }
        .onChange(of: streamController.isStreaming) { _, _ in
            updateSettingsContext()
        }
        .onChange(of: recorder.isRecording) { _, _ in
            updateSettingsContext()
        }
        .onChange(of: receiverState.screen) { _, _ in
            // 画面が変わるたびにアプリ内フォルダの一覧を取り直す
            // (ファイルアプリでファイルを入れた直後に開いても、
            // 古い一覧が残らないように)。
            updateSettingsContext()
        }
        .onChange(of: showingRecordings) { _, showing in
            if !showing { updateSettingsContext() }
        }
        .onChange(of: fontStore.fontName) { _, _ in
            updateSettingsContext()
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
        case .openRecording:
            showingRecordings = true
        case .importFile(let name):
            // アプリ内フォルダの一覧で選ばれたファイルを取り込む。
            // 中身の検証で方式データ／フォントデータに振り分け、
            // 結果は成功・失敗とも通知に出す。
            let url = FileImport.documentsDirectory
                .appendingPathComponent(name)
            receiverState.setNotice(FileImport.importFile(
                at: url, packStore: packStore, fontStore: fontStore))
        case .importPack:
            importTarget = .pack
            showingImporter = true
        case .importFont:
            importTarget = .font
            showingImporter = true
        case .toggleConnection:
            switch bleManager.connectionState {
            case .idle, .bluetoothUnavailable:
                bleManager.startScan()
            case .scanning:
                bleManager.stopScan()
            default:
                bleManager.disconnect()
            }
        case .selectDevice(let identifier):
            // 機器の一覧で選ばれた端末へ接続する。透過
            // サービスの確認は BLEManager 側が行い、違う
            // 機器だった場合は棄却の通知が返る。
            if let uuid = UUID(uuidString: identifier) {
                bleManager.connectToDevice(id: uuid)
            }
        case .reselectDevice:
            bleManager.reselectDevice()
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
        case .openPCReceiver:
            showingPCReceiver = true
        case .exportBLELog:
            // 書き出す前に、流しの枠の集計でまだ行になって
            // いない分を出しておく。
            BLELogStore.shared.flushStreamSummary()
            showingBLELogShare = true
        }
        updateSettingsContext()
    }

    /// ファイル選択で選ばれたファイルを、対象に応じて
    /// 取り込む。結果は成功・失敗とも必ず状態行の通知に出す
    /// (選んだのに無反応、を無くすため)。形式が合っているかは
    /// ここでの検証で確かめるので、ピッカー側の対象形式は
    /// 広く取ってある。
    private func handlePickedFile(_ url: URL) {
        switch importTarget {
        case .pack:
            packStore.importPack(from: url)
            if let error = packStore.lastError {
                receiverState.setNotice(error)
            } else if let pack = packStore.lastImportedPack {
                receiverState.setNotice(
                    "方式データを読み込みました: \(pack.displayName)")
            }
        case .font:
            fontStore.importFont(from: url)
            if let error = fontStore.lastError {
                receiverState.setNotice(error)
            } else if let name = fontStore.fontName {
                receiverState.setNotice(
                    "フォントデータを読み込みました: \(name)")
            }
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
            packName: packStore.packs.isEmpty ? nil
                : packStore.packs.map(\.displayName)
                    .joined(separator: "、"),
            fontName: fontStore.fontName,
            recordingsCount: SessionStore.list().count)
        receiverState.recordings = SessionStore.list().map { session in
            ReceiverState.RecordingRow(
                id: session.id,
                title: session.id,
                detail: session.modeName.isEmpty
                    ? session.sizeText : session.modeName)
        }
        receiverState.importFiles = FileImport.listDocumentsFiles()
            .map { entry in
                ReceiverState.ImportFileRow(
                    name: entry.name, detail: entry.sizeText)
            }
    }

    // MARK: - 下の操作子（ダイヤルボタン、MONI、FUNC）

    /// ダイヤルボタンと低群/高群ボタン。MONI・FUNC の行の
    /// 上に置く。ダイヤルボタンは左右独立した2つで、左が
    /// 反時計回り（下げる）、右が時計回り（上げる）。働きは
    /// ReceiverState.dial が持つ。短押しで1クリック分、
    /// 長押しで5クリック分を送る。
    /// 低群/高群ボタンは、ペアが決まる周波数にいるときだけ
    /// 効き、ペアが無いときは薄く出して押せない見た目にする
    /// （押しても動かないキーを置かない原則）。置き場所は、
    /// 同調まわりの操作子が集まるこの行に置いた。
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
            PanelKey(
                title: "⇅",
                subtitle: "低群/高群",
                height: 54,
                background: keyBackground,
                isDimmed: !receiverState.pairAvailable,
                onTap: { receiverState.pressPairFlip() }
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

    // MARK: - 表示部（LCD）

    // 表示部は実機の 320×240 の座標系で組み、表示部の幅に
    // 比例させる。要素の位置と大きさは、エミュレータの
    // フレームバッファ画像からの実測に基づく（測定表は
    // ~/workspace/k10-dongle-verify/LCD-MEASUREMENTS.md）。
    // 文字はフォントデータがあれば実機フォントの字形で描く
    // (DeviceFont / BitmapText)。無い場合は標準フォントで、
    // 大きさは字形の高さに合わせてある。

    /// 字形の高さ 16 に対するフォントサイズ（SF の字形の
    /// 高さはサイズの約 0.7 倍のため、実測の字形の高さから
    /// 割り戻した値を使う）。
    private let fTitle: CGFloat = 23    // 見出し（字形 16）
    private let fText: CGFloat = 22     // ラベル・値・一覧（字形 15〜16）
    private let fDigitBig: CGFloat = 64 // 周波数の大数字（字形 45）
    private let fDigitSmall: CGFloat = 33 // 周波数の小数字（字形 23）
    private let fMHz: CGFloat = 23      // MHz（字形 16）
    private let fBusy: CGFloat = 14     // BUSY の文字（字形 ≒10）
    private let fFrame: CGFloat = 15    // 復号情報の枠の中の状態表示
    private let fGuide: CGFloat = 17    // ガイドのラベル（字形 17）
    private let fPage: CGFloat = 15     // ページ印（字形 11）
    private let fHint: CGFloat = 14     // 補助の案内文

    private func lcdTitleFont(u: CGFloat) -> Font {
        .system(size: fTitle * u, weight: .bold).width(.condensed)
    }

    private func lcdTextFont(u: CGFloat,
                             weight: Font.Weight = .semibold) -> Font {
        .system(size: fText * u, weight: weight).width(.condensed)
            .monospacedDigit()
    }

    private func lcdDigitFont(u: CGFloat, size: CGFloat) -> Font {
        // 角の丸い書体に幅の圧縮 (.width(.condensed)) は付けない。
        // 0.18 の実測組み直しで付けたところ、実機では周波数の
        // 小数部上位の「0」が点に化ける症状が出た (角の丸い書体に
        // は狭い幅の字形が無く、iOS 側の字形の合成と相性が悪い)。
        // 0.17 まで問題なく出ていた形に戻す。
        .system(size: size * u, weight: .semibold, design: .rounded)
            .monospacedDigit()
    }

    private func lcdSmallFont(u: CGFloat, size: CGFloat,
                              weight: Font.Weight = .regular) -> Font {
        .system(size: size * u, weight: weight)
    }

    /// 表示部の文字列を描く共通の入口。フォントデータがある
    /// 場合は実機フォントで描く。幅に収まらない文字列は
    /// 標準フォントには落とさず、末尾も切らずに、全文が
    /// 収まるよう文字を縮小して描く (fitScale)。縮小の
    /// 下限でも収まらない場合だけ、実機フォントの幅で
    /// 測って末尾を切り「…」を付ける (fittedText)。字形が
    /// 無い文字だけが標準フォントになる (MixedBitmapText)。
    /// 要素ごとに描き方が割れて、行の中でフォントが混ざる
    /// ことがないようにするための形。フォントデータが無い
    /// 場合は従来どおり標準フォントで全部描く。
    /// 一覧のセルなど、大きさと色の扱いが共通の場所で使う。
    @ViewBuilder
    private func lcdBitmapOrText(_ text: String, kind: DeviceFont.Kind,
                                 u: CGFloat, color: Color,
                                 maxWidthPx: Int,
                                 fallbackFont: Font) -> some View {
        if let font = fontStore.font {
            if let scale = font.fitScale(text, kind: kind,
                                         maxWidthPx: maxWidthPx) {
                MixedBitmapText(
                    text: text,
                    kind: kind, font: font, u: u, color: color,
                    fallbackFont: fallbackFont,
                    scale: CGFloat(scale))
            } else {
                MixedBitmapText(
                    text: font.fittedText(text, kind: kind,
                                          maxWidthPx: maxWidthPx),
                    kind: kind, font: font, u: u, color: color,
                    fallbackFont: fallbackFont)
            }
        } else {
            Text(text)
                .font(fallbackFont)
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }

    /// 実測座標（x, y, 幅, 高さ。単位は 320×240 のピクセル）に
    /// 要素を置く。
    private func placed<V: View>(u: CGFloat, x: CGFloat, y: CGFloat,
                                 w: CGFloat, h: CGFloat,
                                 alignment: Alignment = .center,
                                 @ViewBuilder content: () -> V)
        -> some View {
        content()
            .frame(width: w * u, height: h * u, alignment: alignment)
            .offset(x: x * u, y: y * u)
    }

    /// 点線（横・縦）。実測の2模様（A: 1px の点・間隔2、
    /// B: 2px の点・間隔7）を使い分ける。
    private func dots(u: CGFloat, x: CGFloat, y: CGFloat,
                      w: CGFloat, h: CGFloat,
                      dot: CGFloat, pitch: CGFloat,
                      vertical: Bool = false) -> some View {
        LCDDots(dotW: dot * u, pitch: pitch * u, vertical: vertical)
            .fill(Color(white: 0.85))
            .frame(width: w * u, height: h * u)
            .offset(x: x * u, y: y * u)
    }

    private var lcdSection: some View {
        GeometryReader { geo in
            let u = geo.size.width / 320
            ZStack(alignment: .topLeading) {
                if receiverState.screen == .receive
                    && !receiverState.isEnteringFrequency {
                    receiveCanvas(u: u, entering: false)
                } else if receiverState.isEnteringFrequency {
                    receiveCanvas(u: u, entering: true)
                } else {
                    listCanvas(u: u)
                }
            }
            // そろえは必ず左上にする。子はすべて placed()
            // (frame + offset) で置かれ、offset はレイアウト上の
            // 大きさに効かないため、ZStack の自然な大きさは
            // 一番大きい子 (基本表示で 303.5x51) までしかない。
            // frame の既定の中央そろえだと、その小さいスタックが
            // 320x240 の中央に置かれて全要素が下へずれる
            // (基本表示で (240-51)/2 = 94.5、一覧画面で
            // (240-33)/2 = 103.5)。左上そろえにすると原点が
            // 枠の左上に固定され、placed の座標がそのまま
            // 実測座標になる。
            .frame(width: geo.size.width, height: geo.size.height,
                   alignment: .topLeading)
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .background(
            RoundedRectangle(cornerRadius: 10).fill(lcdBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(white: 0.3), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// ヘッダー（全画面で共通）。左端の縦棒＋タイトル、右上に
    /// 接続状態（実機の USB アイコンの位置）、下に実線。
    @ViewBuilder
    private func lcdHeader(u: CGFloat, title: String) -> some View {
        placed(u: u, x: 9, y: 9, w: 2, h: 30.5) {
            Rectangle().fill(Color.white)
        }
        // タイトルの字形の上端は実測で y 16 (整数位置)。
        // 枠 (高さ31) の中央に置くと 16.5 になり、実機に
        // 無い半単位の位置になるため、上端を 16 にそろえる。
        placed(u: u, x: 16, y: 16, w: 250, h: 16, alignment: .topLeading) {
            HStack(spacing: 8 * u) {
                lcdBitmapOrText(title, kind: .menu, u: u, color: .white,
                                maxWidthPx: 250,
                                fallbackFont: lcdTitleFont(u: u))
                if receiverState.funcActive {
                    Text("FUNC")
                        .font(lcdSmallFont(u: u, size: 13, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4 * u)
                        .padding(.vertical, 1 * u)
                        .background(Color.white)
                }
                if receiverState.keyLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 14 * u))
                        .foregroundStyle(.white)
                }
            }
        }
        placed(u: u, x: 230, y: 9, w: 79.5, h: 31, alignment: .trailing) {
            HStack(spacing: 4 * u) {
                Circle()
                    .fill(connectionColor)
                    .frame(width: 8 * u, height: 8 * u)
                Text(bleManager.connectionState == .subscribed ? "BLE" : "---")
                    .font(lcdSmallFont(u: u, size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        placed(u: u, x: 9, y: 38, w: 303.5, h: 2) {
            Rectangle().fill(Color(white: 0.9))
        }
    }

    private var connectionColor: Color {
        switch bleManager.connectionState {
        case .subscribed: return .green
        case .connected, .connecting, .scanning: return .orange
        default: return Color(white: 0.4)
        }
    }

    // MARK: 基本表示・入力中表示

    /// MODE / STEP の行（実測: 字形の上端 y 45、仕切りの
    /// 縦点線 x 182、STEP の値は右端 309.5）。字形は枠の
    /// 中央ではなく上端 (45) にそろえる。中央に置くと
    /// 44.5 になり、実機に無い半単位の位置になる。
    @ViewBuilder
    private func modeStepRow(u: CGFloat) -> some View {
        placed(u: u, x: 11, y: 45, w: 48, h: 16, alignment: .topLeading) {
            lcdBitmapOrText("MODE", kind: .label, u: u, color: .white,
                            maxWidthPx: 48,
                            fallbackFont: lcdTextFont(u: u, weight: .medium))
        }
        // 方式の値は日本語フォント (セル 20 行)。実機に
        // 日本語の値の実例は無いため、字形のインクの
        // 下端 (セル行 19) が、見出し用フォントの字形の
        // 下端 (45+15=60) にそろうよう、セル上端を
        // 41 に置く。
        placed(u: u, x: 95, y: 41, w: 84, h: 20, alignment: .topLeading) {
            lcdBitmapOrText(receiverState.modeDisplayName, kind: .menu,
                            u: u, color: .white, maxWidthPx: 84,
                            fallbackFont: lcdTextFont(u: u))
        }
        dots(u: u, x: 182, y: 42, w: 1, h: 21, dot: 1, pitch: 2,
             vertical: true)
        placed(u: u, x: 188, y: 45, w: 48, h: 16, alignment: .topLeading) {
            lcdBitmapOrText("STEP", kind: .label, u: u, color: .white,
                            maxWidthPx: 48,
                            fallbackFont: lcdTextFont(u: u, weight: .medium))
        }
        placed(u: u, x: 236, y: 45, w: 73.5, h: 16, alignment: .topTrailing) {
            lcdBitmapOrText(
                ReceiverState.stepText(receiverState.effectiveStepHz),
                kind: .label, u: u, color: .white, maxWidthPx: 73,
                fallbackFont: lcdTextFont(u: u))
        }
    }

    /// 周波数の表示（実測: 大数字の字形 y 106〜150.5・x 開始 21、
    /// 小数字は下端そろえ、MHz は x 275〜）。
    /// フォントデータがあれば実機フォントで描く。
    @ViewBuilder
    private func frequencyContent(u: CGFloat, hz: Double) -> some View {
        let parts = ReceiverState.frequencyParts(hz)
        if let font = fontStore.font,
           font.canRender(parts.integer + parts.fractionHigh, kind: .huge),
           font.canRender(parts.fractionLow, kind: .small),
           font.canRender("MHz", kind: .label) {
            FrequencyBitmap(integer: parts.integer,
                            fractionHigh: parts.fractionHigh,
                            fractionLow: parts.fractionLow,
                            font: font, u: u)
        } else {
            // 整数部・小数点・小数部上位は分けて出す (0.17 までの
            // 形)。1つの Text にまとめると、行の理想幅が置き枠
            // (291px) を超えたときに字形が圧縮されて崩れる
            // (実機で小数部上位の「0」が点に化けた)。行全体に
            // 縮小率の下限を付け、枠に収まらない場合は字形を
            // 崩さず行ごと縮める。
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(parts.integer)
                    .font(lcdDigitFont(u: u, size: fDigitBig))
                    .foregroundStyle(.white)
                Text(".")
                    .font(lcdDigitFont(u: u, size: fDigitBig))
                    .foregroundStyle(.white)
                Text(parts.fractionHigh)
                    .font(lcdDigitFont(u: u, size: fDigitBig))
                    .foregroundStyle(.white)
                Text(parts.fractionLow)
                    .font(lcdDigitFont(u: u, size: fDigitSmall))
                    .foregroundStyle(.white)
                    .padding(.leading, 4 * u)
                Text("MHz")
                    .font(lcdTextFont(u: u, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.leading, 6 * u)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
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

    /// 状態表示の部品。録音まわりを1行目、それ以外を2行目に
    /// 分ける（復号情報の枠の中に2行で出すため）。
    private var statusParts: (main: String?, sub: String?) {
        var main: String? = nil
        var sub: [String] = []
        if recorder.isRecording {
            main = recorder.currentRecordKind == "signal" ? "●自動録音中" : "●録音中"
        } else if streamReceiver.triggerArmed {
            main = "トリガー待機"
        }
        if streamController.isStreaming {
            sub.append("受信中")
        }
        if receiverState.monitorHeld {
            sub.append("MONI")
        }
        if receiverState.operatingMode == .memory {
            sub.append("SQL \(receiverState.sqlLevel)")
        }
        return (main, sub.isEmpty ? nil : sub.joined(separator: " "))
    }

    /// ネーム行のネームに使える幅（ピクセル）。右側に出る
    /// 要素（OFFSET STEP とチャンネル番号）をビットマップで
    /// 描く場合は、その幅と間隔（8）を行の幅（298）から
    /// 引いた残りを上限にする。引かないと、長いネームと
    /// 右側の要素が並んだときに合計が行の幅を超えて右へ
    /// はみ出す。
    private var memoryNameMaxPx: Int {
        var budget = 170
        if let font = fontStore.font {
            var reserve = 0
            if receiverState.offsetStepOn {
                reserve += 8 + font.displayWidth("OFFSET STEP", kind: .label)
            }
            if receiverState.operatingMode == .memory,
               let number = receiverState.currentEntry?.number {
                let text = String(format: "%03d", number)
                reserve += 8 + font.displayWidth(text, kind: .label)
            }
            budget = min(budget, 298 - reserve)
        }
        return budget
    }

    /// 基本表示と入力中表示の共通の骨格（実測の配置）。
    /// 入力中は、周波数の位置に打った桁だけが出て、ネーム行の
    /// 帯に確定・取り消しの案内を出す。
    @ViewBuilder
    private func receiveCanvas(u: CGFloat, entering: Bool) -> some View {
        lcdHeader(u: u, title: entering && receiverState.entryTargetIsForm
                  ? "WRITE"
                  : (receiverState.operatingMode == .memory ? "MEM" : "VFO"))
        modeStepRow(u: u)
        // 点線A（MODE/STEP 行の下）
        dots(u: u, x: 9, y: 65, w: 302.5, h: 1, dot: 1, pitch: 2)
        // ネーム行の帯（y 66〜93）
        if entering {
            placed(u: u, x: 11, y: 66, w: 298.5, h: 28, alignment: .leading) {
                lcdBitmapOrText(
                    receiverState.entryInvalid
                        ? "受信できない周波数です"
                        : "SET: 確定 / MONI: 取り消し",
                    kind: .menu, u: u,
                    color: receiverState.entryInvalid
                        ? Color(red: 1.0, green: 0.45, blue: 0.45)
                        : Color(white: 0.8),
                    maxWidthPx: 298,
                    fallbackFont: lcdSmallFont(u: u, size: fHint))
            }
        } else {
            placed(u: u, x: 11, y: 66, w: 298.5, h: 28, alignment: .leading) {
                HStack(spacing: 8 * u) {
                    lcdBitmapOrText(receiverState.currentMemoryName ?? " ",
                                    kind: .menu, u: u,
                                    color: Color(white: 0.85),
                                    maxWidthPx: memoryNameMaxPx,
                                    fallbackFont: lcdTextFont(
                                        u: u, weight: .medium))
                    Spacer()
                    if receiverState.offsetStepOn {
                        lcdBitmapOrText("OFFSET STEP", kind: .label, u: u,
                                        color: .white, maxWidthPx: 140,
                                        fallbackFont: lcdSmallFont(
                                            u: u, size: 13))
                    }
                    if receiverState.operatingMode == .memory,
                       let number = receiverState.currentEntry?.number {
                        lcdBitmapOrText(String(format: "%03d", number),
                                        kind: .label, u: u, color: .white,
                                        maxWidthPx: 40,
                                        fallbackFont: lcdTextFont(u: u))
                    }
                }
            }
        }
        // 点線B（ネーム行の下。点線A とは模様が違う）
        dots(u: u, x: 16, y: 94, w: 288.5, h: 1, dot: 2, pitch: 7)
        // 周波数（大数字のセルの上端は実測で y 106。
        // FrequencyBitmap の内部の縦位置（小数字は +22、
        // MHz は +30）もこの上端が前提で、実測の小数字
        // y 128・MHz y 136 と一致する。枠の中央に置くと
        // セルが 104.5 から始まって全体が半単位ずれるため、
        // 上端を 106 にそろえる）
        placed(u: u, x: 21, y: 106, w: 291, h: 48, alignment: .topLeading) {
            if entering {
                if let font = fontStore.font,
                   font.canRender(entryTypedText, kind: .huge) {
                    BitmapText(text: entryTypedText, kind: .huge,
                               font: font, u: u)
                } else {
                    Text(entryTypedText)
                        .font(lcdDigitFont(u: u, size: fDigitBig))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
            } else {
                frequencyContent(u: u, hz: receiverState.frequencyHz)
            }
        }
        // BUSY の箱（x 23〜63.5、y 165〜177.5）
        placed(u: u, x: 23, y: 165, w: 41, h: 13) {
            busyBox(u: u)
        }
        // S メーター（基準線 y 177、セグメント 14個）
        meterSegments(u: u)
        // 点線A（メーターの下）
        dots(u: u, x: 9, y: 185, w: 302.5, h: 1, dot: 1, pitch: 2)
        // 復号情報の枠（縦点線 x 88 と 172、上辺は y 185 の点線）
        dots(u: u, x: 88, y: 188, w: 1, h: 51, dot: 1, pitch: 2,
             vertical: true)
        dots(u: u, x: 172, y: 188, w: 1, h: 51, dot: 1, pitch: 2,
             vertical: true)
        statusInFrame(u: u)
    }

    private func busyBox(u: CGFloat) -> some View {
        Group {
            if streamReceiver.syncLocked {
                Text("BUSY")
                    .font(lcdSmallFont(u: u, size: fBusy, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 41 * u, height: 13 * u)
                    .background(Color.white)
            } else {
                Text("BUSY")
                    .font(lcdSmallFont(u: u, size: fBusy, weight: .bold))
                    .foregroundStyle(streamReceiver.signalPresent
                        ? .white : Color(white: 0.45))
                    .frame(width: 41 * u, height: 13 * u)
                    .overlay(Rectangle().stroke(
                        streamReceiver.signalPresent
                            ? Color.white : Color(white: 0.45),
                        lineWidth: 1))
            }
        }
    }

    /// S メーター。無信号時は基準線（y 177）のセグメントだけが
    /// 実測できている。点灯したセグメントは、BUSY の箱と
    /// 同じ帯（y 165.5〜177）の塗りで出す（点灯時の形は未測定）。
    @ViewBuilder
    private func meterSegments(u: CGFloat) -> some View {
        let lit = min(14, max(0,
            Int((streamReceiver.signalLevel * 14).rounded())))
        ForEach(0..<14, id: \.self) { index in
            let x = 65 + 16 * CGFloat(index)
            if index < lit {
                placed(u: u, x: x, y: 165.5, w: 15, h: 11.5) {
                    Rectangle().fill(Color.white)
                }
            } else {
                placed(u: u, x: x, y: 177, w: 15, h: 1) {
                    Rectangle().fill(Color(white: 0.85))
                }
            }
        }
    }

    /// 復号情報の枠の中の状態表示と、枠の右の受信集計。
    /// 通知があるときは枠の幅を超えて2行で出す（一時表示のため）。
    @ViewBuilder
    private func statusInFrame(u: CGFloat) -> some View {
        if let notice = receiverState.notice {
            placed(u: u, x: 96, y: 190, w: 213, h: 40, alignment: .topLeading) {
                Text(notice)
                    .font(lcdSmallFont(u: u, size: fFrame))
                    .foregroundStyle(Color(white: 0.9))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
        } else {
            let parts = statusParts
            // 状態表示は、枠の中央の区画 (文字の開始 x 96 から
            // 右の縦点線 x 172 の手前まで) に収める。幅が
            // 足りない文字列 (トリガー待機など) は、末尾を
            // 切らずに縮小して全文を出す (lcdBitmapOrText)。
            // 縦は実測の行の上端 (1行目 192、2行目 214、
            // 行の間隔 22) にセルの上端をそろえる。日本語
            // 字形のセルは 20 行で、間隔 22 の中に入る。
            placed(u: u, x: 96, y: 192, w: 72, h: 20, alignment: .topLeading) {
                lcdBitmapOrText(parts.main ?? parts.sub ?? " ",
                                kind: .menu, u: u,
                                color: Color(white: 0.9),
                                maxWidthPx: 72,
                                fallbackFont: lcdSmallFont(
                                    u: u, size: fFrame))
            }
            placed(u: u, x: 96, y: 214, w: 72, h: 20, alignment: .topLeading) {
                lcdBitmapOrText(parts.main != nil ? (parts.sub ?? " ") : " ",
                                kind: .menu, u: u,
                                color: Color(white: 0.9),
                                maxWidthPx: 72,
                                fallbackFont: lcdSmallFont(
                                    u: u, size: fFrame))
            }
            if streamReceiver.framesReceived > 0 {
                placed(u: u, x: 180, y: 192, w: 129.5, h: 17,
                       alignment: .leading) {
                    Text("枠 \(streamReceiver.framesReceived) 欠け \(streamReceiver.bleLostFrames) CRC \(streamReceiver.crcFailures)")
                        .font(lcdSmallFont(u: u, size: 13))
                        .foregroundStyle(Color(white: 0.55))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
    }

    // MARK: 一覧画面・セットモード・調整画面

    private var isGridScreen: Bool {
        switch receiverState.screen {
        case .stepSelect, .setCategory, .modeDetail, .recordingsList,
             .importFileList, .memoryChannelList, .deviceList:
            return true
        default:
            return false
        }
    }

    /// フォーム形式（ラベル左・値右）の画面。実機のセットモードの
    /// 項目一覧がこの形（ディスプレイ分類の項目画面で実測）。
    private var isFormScreen: Bool {
        receiverState.screen == .memoryForm
            || receiverState.screen == .setItems
    }

    /// 一覧の題に使える幅（ピクセル）。詳細の表示幅と題との
    /// 間隔（6）を行の上限（置き枠 143 − 右の余白 2 = 141）
    /// から引いた残りにする。詳細が無い場合と、フォント
    /// データが無い場合は従来の上限（139）。題と詳細を
    /// 別々に上限と照らすだけでは、並べた合計が行の幅を
    /// 超え、右寄せのため超えた分が左へはみ出して題の
    /// 先頭が切れる（実機で確認）。
    private func listTitleMaxPx(detail: String?) -> Int {
        guard let detail, let font = fontStore.font else { return 139 }
        return min(139, 141 - 6 - font.displayWidth(detail, kind: .menu))
    }

    /// 一覧の1セル（実測: 帯の高さ23、行の間隔32、選択行は
    /// 反転、非選択行は下端に点線A）。値は右寄せ。
    @ViewBuilder
    private func listCell(u: CGFloat, x: CGFloat, y: CGFloat,
                          row: ReceiverState.ListRow,
                          selected: Bool) -> some View {
        if selected {
            placed(u: u, x: x, y: y, w: 143, h: 23) {
                Rectangle().fill(Color.white)
            }
        } else {
            dots(u: u, x: x, y: y + 22, w: 143, h: 1, dot: 1, pitch: 2)
        }
        // 文字のセル (20行) の上端は、実機のフレーム
        // バッファで測った帯の上端そのもの (基本表示・
        // 位置表示・戻る、フォームのラベルと値、格子の
        // セルで照合済み)。日本語字形はセル 20 行で、
        // 帯 (高さ23) の中に上から置かれる。
        placed(u: u, x: x, y: y, w: 143, h: 20, alignment: .topTrailing) {
            HStack(spacing: 6 * u) {
                lcdBitmapOrText(row.title, kind: .menu, u: u,
                                color: selected ? .black : .white,
                                maxWidthPx: listTitleMaxPx(detail: row.detail),
                                fallbackFont: lcdTextFont(u: u))
                if let detail = row.detail {
                    lcdBitmapOrText(detail, kind: .menu, u: u,
                                    color: selected
                                        ? .black : Color(white: 0.7),
                                    maxWidthPx: 139,
                                    fallbackFont: lcdTextFont(
                                        u: u, weight: .medium))
                }
            }
            .padding(.trailing, 2 * u)
        }
    }

    /// 格子（2列×4行）のセル配置。左の列から埋める。
    @ViewBuilder
    private func gridCells(u: CGFloat) -> some View {
        let rows = receiverState.currentRows
        let perPage = 8
        let pages = max(1, (rows.count + perPage - 1) / perPage)
        let page = min(receiverState.selectionIndex / perPage, pages - 1)
        ForEach(0..<perPage, id: \.self) { slot in
            let index = page * perPage + slot
            if index < rows.count {
                listCell(u: u,
                         x: slot < 4 ? 11 : 166,
                         y: 59 + 32 * CGFloat(slot % 4),
                         row: rows[index],
                         selected: index == receiverState.selectionIndex)
            }
        }
        if rows.isEmpty {
            emptyCell(u: u, x: 11)
        }
    }

    /// 1列（右のみ）のセル配置。
    @ViewBuilder
    private func singleCells(u: CGFloat) -> some View {
        let rows = receiverState.currentRows
        let perPage = 4
        let pages = max(1, (rows.count + perPage - 1) / perPage)
        let page = min(receiverState.selectionIndex / perPage, pages - 1)
        ForEach(0..<perPage, id: \.self) { slot in
            let index = page * perPage + slot
            if index < rows.count {
                listCell(u: u, x: 166, y: 59 + 32 * CGFloat(slot),
                         row: rows[index],
                         selected: index == receiverState.selectionIndex)
            }
        }
        if rows.isEmpty {
            emptyCell(u: u, x: 166)
        }
    }

    /// 選べる項目が無いときの表示（モード詳細で方式データが
    /// 無いときなど）。理由は通知で伝える。
    private func emptyCell(u: CGFloat, x: CGFloat) -> some View {
        placed(u: u, x: x, y: 59, w: 143, h: 20, alignment: .topTrailing) {
            lcdBitmapOrText("（なし）", kind: .menu, u: u,
                            color: Color(white: 0.6), maxWidthPx: 139,
                            fallbackFont: lcdTextFont(
                                u: u, weight: .medium))
                .padding(.trailing, 2 * u)
        }
    }

    /// メモリー書込フォームの1行（実測: ラベル x 15、値は
    /// 右セル x 166〜309 で右寄せ、選択行は値のセルだけ反転、
    /// 点線は値のセルの下だけ）。
    @ViewBuilder
    private func formRow(u: CGFloat, y: CGFloat,
                         row: ReceiverState.ListRow,
                         selected: Bool) -> some View {
        // 文字のセル (20行) の上端は帯の上端そのもの
        // (一覧と共通。フォームのラベル・値とも実機の
        // フレームバッファで照合済み)。
        if let detail = row.detail {
            placed(u: u, x: 15, y: y, w: 145, h: 20, alignment: .topLeading) {
                lcdBitmapOrText(row.title, kind: .menu, u: u,
                                color: .white, maxWidthPx: 145,
                                fallbackFont: lcdTextFont(
                                    u: u, weight: .medium))
            }
            if selected {
                placed(u: u, x: 166, y: y, w: 143, h: 23) {
                    Rectangle().fill(Color.white)
                }
            } else {
                dots(u: u, x: 166, y: y + 22, w: 143, h: 1,
                     dot: 1, pitch: 2)
            }
            placed(u: u, x: 166, y: y, w: 143, h: 20, alignment: .topTrailing) {
                lcdBitmapOrText(detail, kind: .menu, u: u,
                                color: selected ? .black : .white,
                                maxWidthPx: 139,
                                fallbackFont: lcdTextFont(u: u))
                    .padding(.trailing, 2 * u)
            }
        } else {
            // 「書込」「削除」の行は、値のセルの位置に題を出す
            if selected {
                placed(u: u, x: 166, y: y, w: 143, h: 23) {
                    Rectangle().fill(Color.white)
                }
            } else {
                dots(u: u, x: 166, y: y + 22, w: 143, h: 1,
                     dot: 1, pitch: 2)
            }
            placed(u: u, x: 166, y: y, w: 143, h: 20, alignment: .topTrailing) {
                lcdBitmapOrText(row.title, kind: .menu, u: u,
                                color: selected ? .black : .white,
                                maxWidthPx: 139,
                                fallbackFont: lcdTextFont(u: u))
                    .padding(.trailing, 2 * u)
            }
        }
    }

    @ViewBuilder
    private func formCells(u: CGFloat) -> some View {
        let rows = receiverState.currentRows
        let perPage = 4
        let pages = max(1, (rows.count + perPage - 1) / perPage)
        let page = min(receiverState.selectionIndex / perPage, pages - 1)
        ForEach(0..<perPage, id: \.self) { slot in
            let index = page * perPage + slot
            if index < rows.count {
                formRow(u: u, y: 59 + 32 * CGFloat(slot),
                        row: rows[index],
                        selected: index == receiverState.selectionIndex)
            }
        }
    }

    /// ページ印（実測: y 183〜193.5、左に「1/ 2」、右に三角）。
    /// 通知が出ている間は、同じ帯を使う通知を優先する。
    @ViewBuilder
    private func pageIndicator(u: CGFloat) -> some View {
        let rows = receiverState.currentRows
        let perPage = isGridScreen ? 8 : 4
        let pages = max(1, (rows.count + perPage - 1) / perPage)
        if pages > 1, receiverState.notice == nil {
            let page = min(receiverState.selectionIndex / perPage, pages - 1)
            placed(u: u, x: 21, y: 183, w: 70, h: 11, alignment: .leading) {
                Text("\(page + 1)/  \(pages)")
                    .font(lcdSmallFont(u: u, size: fPage, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            placed(u: u, x: 283, y: 183, w: 26, h: 11, alignment: .trailing) {
                Text(page < pages - 1 ? "▼" : "▲")
                    .font(lcdSmallFont(u: u, size: 13))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
        }
    }

    /// 下段のキーガイド（実測: 箱 y 199〜232・幅36、
    /// ラベルは箱の右）。
    @ViewBuilder
    private func guideBar(u: CGFloat) -> some View {
        // ラベルの幅の上限は、置き枠の幅ではなく隣の要素までの
        // 空きで決める (決定は次の箱まで 49、戻る等は 68、
        // 選択は画面の右端まで 48)。置き枠の幅 (44/67/37) を
        // 上限にすると、「選択」(40px) のように枠より少し
        // だけ広いラベルが収まらずに切り詰められてしまう。
        guideItem(u: u, x: 19, boxTop: "SET", boxBottom: "⏎",
                  labelX: 66, label: "決定", labelW: 44, labelMaxPx: 49)
        guideItem(u: u, x: 115, boxTop: "MONI", boxBottom: "SQL",
                  labelX: 157, label: guideBackLabel, labelW: 67,
                  labelMaxPx: 68)
        guideItem(u: u, x: 225, boxTop: "DIAL", boxBottom: nil,
                  labelX: 272, label: "選択", labelW: 37, labelMaxPx: 48)
    }

    private func guideItem(u: CGFloat, x: CGFloat, boxTop: String,
                           boxBottom: String?, labelX: CGFloat,
                           label: String, labelW: CGFloat,
                           labelMaxPx: Int) -> some View {
        Group {
            placed(u: u, x: x, y: 199, w: 36, h: 33) {
                RoundedRectangle(cornerRadius: 4 * u).fill(Color.white)
            }
            placed(u: u, x: x, y: 199, w: 36, h: 33) {
                VStack(spacing: 0) {
                    Text(boxTop)
                        .font(lcdSmallFont(u: u, size: boxTop.count > 3 ? 13 : 15,
                                           weight: .bold))
                        .foregroundStyle(.black)
                        .lineLimit(1)
                    if let boxBottom {
                        Text(boxBottom)
                            .font(lcdSmallFont(u: u, size: 10, weight: .bold))
                            .foregroundStyle(.black)
                            .lineLimit(1)
                    }
                }
            }
            // ラベルのセル (20行) の上端は実測で y 205
            // (箱の上端 199 から +6)。決定・選択・
            // キャンセルとも実機のフレームバッファで
            // 照合済み。
            placed(u: u, x: labelX, y: 205, w: labelW, h: 20,
                   alignment: .topLeading) {
                // 実機のキーガイドでは、カタカナは半角の字形で
                // 描かれる (STEP 選択画面ほか、ガイドに
                // 「キャンセル」が出る実機の撮影すべてで、
                // 半角カナの字形と差分ゼロで一致)。半角に
                // すると「キャンセル」は 5 字 × 10 = 50px に
                // なり、隣の箱までの空き (68px) に収まる。
                lcdBitmapOrText(
                    label.applyingTransform(.fullwidthToHalfwidth,
                                            reverse: false) ?? label,
                    kind: .menu, u: u, color: .white,
                    maxWidthPx: labelMaxPx,
                    fallbackFont: lcdSmallFont(
                        u: u, size: fGuide))
            }
        }
    }

    /// MONI のガイドの文言。分類一覧とフォーム、調整画面では
    /// 「戻る」、値の選択画面では実機どおり「キャンセル」。
    private var guideBackLabel: String {
        switch receiverState.screen {
        case .setCategory, .setItems, .memoryForm, .sqlAdjust,
             .mhzAdjust, .memoryFormNumber, .importFileList:
            return "戻る"
        default:
            return "キャンセル"
        }
    }

    /// 一覧画面（選択画面、セットモード、調整画面）の骨格。
    /// 調整画面（スケルチ、1MHz、メモリー番号）は実機の画面を
    /// 取り出せていないため未測定で、一覧の帯（y 59〜177）に
    /// 内容を置いている。
    @ViewBuilder
    private func listCanvas(u: CGFloat) -> some View {
        lcdHeader(u: u, title: screenTitle)
        switch receiverState.screen {
        case .sqlAdjust:
            sqlContent(u: u)
        case .mhzAdjust:
            mhzContent(u: u)
        case .memoryFormNumber:
            numberContent(u: u)
        default:
            if isGridScreen {
                gridCells(u: u)
            } else if isFormScreen {
                formCells(u: u)
            } else {
                singleCells(u: u)
            }
            pageIndicator(u: u)
        }
        if let notice = receiverState.notice {
            placed(u: u, x: 11, y: 181, w: 298, h: 17, alignment: .leading) {
                Text(notice)
                    .font(lcdSmallFont(u: u, size: fFrame))
                    .foregroundStyle(Color(white: 0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        guideBar(u: u)
    }

    private func sqlContent(u: CGFloat) -> some View {
        Group {
            placed(u: u, x: 11, y: 59, w: 200, h: 34, alignment: .leading) {
                Text("SQL \(receiverState.sqlLevel)")
                    .font(lcdDigitFont(u: u, size: 34))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            ForEach(0..<16, id: \.self) { index in
                placed(u: u, x: 11 + 18.6 * CGFloat(index), y: 110,
                       w: 15, h: 12) {
                    Rectangle().fill(
                        receiverState.sqlLevel * 16 / 33 > index
                            ? Color.white : Color(white: 0.25))
                }
            }
            placed(u: u, x: 11, y: 140, w: 298, h: 17, alignment: .leading) {
                Text("ダイヤルボタン / 2・8キーで調整 / MONI: 戻る")
                    .font(lcdSmallFont(u: u, size: fHint))
                    .foregroundStyle(Color(white: 0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private func mhzContent(u: CGFloat) -> some View {
        Group {
            placed(u: u, x: 11, y: 59, w: 200, h: 20, alignment: .leading) {
                Text("1MHz ステップ")
                    .font(lcdSmallFont(u: u, size: 20))
                    .foregroundStyle(Color(white: 0.8))
                    .lineLimit(1)
            }
            placed(u: u, x: 21, y: 103, w: 291, h: 51, alignment: .leading) {
                frequencyContent(u: u, hz: receiverState.vfoFrequencyHz)
            }
            placed(u: u, x: 11, y: 165, w: 298, h: 17, alignment: .leading) {
                Text("ダイヤルボタン / 2・8キーで調整 / MONI: 確定")
                    .font(lcdSmallFont(u: u, size: fHint))
                    .foregroundStyle(Color(white: 0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private func numberContent(u: CGFloat) -> some View {
        Group {
            placed(u: u, x: 11, y: 59, w: 200, h: 20, alignment: .leading) {
                Text("メモリー番号")
                    .font(lcdSmallFont(u: u, size: 20))
                    .foregroundStyle(Color(white: 0.8))
                    .lineLimit(1)
            }
            placed(u: u, x: 11, y: 88, w: 200, h: 56, alignment: .leading) {
                Text(String(format: "%03d",
                            receiverState.memoryForm?.number ?? 0))
                    .font(lcdDigitFont(u: u, size: 57))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            placed(u: u, x: 11, y: 160, w: 298, h: 17, alignment: .leading) {
                Text("ダイヤルボタン / 2・8キーで変更 / SET: 戻る")
                    .font(lcdSmallFont(u: u, size: fHint))
                    .foregroundStyle(Color(white: 0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private var screenTitle: String {
        switch receiverState.screen {
        case .receive: return ""
        case .modeGenre: return "MODE"
        case .modeDetail: return "MODE"
        case .stepSelect: return "STEP"
        case .memoryKindSelect: return "メモリー"
        case .memoryChannelList: return receiverState.browsingGroup.title
        case .memoryForm:
            return receiverState.memoryForm?.isEdit == true ? "EDIT" : "WRITE"
        case .memoryFormNumber: return "WRITE"
        case .memoryFormConfirm:
            return receiverState.memoryForm?.pending == .delete ? "削除" : "書込"
        case .setCategory, .setItems, .setValue: return "SETTING"
        case .recordingsList: return "録音データ"
        case .importFileList: return "読み込み"
        case .deviceList: return "接続先"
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
                // PC の T61受信ソフトの専用画面へ移る
                PanelKey(title: "PC", subtitle: "T61受信",
                         background: keyBackground) {
                    showingT61 = true
                }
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

/// LCD の点線を描く図形。dotW の幅の点を pitch の間隔で並べる
/// （横向きは高さ、縦向きは幅いっぱいの点になる）。
private struct LCDDots: Shape {
    var dotW: CGFloat
    var pitch: CGFloat
    var vertical: Bool = false

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if vertical {
            var y = rect.minY
            while y + dotW <= rect.maxY + 0.01 {
                path.addRect(CGRect(x: rect.minX, y: y,
                                    width: rect.width, height: dotW))
                y += pitch
            }
        } else {
            var x = rect.minX
            while x + dotW <= rect.maxX + 0.01 {
                path.addRect(CGRect(x: x, y: rect.minY,
                                    width: dotW, height: rect.height))
                x += pitch
            }
        }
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
    /// 効かない状態。薄く出し、押しても何も起きない
    /// （低群/高群ボタンで、ペアが無い周波数にいるとき）。
    var isDimmed: Bool = false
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
                .opacity(pressed && !isDimmed ? 0.55 : 1),
            in: RoundedRectangle(cornerRadius: 10))
        .opacity(isDimmed ? 0.35 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !pressed {
                        pressed = true
                        pressStartedAt = Date()
                        if !isDimmed { onPressDown?() }
                    }
                }
                .onEnded { _ in
                    pressed = false
                    let duration = pressStartedAt.map {
                        Date().timeIntervalSince($0)
                    } ?? 0
                    pressStartedAt = nil
                    if isDimmed { return }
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
