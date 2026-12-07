import Foundation
import CoreBluetooth

/// UV-K10 Pro 本体との BLE 接続を担うセントラル。
///
/// 接続先は純正ファームの Bluetooth 透過サービス。
/// - 広告名: "UV-K10Pro-596"
/// - サービス: 0000ff12-0000-1000-8000-00805f9b34fb
/// - fff1 = read / fff2 = write / fff3 = notify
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

    static let targetLocalName = "UV-K10Pro-596"
    static let serviceUUID = CBUUID(string: "0000ff12-0000-1000-8000-00805f9b34fb")
    static let readCharacteristicUUID = CBUUID(string: "0000fff1-0000-1000-8000-00805f9b34fb")
    static let writeCharacteristicUUID = CBUUID(string: "0000fff2-0000-1000-8000-00805f9b34fb")
    static let notifyCharacteristicUUID = CBUUID(string: "0000fff3-0000-1000-8000-00805f9b34fb")

    @Published private(set) var connectionState: ConnectionState = .idle
    /// 直近に読み取れた接続 RSSI（dBm）。チャンク保存時の目安に使う。
    @Published private(set) var lastRSSI: Int?
    /// 受信した累計バイト数（表示用）
    @Published private(set) var receivedByteCount: Int = 0

    /// notify で届いたバイト列を受け取る先。ContentView が SessionRecorder をつなぐ。
    var onReceive: ((Data) -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var readCharacteristic: CBCharacteristic?
    private var rssiTimer: Timer?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - 操作

    func startScan() {
        guard central.state == .poweredOn else {
            connectionState = .bluetoothUnavailable
            return
        }
        connectionState = .scanning
        // 透過サービスを持つ機器だけを拾う。広告に名前が含まれない場合に備え、
        // 名前の一致は発見後に判定する。
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
    }

    func stopScan() {
        central.stopScan()
        if connectionState == .scanning {
            connectionState = .idle
        }
    }

    func disconnect() {
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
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
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard name == Self.targetLocalName else { return }
        self.peripheral = peripheral
        lastRSSI = RSSI.intValue
        central.stopScan()
        connectionState = .connecting
        central.connect(peripheral, options: nil)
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
        connectionState = .idle
        self.peripheral = nil
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        connectionState = .idle
        self.peripheral = nil
        writeCharacteristic = nil
        readCharacteristic = nil
        endRSSIPolling()
    }
}

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics(
                [Self.readCharacteristicUUID, Self.writeCharacteristicUUID, Self.notifyCharacteristicUUID],
                for: service)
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
