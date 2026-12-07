import SwiftUI

/// 受信機の顔つきに寄せたメイン画面。
/// 大きな周波数表示、方式表示、Sメーター、接続状態、VFO／メモリーの枠で構成する。
/// 余白は 16、パネルの角丸は 12、ボタンの角丸は 8 で統一する。
struct ReceiverView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
    @ObservedObject var recorder: SessionRecorder

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                connectionPanel
                frequencyPanel
                meterPanel
                recordPanel
                tuningPanel
                if let error = packStore.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - 接続状態

    private var connectionPanel: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(connectionColor)
                .frame(width: 10, height: 10)
            Text(bleManager.connectionState.label)
                .font(.subheadline.weight(.semibold))
            Spacer()
            if bleManager.connectionState == .idle || bleManager.connectionState == .bluetoothUnavailable {
                Button("スキャン") { bleManager.startScan() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else if bleManager.connectionState == .scanning {
                Button("停止") { bleManager.stopScan() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Button("切断") { bleManager.disconnect() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(panelBackground)
    }

    // MARK: - 周波数と方式

    private var frequencyPanel: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(receiverState.tuningSource.rawValue)
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                Spacer()
                Text(modeName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Spacer()
                Text(receiverState.frequencyText)
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                Text("MHz")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(panelBackground)
    }

    private var modeName: String {
        packStore.currentPack?.displayName ?? "パック未読込"
    }

    // MARK: - Sメーター（仮表示）

    private var meterPanel: some View {
        VStack(spacing: 8) {
            HStack {
                Text("S")
                    .font(.caption.weight(.bold))
                Spacer()
                Text(rssiText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 3) {
                ForEach(0..<12, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(segmentColor(index))
                        .frame(height: 12)
                }
            }
            HStack {
                Text("受信 \(bleManager.receivedByteCount) byte")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("保存 \(recorder.recordedByteCount) byte")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(panelBackground)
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
        guard level >= threshold else { return Color(.systemGray5) }
        return index >= 9 ? .red : .green
    }

    // MARK: - 保存

    private var recordPanel: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(recorder.isRecording ? Color.red : Color(.systemGray4))
                .frame(width: 10, height: 10)
            Text(recorder.isRecording ? "保存中: \(recorder.currentSessionName ?? "")" : "保存していません")
                .font(.subheadline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer()
            if recorder.isRecording {
                Button("停止") { recorder.stop() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Button("保存開始") {
                    try? recorder.start(
                        modeName: packStore.currentPack?.displayName,
                        frequencyHz: receiverState.frequencyHz)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(panelBackground)
    }

    // MARK: - VFO / メモリー（枠だけ）

    private var tuningPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                tuningButton(title: "VFO", source: .vfo)
                tuningButton(title: "メモリー", source: .memory)
            }
            HStack {
                Text("メモリーチャンネル")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Stepper("\(receiverState.memoryChannel)", value: $receiverState.memoryChannel, in: 1...99)
                    .fixedSize()
            }
            Text("メモリーの中身と周波数の変更は後段で扱います。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(panelBackground)
    }

    private func tuningButton(title: String, source: ReceiverState.TuningSource) -> some View {
        Button {
            receiverState.tuningSource = source
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(
                    receiverState.tuningSource == source
                        ? Color.accentColor.opacity(0.2)
                        : Color(.systemGray6),
                    in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 共通

    private var connectionColor: Color {
        switch bleManager.connectionState {
        case .subscribed: return .green
        case .connected, .connecting, .scanning: return .orange
        default: return Color(.systemGray3)
        }
    }

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(Color(.secondarySystemGroupedBackground))
    }
}
