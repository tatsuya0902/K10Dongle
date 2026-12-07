import SwiftUI

/// DJ-X100 などハンディ受信機の前面パネルに寄せたメイン画面。
/// カードの積み重ねではなく、1枚のパネルとして組む。
/// 上に表示部（状態行、大きな周波数、Sメーター）、下にキー部（機能キーとテンキー）を置く。
///
/// 余白と角丸の基準:
/// - 外側の余白 16、節の間隔 12、キーの間隔 8
/// - 角丸はパネル 16、表示部 10、キー 10 でそろえる
struct ReceiverView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
    @ObservedObject var recorder: SessionRecorder
    var onShowSessions: () -> Void
    var onImportPack: () -> Void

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
                if let error = packStore.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 12)
                keypadSection
            }
            .padding(16)
        }
    }

    // MARK: - 表示部

    private var displaySection: some View {
        VStack(spacing: 8) {
            // 状態行: 接続状態と方式名
            HStack(spacing: 8) {
                Circle()
                    .fill(connectionColor)
                    .frame(width: 9, height: 9)
                Text(bleManager.connectionState.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text(modeName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(white: 0.65))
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

            // 受信・保存の状態行
            HStack(spacing: 8) {
                if recorder.isRecording {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                    Text("保存中")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                }
                Text("受信 \(bleManager.receivedByteCount) byte")
                    .font(.caption)
                    .foregroundStyle(Color(white: 0.65))
                Spacer()
                if receiverState.isEnteringFrequency {
                    Text("ENT: 確定 / CLR: 消去")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(entryColor)
                } else {
                    Text("保存 \(recorder.recordedByteCount) byte")
                        .font(.caption)
                        .foregroundStyle(Color(white: 0.65))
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

    private var modeName: String {
        packStore.currentPack?.displayName ?? "パック未読込"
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
            functionKey(title: recorder.isRecording ? "保存停止" : "保存開始") {
                if recorder.isRecording {
                    recorder.stop()
                } else {
                    try? recorder.start(
                        modeName: packStore.currentPack?.displayName,
                        frequencyHz: receiverState.frequencyHz)
                }
            }
            functionKey(title: "セッション") { onShowSessions() }
            functionKey(title: "パック読込") { onImportPack() }
        }
    }

    private var connectionKeyTitle: String {
        switch bleManager.connectionState {
        case .idle, .bluetoothUnavailable: return "スキャン"
        case .scanning: return "停止"
        default: return "切断"
        }
    }

    private func functionKey(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
        }
        .buttonStyle(PanelKeyStyle(background: keyColor))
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
