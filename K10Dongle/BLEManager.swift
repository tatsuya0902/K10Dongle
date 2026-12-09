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
    static let readCharacteristicUUID = CBUUID(string: "0000fff1-0000-1000-8000-00805f9b34fb")
    static let writeCharacteristicUUID = CBUUID(string: "0000fff2-0000-1000-8000-00805f9b34fb")
    static let notifyCharacteristicUUID = CBUUID(string: "0000fff3-0000-1000-8000-00805f9b34fb")

    @Published private(set) var connectionState: ConnectionState = .idle
    /// 直近に読み取れた接続 RSSI（dBm）。チャンク保存時の目安に使う。
    @Published private(set) var lastRSSI: Int?
    /// 受信した累計バイト数（表示用）
    @Published private(set) var receivedByteCount: Int = 0
    /// 選択式スキャンで見つかった機器の一覧（発見順）
    @Published private(set) var discoveredDevices: [DiscoveredDevice] = []
    /// 選択式スキャンの実行中（候補の棄却でスキャンへ戻る間も
    /// 含む）。画面側はこの間、一覧を出す。
    @Published private(set) var selectionActive = false

    /// notify で届いたバイト列を受け取る先。ContentView が SessionRecorder をつなぐ。
    var onReceive: ((Data) -> Void)?
    /// 本人が選んだ機器に透過サービスが無く、候補を棄却した
    /// ときの通知先。画面側が「違います」の表示に使う。
    var onCandidateRejected: (() -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var readCharacteristic: CBCharacteristic?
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
    /// 選び直しの切断（切断イベントで選択式スキャンを始める）
    private var reselectAfterDisconnect = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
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
        }
    }

    func disconnect() {
        if let peripheral {
            userInitiatedDisconnect = true
            central.cancelPeripheralConnection(peripheral)
        }
        selectionActive = false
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
        central.connect(target, options: nil)
    }

    /// 保存した識別子を消して、選択式スキャンから選び直す。
    /// 接続中なら切断してからスキャンを始める。
    func reselectDevice() {
        SavedDeviceStore.clear()
        if let peripheral,
           connectionState == .connecting
            || connectionState == .connected
            || connectionState == .subscribed {
            reselectAfterDisconnect = true
            central.cancelPeripheralConnection(peripheral)
        } else {
            central.stopScan()
            beginSelectionScan()
        }
    }

    /// 保存済みの識別子があるか（画面側の表示判定用）
    var hasSavedDevice: Bool {
        SavedDeviceStore.load() != nil
    }

    /// fff2 へ書き込む。本体への制御送信はこの関数を通す。
    func write(_ data: Data) {
        guard let peripheral, let writeCharacteristic else { return }
        let type: CBCharacteristicWriteType =
            writeCharacteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(data, for: writeCharacteristic, type: type)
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

    private func clearConnection() {
        peripheral = nil
        writeCharacteristic = nil
        readCharacteristic = nil
        endRSSIPolling()
    }
}

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            connectionState = .bluetoothUnavailable
        } else if connectionState == .bluetoothUnavailable {
            connectionState = .idle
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
        }
        lastRSSI = RSSI.intValue
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectionState = .connected
        peripheral.delegate = self
        peripheral.discoverServices([Self.serviceUUID])
        beginRSSIPolling()
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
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
    private func handleServiceVerified(_ peripheral: CBPeripheral) {
        if verifyingCandidate {
            verifyingCandidate = false
            SavedDeviceStore.save(peripheral.identifier)
        }
        if connectingSavedDevice {
            connectingSavedDevice = false
        }
    }

    /// 透過サービスが無い端末だった。候補は切断して一覧へ
    /// 戻り、保存済み端末の場合は選択式スキャンへ落ちる。
    private func handleServiceVerificationFailed(_ peripheral: CBPeripheral) {
        if verifyingCandidate {
            rejectingCandidate = true
            central.cancelPeripheralConnection(peripheral)
        } else if connectingSavedDevice {
            fallbackToSelectionOnDisconnect = true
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
}
