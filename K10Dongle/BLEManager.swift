import Foundation
import CoreBluetooth

/// UV-K10 Pro 本体との BLE 接続を担うセントラル。
///
/// 接続先は純正ファームの Bluetooth 透過サービス。
/// - サービス: 0000ff12-0000-1000-8000-00805f9b34fb
/// - fff1 = read / fff2 = write / fff3 = notify
///
/// 本体の広告に入っているのは名前だけで、サービス UUID では
/// 絞れない。名前も将来変わる前提のため、広告の段階では判定
/// しない。初回は見つかった機器の一覧から本人が選び、接続後
/// に透過サービスがある端末だけを本体と判定する。判定できた
/// 端末の識別子は SavedDeviceStore へ保存し、次回以降は
/// 識別子で取り戻して直接接続する（取り戻せない・接続でき
/// ない場合は選択式スキャンへ落ちる）。
///
/// 受信したバイト列はそのまま SessionRecorder へ渡す。
/// バイト列の意味づけ（フレームの切り分けや復号）はこの層では行わない。
///
/// バックグラウンド対応: Info.plist の UIBackgroundModes
/// （bluetooth-central）で、画面を閉じても接続と受信を続け
/// られる。あわせて CBCentralManager に復元用の識別子を渡し、
/// アプリがシステムに終了させられても、BLE のイベントで
/// 起こされたときに willRestoreState で接続中だった端末と
/// 特性を取り戻して購読を再開する。
final class BLEManager: NSObject, ObservableObject {
    enum ConnectionState: Equatable {
        case bluetoothUnavailable
        case idle
        case scanning
        case connecting
        case connected
        case subscribed

        var label: String {
            switch self {
            case .bluetoothUnavailable: return "Bluetooth使用不可"
            case .idle: return "未接続"
            case .scanning: return "スキャン中"
            case .connecting: return "接続中"
            case .connected: return "接続済み"
            case .subscribed: return "購読中"
            }
        }
    }

    /// 選択式スキャンで見つかった機器（表示用）。
    /// 名前は広告名をそのまま使い、判定には使わない。
    struct DiscoveredDevice: Identifiable, Equatable {
        let id: UUID
        var name: String
        var rssi: Int
    }

    static let serviceUUID = CBUUID(string: "0000ff12-0000-1000-8000-00805f9b34fb")
    /// 状態の復元用の識別子。CBCentralManager の生成時に渡す。
    static let restoreIdentifier = "k10dongle.central"
    static let readCharacteristicUUID = CBUUID(string: "0000fff1-0000-1000-8000-00805f9b34fb")
    static let writeCharacteristicUUID = CBUUID(string: "0000fff2-0000-1000-8000-00805f9b34fb")
    static let notifyCharacteristicUUID = CBUUID(string: "0000fff3-0000-1000-8000-00805f9b34fb")

    @Published private(set) var connectionState: ConnectionState = .idle {
        didSet { refreshConnectionWatchdog() }
    }
    /// 直近に読み取れた接続 RSSI（dBm）。チャンク保存時の目安に使う。
    @Published private(set) var lastRSSI: Int?
    /// 受信した累計バイト数（表示用）
    @Published private(set) var receivedByteCount: Int = 0
    /// 選択式スキャンで見つかった機器の一覧（発見順）
    @Published private(set) var discoveredDevices: [DiscoveredDevice] = []
    /// 選択式スキャンの実行中（候補の棄却でスキャンへ戻る間も
    /// 含む）。画面側はこの間、一覧を出す。
    @Published private(set) var selectionActive = false
    /// 書き込みに失敗した累計回数（応答あり書き込みのエラー
    /// 通知と、書けない特性への送信の分）。送信キューから
    /// 落とした分は droppedWriteCount に分けて数える。
    @Published private(set) var writeErrorCount: Int = 0
    /// 直近の書き込みエラーの内容（記録用。画面には出さない）。
    @Published private(set) var lastWriteError: String?
    /// 送信キューが上限を超えて落としたフレームの累計数。
    @Published private(set) var droppedWriteCount: Int = 0
    /// 購読まで届いた実績があるかどうか（端末に保存する）。
    /// アプリがバックグラウンドでシステムに終了させられ、
    /// 接続も落ちた状態で戻ってきたときに、再接続を試みる
    /// 根拠にする。本人が切断したときだけ下ろす（相手から
    /// 切れた場合は残し、戻ってきたときにやり直せるように
    /// する）。
    private(set) var wasConnected = UserDefaults.standard.bool(
        forKey: BLEManager.wasConnectedDefaultsKey)
    static let wasConnectedDefaultsKey = "wasConnectedToDevice"

    private func setWasConnected(_ value: Bool) {
        wasConnected = value
        UserDefaults.standard.set(value, forKey: Self.wasConnectedDefaultsKey)
    }

    /// notify で届いたバイト列を受け取る先。ContentView が SessionRecorder をつなぐ。
    var onReceive: ((Data) -> Void)?
    /// 本人が選んだ機器に透過サービスが無く、候補を棄却した
    /// ときの通知先。画面側が「違います」の表示に使う。
    var onCandidateRejected: (() -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var readCharacteristic: CBCharacteristic?
    /// 応答なし書き込みの送信キュー（BLEWriteQueue）。
    private let writeQueue = BLEWriteQueue()
    /// 制御フレーム専用の送信キュー（BLEControlWriteQueue）。
    /// 応答あり書き込みを1件ずつ順番に送るために使う。
    private let controlQueue = BLEControlWriteQueue()
    /// 制御書き込みの応答待ちの制限時間（秒）。この時間内に
    /// didWriteValueFor が戻らなければ、書き込みが失敗した
    /// ものとして専用キュー側の送り直しへ進める。完了が
    /// 戻らない1件で、後ろの制御全部が止まり続ける形を
    /// なくすため（0.53 の回帰対策）。
    static let controlWriteTimeout: TimeInterval = 3.0
    private var controlWriteTimer: Timer?
    /// 接続の進み具合の見張りのタイマー。.connecting /
    /// .connected の間だけ張り、制限時間内に次の状態へ
    /// 進まなければ connectionWatchdogFired が接続試行を
    /// 取り消して未接続へ戻す。
    private var connectionWatchdogTimer: Timer?
    /// 復元で引き受けた接続試行を取り消した相手の識別子。
    /// 取り消しへの切断コールバックが後から来たら、識別子
    /// で照合して飲み込む（新しい試行や選択式スキャンが
    /// 既に進んでいるため、既定の切断処理で巻き戻さない）。
    /// 接続が成立するか失敗したら印は下ろす。
    private var restoreCancelTargetID: UUID?
    private var rssiTimer: Timer?
    /// 発見した端末の実体（識別子→端末）。一覧で選ばれた
    /// 端末へ接続するために保持する。
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    /// 一覧で選ばれた候補を確認中（サービスの有無で判定する）
    private var verifyingCandidate = false
    /// 保存済みの識別子で直接接続を試行中
    private var connectingSavedDevice = false
    /// 候補の棄却として切断した（切断イベントでスキャンへ戻す）
    private var rejectingCandidate = false
    /// 保存済み端末の確認が失敗し、切断イベントで選択式
    /// スキャンへ落ちる
    private var fallbackToSelectionOnDisconnect = false
    /// 本人の操作による切断（切断イベントで未接続へ戻す）
    private var userInitiatedDisconnect = false
    /// 状態の復元で引き受けた接続を確認中。サービスの確認が
    /// 取れたら識別子を保存し直し、取れなければ切断して
    /// 未接続へ戻す。
    private var restoringConnection = false
    /// 選び直しの切断（切断イベントで選択式スキャンを始める）
    private var reselectAfterDisconnect = false

    override init() {
        super.init()
        central = CBCentralManager(
            delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey:
                        Self.restoreIdentifier])
    }

    // MARK: - 操作

    /// 「接続する」の入口。保存済みの識別子があれば、その
    /// 端末を取り戻して直接接続を試みる。取り戻せなければ
    /// 選択式スキャンへ進む。保存が無ければ選択式スキャン。
    func startScan() {
        guard central.state == .poweredOn else {
            connectionState = .bluetoothUnavailable
            return
        }
        switch SavedDeviceStore.plan(
            savedIdentifier: SavedDeviceStore.load()) {
        case .direct(let identifier):
            if let saved = central.retrievePeripherals(
                withIdentifiers: [identifier]).first {
                peripheral = saved
                connectingSavedDevice = true
                connectionState = .connecting
                BLELogStore.shared.recordConnection(
                    stage: "connecting", detail: "savedDevice")
                central.connect(saved, options: nil)
            } else {
                beginSelectionScan()
            }
        case .selection:
            beginSelectionScan()
        }
    }

    func stopScan() {
        central.stopScan()
        selectionActive = false
        if connectionState == .scanning {
            connectionState = .idle
            BLELogStore.shared.recordConnection(stage: "scanStop")
        }
    }

    func disconnect() {
        setWasConnected(false)
        BLELogStore.shared.recordConnection(stage: "disconnectRequested")
        if let peripheral {
            userInitiatedDisconnect = true
            central.cancelPeripheralConnection(peripheral)
        }
        selectionActive = false
    }

    /// フォアグラウンドへ戻ってきたときに ContentView から
    /// 呼ばれる。購読していた実績があるのに未接続へ落ちて
    /// いたら、保存済み端末への直接接続からやり直す
    /// （startScan が識別子で取り戻す）。接続中・接続処理中・
    /// 実績が無いときは何もしない。
    /// バックグラウンドで切れた接続は、戻ってきたときに
    /// ここでしか回復のきっかけが無かった（従来は scenePhase
    /// の変化で何もしていなかった）。
    func reconnectIfNeeded() {
        guard wasConnected, connectionState == .idle else { return }
        startScan()
    }

    /// 一覧で選ばれた機器へ接続し、透過サービスの有無で
    /// 本体かどうかを確認する。
    func connectToDevice(id: UUID) {
        guard selectionActive,
              let target = discoveredPeripherals[id] else { return }
        central.stopScan()
        selectionActive = false
        peripheral = target
        verifyingCandidate = true
        connectionState = .connecting
        BLELogStore.shared.recordConnection(
            stage: "connecting", detail: "selected")
        central.connect(target, options: nil)
    }

    /// 保存した識別子を消して、選択式スキャンから選び直す。
    /// 接続中なら切断してからスキャンを始める。
    func reselectDevice() {
        setWasConnected(false)
        SavedDeviceStore.clear()
        if let peripheral,
           connectionState == .connecting
            || connectionState == .connected
            || connectionState == .subscribed {
            reselectAfterDisconnect = true
            BLELogStore.shared.recordConnection(
                stage: "reselect", detail: "afterDisconnect")
            central.cancelPeripheralConnection(peripheral)
        } else {
            BLELogStore.shared.recordConnection(
                stage: "reselect", detail: "immediate")
            central.stopScan()
            beginSelectionScan()
        }
    }

    /// 保存済みの識別子があるか（画面側の表示判定用）
    var hasSavedDevice: Bool {
        SavedDeviceStore.load() != nil
    }

    /// fff2 へ制御フレームを書き込む。種別723の制御は
    /// この関数を通す。生存の合図（動作 0xFF）と、接続
    /// 確立までの送信（種別700、種別720）は従来の write
    /// から出す（接続確立をこの経路の完了待ちに依存させ
    /// ないため。0.53 の回帰対策）。
    ///
    /// 送り方は、同じ iPhone の nRF Connect から応答あり
    /// 書き込みで送った動作7の枠が本体に届いた実証
    /// （2026-12-09）に合わせる。応答ありで、制御専用キュー
    /// （BLEControlWriteQueue）を通して1件ずつ順番に送る。
    /// 応答の完了（didWriteValueFor）で次を出す。
    /// 応答なし書き込み＋汎用キューで送っていた頃（0.47〜
    /// 0.50）は、アプリからの動作6・動作7が一度も届かなかった。
    /// 特性が応答ありに非対応の場合だけ、従来の経路（write）
    /// へ落とす。未接続で送れない場合も、無言で捨てずに
    /// 書き込みエラーとして記録する。
    func writeControl(_ data: Data) {
        guard peripheral != nil, let writeCharacteristic else {
            writeErrorCount += 1
            lastWriteError = "未接続のため制御フレームを送れなかった"
            BLELogStore.shared.recordWriteResult(
                ok: false, error: lastWriteError, frame: data)
            return
        }
        switch BLEControlWriteSelection.kind(
            write: writeCharacteristic.properties.contains(.write),
            writeWithoutResponse: writeCharacteristic.properties
                .contains(.writeWithoutResponse)) {
        case .withResponse:
            controlQueue.enqueue(data)
            pumpControlQueue()
        case .withoutResponse:
            write(data)
        case nil:
            writeErrorCount += 1
            lastWriteError = "書き込みに対応していない特性への送信"
            BLELogStore.shared.recordWriteResult(
                ok: false, error: lastWriteError, frame: data)
        }
    }

    /// 制御専用キューから次のフレームを取り出して、応答あり
    /// 書き込みで送る。応答待ちの間は beginNext が nil を
    /// 返すため、同時に2件は出ない。実際に送ったら、応答
    /// 待ちの制限時間のタイマーを張る（送らなかったときは
    /// 張り直さない。応答待ちの期限は最初の送信からのもの）。
    private func pumpControlQueue() {
        guard let peripheral, let writeCharacteristic else { return }
        guard let next = controlQueue.beginNext() else { return }
        peripheral.writeValue(next, for: writeCharacteristic,
                              type: .withResponse)
        BLELogStore.shared.recordSent(
            frame: next, writeKind: .withResponse, route: .control)
        controlWriteTimer?.invalidate()
        controlWriteTimer = Timer.scheduledTimer(
            withTimeInterval: Self.controlWriteTimeout, repeats: false
        ) { [weak self] _ in
            guard let self else { return }
            // 制限時間内に完了が戻らなかった。失敗として
            // 扱い、専用キューの送り直し（上限あり）へ進めて
            // 次を出す。
            let frame = self.controlQueue.inFlightFrame
            let attempts = self.controlQueue.inFlightAttempts + 1
            let willRetry = self.controlQueue.failInFlight()
            BLELogStore.shared.recordControlRetry(
                frame: frame, attempts: attempts,
                gaveUp: !willRetry, reason: "timeout")
            self.pumpControlQueue()
        }
    }

    /// fff2 へ書き込む。生存の合図（種別723の動作 0xFF）の
    /// 送信だけがこの関数を通す。それ以外は writeControl を
    /// 使うこと（応答なし書き込みは合図だけに限る）。
    ///
    /// 特性が応答なし書き込みに対応していれば応答なしで書く。
    /// 応答ありは CoreBluetooth の中で1件ずつしか進まず、周期
    /// 送信のキープアライブが後ろの送信を塞がないようにする
    /// ため。応答なしの場合は送信キューへ入れて、相手が受け
    /// 付けられる分だけ流す（残りは
    /// peripheralIsReady(toSendWriteWithoutResponse:) で再開）。
    /// 応答なしに対応していない特性だけ、従来どおり応答ありで書く。
    func write(_ data: Data) {
        guard let peripheral, let writeCharacteristic else { return }
        switch BLEWriteSelection.kind(
            writeWithoutResponse: writeCharacteristic.properties
                .contains(.writeWithoutResponse),
            write: writeCharacteristic.properties.contains(.write)) {
        case .withoutResponse:
            let dropped = writeQueue.enqueue(data)
            droppedWriteCount += dropped
            BLELogStore.shared.recordDroppedWrites(count: dropped)
            flushWriteQueue()
        case .withResponse:
            peripheral.writeValue(data, for: writeCharacteristic,
                                  type: .withResponse)
            BLELogStore.shared.recordSent(
                frame: data, writeKind: .withResponse,
                route: BLELogStore.route(forFrame: data))
        case nil:
            writeErrorCount += 1
            lastWriteError = "書き込みに対応していない特性への送信"
            BLELogStore.shared.recordWriteResult(
                ok: false, error: lastWriteError, frame: data)
        }
    }

    /// 送信キューにたまったフレームを、相手が受け付けられる間
    /// だけ先頭から流す。
    private func flushWriteQueue() {
        guard let peripheral, let writeCharacteristic else { return }
        while peripheral.canSendWriteWithoutResponse,
              let next = writeQueue.dequeue() {
            peripheral.writeValue(next, for: writeCharacteristic,
                                  type: .withoutResponse)
            BLELogStore.shared.recordSent(
                frame: next, writeKind: .withoutResponse,
                route: BLELogStore.route(forFrame: next))
        }
    }

    /// fff1 を読む。結果は delegate 経由で onRead へ渡す（必要になったら使う）。
    var onRead: ((Data) -> Void)?
    func readValue() {
        guard let peripheral, let readCharacteristic else { return }
        peripheral.readValue(for: readCharacteristic)
    }

    // MARK: - 内部

    /// 選択式スキャンを始める。広告にサービス UUID が含まれ
    /// ないため絞り込みなしで探し、見つかった機器は一覧へ
    /// 積む。判定は広告では行わない。
    private func beginSelectionScan() {
        discoveredDevices = []
        discoveredPeripherals = [:]
        selectionActive = true
        connectionState = .scanning
        BLELogStore.shared.recordConnection(stage: "scanStart")
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    private func beginRSSIPolling() {
        rssiTimer?.invalidate()
        rssiTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.peripheral?.readRSSI()
        }
    }

    private func endRSSIPolling() {
        rssiTimer?.invalidate()
        rssiTimer = nil
        lastRSSI = nil
    }

    /// 接続状態の写し（見張りの判定用）。
    private var connectionPhase: ConnectionPhase {
        switch connectionState {
        case .bluetoothUnavailable: return .unavailable
        case .idle: return .idle
        case .scanning: return .scanning
        case .connecting: return .connecting
        case .connected: return .connected
        case .subscribed: return .subscribed
        }
    }

    /// 端末の接続状態の写し（復元の判定用）。
    private static func phase(
        of state: CBPeripheralState) -> RestoredPeripheralPhase {
        switch state {
        case .connected: return .connected
        case .connecting: return .connecting
        case .disconnecting: return .disconnecting
        case .disconnected: return .disconnected
        @unknown default: return .disconnected
        }
    }

    /// 接続の進み具合の見張りを、現在の状態に合わせて
    /// 張り直す。connectionState の didSet から呼ばれる。
    /// .connecting / .connected の間だけタイマーを張り、
    /// 状態が進むたびに張り直す（段階ごとに制限時間を
    /// 与える）。購読まで届くか、対象外の状態へ移れば解く。
    private func refreshConnectionWatchdog() {
        connectionWatchdogTimer?.invalidate()
        connectionWatchdogTimer = nil
        guard ConnectionWatchdogPolicy.needsWatchdog(connectionPhase)
        else { return }
        connectionWatchdogTimer = Timer.scheduledTimer(
            withTimeInterval: ConnectionWatchdogPolicy.timeout,
            repeats: false
        ) { [weak self] _ in
            self?.connectionWatchdogFired()
        }
    }

    /// .connecting / .connected のまま制限時間内に進展が
    /// 無かった。接続試行を取り消して未接続へ戻す。戻した
    /// あとは通常どおり「接続する」からやり直せる。
    /// 取り消しへの切断コールバックが後から来ても、進行中
    /// の印は下ろしてあるため、既定の分岐で未接続へ戻る
    /// だけで害はない。
    private func connectionWatchdogFired() {
        BLELogStore.shared.recordConnection(
            stage: "watchdogTimeout", detail: connectionState.label)
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        verifyingCandidate = false
        connectingSavedDevice = false
        rejectingCandidate = false
        fallbackToSelectionOnDisconnect = false
        reselectAfterDisconnect = false
        userInitiatedDisconnect = false
        restoreCancelTargetID = nil
        selectionActive = false
        clearConnection()
        connectionState = .idle
    }

    private func clearConnection() {
        peripheral = nil
        writeCharacteristic = nil
        readCharacteristic = nil
        writeQueue.clear()
        controlQueue.clear()
        controlWriteTimer?.invalidate()
        controlWriteTimer = nil
        restoringConnection = false
        endRSSIPolling()
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            connectionState = .bluetoothUnavailable
            BLELogStore.shared.recordConnection(
                stage: "centralState", detail: "unavailable")
        } else if connectionState == .bluetoothUnavailable {
            connectionState = .idle
            BLELogStore.shared.recordConnection(
                stage: "centralState", detail: "poweredOn")
        }
    }

    /// 状態の復元。アプリがシステムに終了させられ、BLE の
    /// イベントで起こし直されたときに呼ばれる。接続中だった
    /// 端末があれば引き受け、サービスの確認からやり直して
    /// 購読まで戻す。確認が取れなければ切断して未接続へ戻す
    /// （購読中のまま表示が残ることはない）。
    /// 端末が無く、スキャン中だった形跡だけがある場合は、
    /// 一覧の表示状態だけを戻す。
    ///
    /// 接続試行の途中（connecting／disconnecting）で復元
    /// された端末は引き継がない。そのまま待っても接続完了
    /// も失敗も返らず、.connecting に張り付いた実績がある
    /// ため（0.57 の実機症状）。振る舞いは
    /// ConnectionRestore.action で決め、保存済みの端末なら
    /// いったん取り消して直接接続を試み直し、そうでなければ
    /// 取り消して選択式スキャンへ落とす。どちらも、進展が
    /// 無ければ見張りが未接続へ戻す。
    func centralManager(_ central: CBCentralManager,
                        willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey]
            as? [CBPeripheral] ?? []
        let wasScanning =
            dict[CBCentralManagerRestoredStateScanServicesKey] != nil
        guard let target = restored.first else {
            BLELogStore.shared.recordConnection(
                stage: "restore",
                detail: wasScanning ? "noPeripheral scan" : "noPeripheral")
            if wasScanning {
                selectionActive = true
                connectionState = .scanning
            }
            return
        }
        let phase = Self.phase(of: target.state)
        let isSaved = target.identifier == SavedDeviceStore.load()
        let action = ConnectionRestore.action(
            phase: phase, isSavedDevice: isSaved)
        BLELogStore.shared.recordConnection(
            stage: "restore",
            detail: "phase=\(phase) saved=\(isSaved) action=\(action)")
        peripheral = target
        target.delegate = self
        switch action {
        case .resumeConnected:
            restoringConnection = true
            connectionState = .connected
            target.discoverServices([Self.serviceUUID])
            beginRSSIPolling()
        case .retryDirect:
            restoringConnection = true
            connectingSavedDevice = true
            if phase == .connecting || phase == .disconnecting {
                // 接続試行の途中で復元された。試行は引き
                // 継がず、いったん取り消してから試み直す。
                // 取り消しへの切断コールバックが後から
                // 来たら、識別子で照合して飲み込む。
                restoreCancelTargetID = target.identifier
                central.cancelPeripheralConnection(target)
            }
            connectionState = .connecting
            central.connect(target, options: nil)
        case .selectionScan:
            // 接続試行の途中で復元されたが、保存済みの
            // 端末ではない。試行を取り消して、選択式
            // スキャンへ落とす。取り消しへの切断コール
            // バックは識別子で照合して飲み込む。
            central.cancelPeripheralConnection(target)
            clearConnection()
            restoreCancelTargetID = target.identifier
            beginSelectionScan()
        case .leaveDisconnected:
            restoringConnection = false
            peripheral = nil
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard selectionActive else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name ?? "名称不明"
        discoveredPeripherals[peripheral.identifier] = peripheral
        if let index = discoveredDevices.firstIndex(
            where: { $0.id == peripheral.identifier }) {
            discoveredDevices[index].name = name
            discoveredDevices[index].rssi = RSSI.intValue
        } else {
            discoveredDevices.append(DiscoveredDevice(
                id: peripheral.identifier,
                name: name,
                rssi: RSSI.intValue))
            BLELogStore.shared.recordConnection(
                stage: "discovered", detail: name)
        }
        lastRSSI = RSSI.intValue
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // 接続が成立した。復元の取り消しへの切断コール
        // バックが来る見込みは無くなったので印を下ろす
        // （このあとの本物の切断を飲み込まないため）。
        restoreCancelTargetID = nil
        connectionState = .connected
        BLELogStore.shared.recordConnection(stage: "connected")
        peripheral.delegate = self
        peripheral.discoverServices([Self.serviceUUID])
        beginRSSIPolling()
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        restoreCancelTargetID = nil
        BLELogStore.shared.recordConnection(
            stage: "connectFailed", error: error?.localizedDescription)
        restoringConnection = false
        if connectingSavedDevice {
            // 保存済みの端末へつながらなかったら、選択式
            // スキャンへ落ちる。
            connectingSavedDevice = false
            self.peripheral = nil
            beginSelectionScan()
        } else if verifyingCandidate {
            verifyingCandidate = false
            self.peripheral = nil
            onCandidateRejected?()
            beginSelectionScan()
        } else {
            connectionState = .idle
            self.peripheral = nil
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        if restoreCancelTargetID == peripheral.identifier {
            // 復元で引き受けた接続試行を取り消したことへの
            // 切断。新しい試行か選択式スキャンが既に進んで
            // いるので、ここでは状態に触らない。
            restoreCancelTargetID = nil
            BLELogStore.shared.recordConnection(
                stage: "disconnected", detail: "restoreCancel",
                error: error?.localizedDescription)
            return
        }
        BLELogStore.shared.recordConnection(
            stage: "disconnected", error: error?.localizedDescription)
        if rejectingCandidate {
            // 候補の棄却。未接続には戻さず、スキャン中を
            // 維持したまま一覧へ戻る。
            rejectingCandidate = false
            verifyingCandidate = false
            clearConnection()
            onCandidateRejected?()
            beginSelectionScan()
            return
        }
        if fallbackToSelectionOnDisconnect {
            fallbackToSelectionOnDisconnect = false
            connectingSavedDevice = false
            clearConnection()
            beginSelectionScan()
            return
        }
        if reselectAfterDisconnect {
            reselectAfterDisconnect = false
            clearConnection()
            beginSelectionScan()
            return
        }
        if verifyingCandidate {
            // 確認の途中で相手から切れた場合も候補の棄却と
            // 同じ扱いにして、一覧へ戻る。
            verifyingCandidate = false
            clearConnection()
            onCandidateRejected?()
            beginSelectionScan()
            return
        }
        if connectingSavedDevice {
            connectingSavedDevice = false
            clearConnection()
            beginSelectionScan()
            return
        }
        userInitiatedDisconnect = false
        clearConnection()
        connectionState = .idle
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        guard error == nil,
              services.contains(where: { $0.uuid == Self.serviceUUID })
        else {
            handleServiceVerificationFailed(peripheral)
            return
        }
        handleServiceVerified(peripheral)
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics(
                [Self.readCharacteristicUUID, Self.writeCharacteristicUUID, Self.notifyCharacteristicUUID],
                for: service)
        }
    }

    /// 透過サービスを確認できた。本人選択の候補なら、その
    /// 識別子を保存して次回から直接接続できるようにする。
    /// 状態の復元で引き受けた接続も、確認が取れた時点で
    /// 識別子を保存し直す。
    private func handleServiceVerified(_ peripheral: CBPeripheral) {
        if verifyingCandidate {
            verifyingCandidate = false
            SavedDeviceStore.save(peripheral.identifier)
        }
        if restoringConnection {
            restoringConnection = false
            SavedDeviceStore.save(peripheral.identifier)
        }
        if connectingSavedDevice {
            connectingSavedDevice = false
        }
    }

    /// 透過サービスが無い端末だった。候補は切断して一覧へ
    /// 戻り、保存済み端末の場合は選択式スキャンへ落ちる。
    /// 状態の復元で引き受けた接続は、切断して未接続へ戻す。
    private func handleServiceVerificationFailed(_ peripheral: CBPeripheral) {
        if verifyingCandidate {
            rejectingCandidate = true
            central.cancelPeripheralConnection(peripheral)
        } else if connectingSavedDevice {
            fallbackToSelectionOnDisconnect = true
            central.cancelPeripheralConnection(peripheral)
        } else if restoringConnection {
            // 切断イベントの既定の分岐で未接続へ戻る。
            // restoringConnection は clearConnection で下りる。
            central.cancelPeripheralConnection(peripheral)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            switch characteristic.uuid {
            case Self.readCharacteristicUUID:
                readCharacteristic = characteristic
            case Self.writeCharacteristicUUID:
                writeCharacteristic = characteristic
            case Self.notifyCharacteristicUUID:
                peripheral.setNotifyValue(true, for: characteristic)
            default:
                break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if characteristic.uuid == Self.notifyCharacteristicUUID, characteristic.isNotifying {
            connectionState = .subscribed
            setWasConnected(true)
            BLELogStore.shared.recordConnection(stage: "subscribed")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let value = characteristic.value else { return }
        switch characteristic.uuid {
        case Self.notifyCharacteristicUUID:
            receivedByteCount += value.count
            onReceive?(value)
        case Self.readCharacteristicUUID:
            onRead?(value)
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        lastRSSI = RSSI.intValue
    }

    /// 応答なし書き込みの受け付けが再開したときに呼ばれる。
    /// 送信キューに残っているフレームを古いものから流し直す。
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        flushWriteQueue()
    }

    /// 応答あり書き込みの完了通知。エラーがあれば記録に残す。
    /// 以前はこの delegate 自体を実装しておらず、書き込みの
    /// 完了も失敗も見えていなかった。
    /// 制御フレームはこの完了を合図に、専用キューの次を出す
    /// （1件ずつ順番に送るため）。エラーで戻ってきた制御
    /// フレームは、専用キューが上限まで先頭へ戻して送り直す。
    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        // 制御書き込みへの完了なら、応答待ちの制限時間は
        // ここで解ける。制御以外の応答あり書き込み（従来
        // 経路の予備形）への完了でも、タイマーが残っていれば
        // 解いておく（完了が来たのに期限切れとして送り直す
        // 形を避ける）。
        controlWriteTimer?.invalidate()
        controlWriteTimer = nil
        // 診断記録用に、完了が戻る前の応答待ちフレームを
        // 押さえておく（結果がどの枠へのものかを残すため）。
        let frame = controlQueue.inFlightFrame
        if let error {
            writeErrorCount += 1
            lastWriteError = error.localizedDescription
            BLELogStore.shared.recordWriteResult(
                ok: false, error: error.localizedDescription, frame: frame)
            let attempts = controlQueue.inFlightAttempts + 1
            let willRetry = controlQueue.failInFlight()
            if frame != nil {
                BLELogStore.shared.recordControlRetry(
                    frame: frame, attempts: attempts,
                    gaveUp: !willRetry, reason: "writeError")
            }
        } else {
            BLELogStore.shared.recordWriteResult(ok: true, error: nil, frame: frame)
            controlQueue.completeInFlight()
        }
        pumpControlQueue()
    }
}
