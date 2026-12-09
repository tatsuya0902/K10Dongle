import Foundation
import CoreBluetooth

/// UV-K10 Pro 本体との BLE 接続を担うセントラル。
///
/// 接続先は純正ファームの Bluetooth 透過サービス。
/// - サービス: 0000ff12-0000-1000-8000-00805f9b34fb
/// - fff1 = read / fff2 = write / fff3 = notify
///
/// 本体の広告に入っているのは名前だけで、サービス UUID では
/// 絞れない。初回は見つかった機器の一覧から本人が選び、接続後
/// に透過サービスがある端末だけを本体と判定する。判定できた
/// 端末の識別子は SavedDeviceStore へ保存し、次回以降は
/// 識別子で取り戻して直接接続する。
///
/// 0.58 の変更（CLAUDE-REPLY-20261209-2335）:
/// - 送信は全部「間隔をあけて1件ずつ・応答なし」（PacedWriteQueue）。
///   応答なしの上限を超える枠（700・720）だけ応答ありで1回送り、
///   送り直しはしない（指摘1・6）
/// - 状態の復元は、電源オン（poweredOn）になってから処理する
///   （指摘2）
/// - 本人の操作でない切断は、その場で保留接続を張り直す
///   （指摘3。iOS の接続要求は期限なしで、バックグラウンドでも働く）
/// - 選び直し・切断のボタンは、切断イベントを待たずにその場で
///   片付ける（指摘2・5）
/// - 接続から購読まで10秒の見張り。進まなければ切断して張り直す
///   （指摘5）
/// - 節目と状態遷移を全部記録する（指摘10）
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

    struct DiscoveredDevice: Identifiable, Equatable {
        let id: UUID
        var name: String
        var rssi: Int
    }

    static let serviceUUID = CBUUID(string: "0000ff12-0000-1000-8000-00805f9b34fb")
    static let restoreIdentifier = "k10dongle.central"
    static let readCharacteristicUUID = CBUUID(string: "0000fff1-0000-1000-8000-00805f9b34fb")
    static let writeCharacteristicUUID = CBUUID(string: "0000fff2-0000-1000-8000-00805f9b34fb")
    static let notifyCharacteristicUUID = CBUUID(string: "0000fff3-0000-1000-8000-00805f9b34fb")

    /// 送信の間隔（秒）。前の送信からこれだけあけて次を出す。
    static let txSpacing: TimeInterval = 0.15
    /// 応答ありで送った大きい枠（700・720）の完了待ちの上限（秒）。
    /// 過ぎても送り直さず、次へ進む。
    static let longWriteTimeout: TimeInterval = 3.0
    /// 旧版の定数（検証ハーネスが参照している場合の互換用）。
    static let controlWriteTimeout: TimeInterval = longWriteTimeout
    /// 接続（didConnect）から購読成立までの見張り（秒）。
    static let subscribeTimeout: TimeInterval = 10.0
    /// 自動再接続の要求が失敗したときに張り直すまでの間（秒）。
    static let reconnectRetryDelay: TimeInterval = 2.0

    @Published private(set) var connectionState: ConnectionState = .idle
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var receivedByteCount: Int = 0
    @Published private(set) var discoveredDevices: [DiscoveredDevice] = []
    @Published private(set) var selectionActive = false
    @Published private(set) var writeErrorCount: Int = 0
    @Published private(set) var lastWriteError: String?
    @Published private(set) var droppedWriteCount: Int = 0
    /// 相手から切れて、保留接続で戻るのを待っている間（表示用）。
    /// connectionState は .connecting。
    @Published private(set) var waitingForReconnect = false

    private(set) var wasConnected = UserDefaults.standard.bool(
        forKey: BLEManager.wasConnectedDefaultsKey)
    static let wasConnectedDefaultsKey = "wasConnectedToDevice"

    private func setWasConnected(_ value: Bool) {
        wasConnected = value
        UserDefaults.standard.set(value, forKey: Self.wasConnectedDefaultsKey)
    }

    var onReceive: ((Data) -> Void)?
    var onCandidateRejected: (() -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var readCharacteristic: CBCharacteristic?

    /// 送信キュー（間隔をあけて1件ずつ）。
    private let txQueue = PacedWriteQueue()
    private var paceTimer: Timer?
    private var lastTxAt: Date?
    /// 応答ありで送った大きい枠の完了待ち（1件だけ）。
    private var longWriteFrame: Data?
    private var longWriteTimer: Timer?

    private var rssiTimer: Timer?
    private var subscribeWatchdog: Timer?

    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var verifyingCandidate = false
    private var connectingSavedDevice = false
    private var rejectingCandidate = false
    private var fallbackToSelectionOnDisconnect = false
    private var restoringConnection = false
    /// willRestoreState で受け取り、poweredOn で処理する端末。
    private var pendingRestore: CBPeripheral?
    /// スキャン中だった形跡だけで復元された（poweredOn でスキャンし直す）。
    private var pendingScanRestore = false
    /// こちらで片付け済みの端末。後から来た切断イベントは無視する。
    private var ignoreDisconnectFor: UUID?

    override init() {
        super.init()
        central = CBCentralManager(
            delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey:
                        Self.restoreIdentifier])
    }

    // MARK: - 記録

    private func log(_ stage: String, _ detail: String? = nil,
                     error: Error? = nil) {
        BLELogStore.shared.recordConnection(
            stage: stage, detail: detail,
            error: error?.localizedDescription)
    }

    private func setState(_ newState: ConnectionState, _ reason: String) {
        if connectionState != newState {
            log("state", "\(connectionState)->\(newState) \(reason)")
        }
        connectionState = newState
    }

    private static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .unknown: return "unknown"
        case .resetting: return "resetting"
        case .unsupported: return "unsupported"
        case .unauthorized: return "unauthorized"
        case .poweredOff: return "poweredOff"
        case .poweredOn: return "poweredOn"
        @unknown default: return "other"
        }
    }

    private static func describe(_ state: CBPeripheralState) -> String {
        switch state {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnecting: return "disconnecting"
        @unknown default: return "other"
        }
    }

    // MARK: - 操作

    func startScan() {
        log("op.startScan",
            "central=\(Self.describe(central.state)) state=\(connectionState)")
        guard central.state == .poweredOn else {
            setState(.bluetoothUnavailable, "startScan:notPoweredOn")
            return
        }
        switch connectionState {
        case .connecting, .connected, .subscribed:
            // 接続処理が進行中（見張り・保留接続がある）なので重ねない。
            log("op.startScan.ignored", "\(connectionState)")
            return
        default:
            break
        }
        switch SavedDeviceStore.plan(
            savedIdentifier: SavedDeviceStore.load()) {
        case .direct(let identifier):
            if let saved = central.retrievePeripherals(
                withIdentifiers: [identifier]).first {
                peripheral = saved
                saved.delegate = self
                connectingSavedDevice = true
                setState(.connecting, "savedDevice")
                central.connect(saved, options: nil)
            } else {
                log("op.startScan.retrieveFailed")
                beginSelectionScan()
            }
        case .selection:
            beginSelectionScan()
        }
    }

    func stopScan() {
        log("op.stopScan")
        central.stopScan()
        selectionActive = false
        if connectionState == .scanning {
            setState(.idle, "stopScan")
        }
    }

    /// 本人の切断。切断イベントを待たずにその場で片付ける。
    func disconnect() {
        log("op.disconnect", "state=\(connectionState)")
        setWasConnected(false)
        selectionActive = false
        central.stopScan()
        abandonCurrentPeripheral()
        resetFlags()
        setState(.idle, "userDisconnect")
    }

    func reconnectIfNeeded() {
        log("op.reconnectIfNeeded",
            "wasConnected=\(wasConnected) state=\(connectionState)")
        guard wasConnected, connectionState == .idle else { return }
        startScan()
    }

    func connectToDevice(id: UUID) {
        log("op.connectToDevice")
        guard selectionActive,
              let target = discoveredPeripherals[id] else { return }
        central.stopScan()
        selectionActive = false
        peripheral = target
        target.delegate = self
        verifyingCandidate = true
        setState(.connecting, "selected")
        central.connect(target, options: nil)
    }

    /// 保存した識別子を消して、選択式スキャンから選び直す。
    /// 切断イベントを待たずにその場でスキャンへ進む。
    func reselectDevice() {
        log("op.reselect", "state=\(connectionState)")
        setWasConnected(false)
        SavedDeviceStore.clear()
        central.stopScan()
        abandonCurrentPeripheral()
        resetFlags()
        guard central.state == .poweredOn else {
            setState(.bluetoothUnavailable, "reselect:notPoweredOn")
            return
        }
        beginSelectionScan()
    }

    var hasSavedDevice: Bool {
        SavedDeviceStore.load() != nil
    }

    // MARK: - 送信

    /// 種別723の制御（合図以外）を送る。
    func writeControl(_ data: Data) {
        guard peripheral != nil, writeCharacteristic != nil else {
            writeErrorCount += 1
            lastWriteError = "未接続のため制御フレームを送れなかった"
            BLELogStore.shared.recordWriteResult(
                ok: false, error: lastWriteError, frame: data)
            return
        }
        enqueueTx(data, kind: .control)
    }

    /// 合図（動作 0xFF）と、接続確立までの送信（700・720）。
    func write(_ data: Data) {
        guard peripheral != nil, writeCharacteristic != nil else { return }
        let kind: PacedWriteQueue.Kind =
            BLELogStore.route(forFrame: data) == .keepalive
            ? .keepalive : .legacy
        enqueueTx(data, kind: kind)
    }

    private func enqueueTx(_ data: Data, kind: PacedWriteQueue.Kind) {
        var dropped = 0
        let added = txQueue.enqueue(data, kind: kind, dropped: &dropped)
        if dropped > 0 {
            droppedWriteCount += dropped
            BLELogStore.shared.recordDroppedWrites(count: dropped)
        }
        if !added {
            log("tx.coalesced", "keepalive")
        }
        pumpTx()
    }

    private func schedulePump(after delay: TimeInterval) {
        guard paceTimer == nil else { return }
        paceTimer = Timer.scheduledTimer(
            withTimeInterval: max(0.01, delay), repeats: false
        ) { [weak self] _ in
            self?.paceTimer = nil
            self?.pumpTx()
        }
    }

    /// 先頭の1件を送る。前の送信から txSpacing たっていなければ
    /// 待つ。応答なしの上限を超える枠だけ応答ありで送り、
    /// その完了（または longWriteTimeout）までは次を出さない。
    private func pumpTx() {
        guard let peripheral, let characteristic = writeCharacteristic,
              peripheral.state == .connected else { return }
        guard let item = txQueue.peek() else { return }
        guard longWriteFrame == nil else { return }
        if let lastTxAt {
            let wait = Self.txSpacing - Date().timeIntervalSince(lastTxAt)
            if wait > 0 {
                schedulePump(after: wait)
                return
            }
        }
        let canWithout = characteristic.properties
            .contains(.writeWithoutResponse)
        let canWith = characteristic.properties.contains(.write)
        let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
        let needsWithResponse = !canWithout || item.frame.count > limit
        let route: BLELogRoute = item.kind == .control
            ? .control : BLELogStore.route(forFrame: item.frame)

        if needsWithResponse {
            txQueue.removeFirst()
            guard canWith else {
                writeErrorCount += 1
                lastWriteError = "書けない枠（長さ \(item.frame.count)、上限 \(limit)）"
                BLELogStore.shared.recordWriteResult(
                    ok: false, error: lastWriteError, frame: item.frame)
                schedulePump(after: Self.txSpacing)
                return
            }
            longWriteFrame = item.frame
            peripheral.writeValue(item.frame, for: characteristic,
                                  type: .withResponse)
            BLELogStore.shared.recordSent(
                frame: item.frame, writeKind: .withResponse, route: route)
            longWriteTimer?.invalidate()
            longWriteTimer = Timer.scheduledTimer(
                withTimeInterval: Self.longWriteTimeout, repeats: false
            ) { [weak self] _ in
                guard let self else { return }
                // 送り直さない。完了が遅れて届いたら記録だけ残る。
                self.log("tx.longWriteTimeout",
                         BLELogStore.hexString(self.longWriteFrame ?? Data()))
                self.longWriteFrame = nil
                self.longWriteTimer = nil
                self.pumpTx()
            }
        } else {
            guard peripheral.canSendWriteWithoutResponse else {
                // peripheralIsReady で再開する。
                return
            }
            txQueue.removeFirst()
            peripheral.writeValue(item.frame, for: characteristic,
                                  type: .withoutResponse)
            BLELogStore.shared.recordSent(
                frame: item.frame, writeKind: .withoutResponse, route: route)
        }
        lastTxAt = Date()
        if !txQueue.isEmpty {
            schedulePump(after: Self.txSpacing)
        }
    }

    var onRead: ((Data) -> Void)?
    func readValue() {
        guard let peripheral, let readCharacteristic else { return }
        peripheral.readValue(for: readCharacteristic)
    }

    // MARK: - 内部

    private func beginSelectionScan() {
        discoveredDevices = []
        discoveredPeripherals = [:]
        selectionActive = true
        setState(.scanning, "selectionScan")
        log("scanStart")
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

    private func armSubscribeWatchdog() {
        subscribeWatchdog?.invalidate()
        subscribeWatchdog = Timer.scheduledTimer(
            withTimeInterval: Self.subscribeTimeout, repeats: false
        ) { [weak self] _ in
            guard let self else { return }
            self.subscribeWatchdog = nil
            guard self.connectionState != .subscribed,
                  let peripheral = self.peripheral else { return }
            self.log("subscribeTimeout", "state=\(self.connectionState)")
            self.failCurrentConnection(peripheral, reason: "subscribeTimeout")
        }
    }

    /// 接続の途中で進めなくなった。候補・保存済み・その他で
    /// 行き先を分け、切断する。その他（復元・自動再接続）は
    /// 切断イベントの既定の分岐で張り直しへ進む。
    private func failCurrentConnection(_ peripheral: CBPeripheral,
                                       reason: String) {
        log("connFail", reason)
        if verifyingCandidate {
            rejectingCandidate = true
        } else if connectingSavedDevice {
            fallbackToSelectionOnDisconnect = true
        }
        central.cancelPeripheralConnection(peripheral)
    }

    /// 送受信まわりだけを片付ける（端末の参照は残す）。
    private func clearLink() {
        writeCharacteristic = nil
        readCharacteristic = nil
        txQueue.clear()
        paceTimer?.invalidate()
        paceTimer = nil
        lastTxAt = nil
        longWriteFrame = nil
        longWriteTimer?.invalidate()
        longWriteTimer = nil
        subscribeWatchdog?.invalidate()
        subscribeWatchdog = nil
        endRSSIPolling()
    }

    private func clearConnection() {
        clearLink()
        peripheral = nil
        restoringConnection = false
    }

    private func resetFlags() {
        verifyingCandidate = false
        connectingSavedDevice = false
        rejectingCandidate = false
        fallbackToSelectionOnDisconnect = false
        restoringConnection = false
        waitingForReconnect = false
    }

    /// 今の端末を手放す。接続・保留接続を取り消し、後から来る
    /// 切断イベントは無視する印を付ける。
    private func abandonCurrentPeripheral() {
        if let peripheral {
            ignoreDisconnectFor = peripheral.identifier
            central.cancelPeripheralConnection(peripheral)
        }
        clearConnection()
    }

    /// 相手から切れた端末へ、保留接続を張り直す。
    private func beginAutoReconnect(_ target: CBPeripheral, reason: String) {
        clearLink()
        peripheral = target
        target.delegate = self
        waitingForReconnect = true
        setState(.connecting, "autoReconnect:\(reason)")
        central.connect(target, options: nil)
    }

    private func handleRestore(_ target: CBPeripheral) {
        peripheral = target
        target.delegate = self
        restoringConnection = true
        log("restore.apply", "peripheral=\(Self.describe(target.state))")
        switch target.state {
        case .connected:
            setState(.connected, "restored")
            target.discoverServices([Self.serviceUUID])
            armSubscribeWatchdog()
            beginRSSIPolling()
        default:
            if target.identifier == SavedDeviceStore.load() || wasConnected {
                beginAutoReconnect(target, reason: "restored")
            } else {
                restoringConnection = false
                peripheral = nil
                setState(.idle, "restoredUnknown")
            }
        }
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("central", Self.describe(central.state))
        guard central.state == .poweredOn else {
            // 復元待ちの端末は残す（.unknown／.resetting の間に
            // 復元が来るため）。それ以外は全部片付ける。
            if central.state == .poweredOff
                || central.state == .unauthorized
                || central.state == .unsupported {
                pendingRestore = nil
                pendingScanRestore = false
            }
            clearConnection()
            resetFlags()
            selectionActive = false
            setState(.bluetoothUnavailable, "central:\(Self.describe(central.state))")
            return
        }
        if let target = pendingRestore {
            pendingRestore = nil
            handleRestore(target)
            return
        }
        if pendingScanRestore {
            pendingScanRestore = false
            beginSelectionScan()
            return
        }
        if connectionState == .bluetoothUnavailable {
            setState(.idle, "poweredOn")
        }
        // Bluetooth を入れ直したときや起動直後に、つながっていた
        // 実績があれば自分から戻る。
        if wasConnected, connectionState == .idle {
            startScan()
        }
    }

    /// 状態の復元。ここでは命令を出さない（poweredOn 前の命令は
    /// 捨てられるため）。受け取って、poweredOn で処理する。
    func centralManager(_ central: CBCentralManager,
                        willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey]
            as? [CBPeripheral] ?? []
        let scanning = dict[CBCentralManagerRestoredStateScanServicesKey] != nil
        log("restore", "count=\(restored.count) "
            + restored.map { Self.describe($0.state) }.joined(separator: ",")
            + " scanning=\(scanning)")
        if let target = restored.first {
            target.delegate = self
            pendingRestore = target
            setState(.connecting, "restorePending")
        } else if scanning {
            pendingScanRestore = true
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
            log("discovered", name)
        }
        lastRSSI = RSSI.intValue
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else {
            log("connected.stale")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        waitingForReconnect = false
        setState(.connected, "didConnect")
        log("connected")
        peripheral.delegate = self
        peripheral.discoverServices([Self.serviceUUID])
        armSubscribeWatchdog()
        beginRSSIPolling()
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        log("connectFailed", error: error)
        guard peripheral === self.peripheral else { return }
        restoringConnection = false
        if connectingSavedDevice && !wasConnected {
            connectingSavedDevice = false
            self.peripheral = nil
            beginSelectionScan()
        } else if verifyingCandidate {
            verifyingCandidate = false
            self.peripheral = nil
            onCandidateRejected?()
            beginSelectionScan()
        } else if waitingForReconnect || wasConnected {
            // 自動再接続の要求が失敗した。少しあけて張り直す。
            connectingSavedDevice = false
            let target = peripheral
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.reconnectRetryDelay
            ) { [weak self] in
                guard let self, self.peripheral === target,
                      self.central.state == .poweredOn else { return }
                self.beginAutoReconnect(target, reason: "retryAfterFail")
            }
        } else {
            self.peripheral = nil
            setState(.idle, "connectFailed")
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        if ignoreDisconnectFor == peripheral.identifier,
           peripheral !== self.peripheral {
            ignoreDisconnectFor = nil
            log("disconnected.ignored", error: error)
            return
        }
        guard peripheral === self.peripheral else {
            log("disconnected.stale", error: error)
            return
        }
        if rejectingCandidate {
            log("disconnected", "rejectCandidate", error: error)
            rejectingCandidate = false
            verifyingCandidate = false
            clearConnection()
            onCandidateRejected?()
            beginSelectionScan()
            return
        }
        if fallbackToSelectionOnDisconnect {
            log("disconnected", "fallbackToSelection", error: error)
            fallbackToSelectionOnDisconnect = false
            connectingSavedDevice = false
            clearConnection()
            beginSelectionScan()
            return
        }
        if verifyingCandidate {
            log("disconnected", "duringVerify", error: error)
            verifyingCandidate = false
            clearConnection()
            onCandidateRejected?()
            beginSelectionScan()
            return
        }
        if connectingSavedDevice && !wasConnected {
            log("disconnected", "savedDeviceUnverified", error: error)
            connectingSavedDevice = false
            clearConnection()
            beginSelectionScan()
            return
        }
        connectingSavedDevice = false
        restoringConnection = false
        if wasConnected, central.state == .poweredOn {
            // 本人の操作ではない切断。その場で保留接続を張る。
            log("disconnected", "autoReconnect", error: error)
            beginAutoReconnect(peripheral, reason: "peerDisconnect")
            return
        }
        log("disconnected", "toIdle", error: error)
        clearConnection()
        setState(.idle, "disconnected")
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        guard error == nil,
              services.contains(where: { $0.uuid == Self.serviceUUID })
        else {
            log("services.fail", "count=\(services.count)", error: error)
            handleServiceVerificationFailed(peripheral)
            return
        }
        log("services.ok")
        handleServiceVerified(peripheral)
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics(
                [Self.readCharacteristicUUID, Self.writeCharacteristicUUID, Self.notifyCharacteristicUUID],
                for: service)
        }
    }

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

    private func handleServiceVerificationFailed(_ peripheral: CBPeripheral) {
        if verifyingCandidate {
            rejectingCandidate = true
        } else if connectingSavedDevice {
            fallbackToSelectionOnDisconnect = true
        }
        // 復元・自動再接続の場合は、切断イベントの既定の分岐で
        // 張り直しへ進む（つながっていた実績があるとき）。
        central.cancelPeripheralConnection(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        let characteristics = service.characteristics ?? []
        var notify: CBCharacteristic?
        for characteristic in characteristics {
            switch characteristic.uuid {
            case Self.readCharacteristicUUID:
                readCharacteristic = characteristic
            case Self.writeCharacteristicUUID:
                writeCharacteristic = characteristic
            case Self.notifyCharacteristicUUID:
                notify = characteristic
            default:
                break
            }
        }
        let props = writeCharacteristic.map {
            String($0.properties.rawValue, radix: 16)
        } ?? "nil"
        log("characteristics",
            "count=\(characteristics.count) fff2props=0x\(props) fff3=\(notify != nil)",
            error: error)
        guard error == nil, writeCharacteristic != nil, let notify else {
            failCurrentConnection(peripheral, reason: "characteristics")
            return
        }
        peripheral.setNotifyValue(true, for: notify)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == Self.notifyCharacteristicUUID else { return }
        guard error == nil, characteristic.isNotifying else {
            log("notify.fail", "isNotifying=\(characteristic.isNotifying)",
                error: error)
            failCurrentConnection(peripheral, reason: "notify")
            return
        }
        subscribeWatchdog?.invalidate()
        subscribeWatchdog = nil
        waitingForReconnect = false
        setWasConnected(true)
        log("mtu", "withoutResponse=\(peripheral.maximumWriteValueLength(for: .withoutResponse)) "
            + "withResponse=\(peripheral.maximumWriteValueLength(for: .withResponse))")
        setState(.subscribed, "notifyOn")
        log("subscribed")
        pumpTx()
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

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pumpTx()
    }

    /// 応答あり書き込み（大きい枠だけ）の完了。送り直しはしない。
    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        let frame = longWriteFrame
        if frame == nil {
            // 制限時間を過ぎてから届いた完了。区別して残す。
            log("tx.lateCompletion", error: error)
        }
        if let error {
            writeErrorCount += 1
            lastWriteError = error.localizedDescription
            BLELogStore.shared.recordWriteResult(
                ok: false, error: error.localizedDescription, frame: frame)
        } else if frame != nil {
            BLELogStore.shared.recordWriteResult(ok: true, error: nil, frame: frame)
        }
        longWriteFrame = nil
        longWriteTimer?.invalidate()
        longWriteTimer = nil
        pumpTx()
    }
}
