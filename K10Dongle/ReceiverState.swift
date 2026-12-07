import Foundation

/// 受信画面の表示状態と、周波数の直接入力を担う。
/// 確定した周波数はここに保持する。本体への送信は着手順③で入れる。
final class ReceiverState: ObservableObject {
    enum TuningSource: String {
        case vfo = "VFO"
        case memory = "MEM"
    }

    /// 確定した周波数（Hz）。初期値は表示確認用のダミー。
    @Published var frequencyHz: Double = 145_000_000
    /// VFO / メモリーの表示切替
    @Published var tuningSource: TuningSource = .vfo
    /// メモリーチャンネル番号
    @Published var memoryChannel: Int = 1
    /// Sメーターの仮表示値（0.0〜1.0）。実値の換算は後段で差し替える。
    @Published var sMeterLevel: Double = 0
    /// 受信中かどうか（notifyが届いている間の表示用）
    @Published var isReceiving: Bool = false

    /// 直接入力中の数字。受信機の作法どおり、右詰めで保持する（単位は 10 Hz）。
    @Published private(set) var entryDigits: String = ""

    /// 表示桁数。10 Hz 単位で 9 桁（小数以下5桁。6.25 kHz ステップの周波数まで表せる）。
    private let entryDigitCount = 9

    var isEnteringFrequency: Bool { !entryDigits.isEmpty }

    var frequencyText: String {
        let mhz = frequencyHz / 1_000_000
        return String(format: "%010.5f", mhz)
    }

    /// 入力中の表示。まだ入っていない桁は "-" で示し、小数点は MHz の位置に固定する。
    var entryText: String {
        let padded = String(repeating: "-", count: entryDigitCount - entryDigits.count) + entryDigits
        let point = padded.index(padded.startIndex, offsetBy: 4)
        return String(padded[..<point]) + "." + String(padded[point...])
    }

    // MARK: - 直接入力

    func inputDigit(_ digit: Int) {
        guard (0...9).contains(digit), entryDigits.count < entryDigitCount else { return }
        // 直接入力は VFO に対して行う。メモリー表示のときに数字を打ったら VFO へ移る。
        if tuningSource == .memory { tuningSource = .vfo }
        entryDigits.append(String(digit))
    }

    /// CLR 短押し: 1文字消す。
    func deleteEntryDigit() {
        guard !entryDigits.isEmpty else { return }
        entryDigits.removeLast()
    }

    /// CLR 長押し: 入力をすべて取り消す。
    func cancelEntry() {
        entryDigits = ""
    }

    /// ENT: 入力を確定して周波数へ反映する。
    func commitEntry() {
        guard !entryDigits.isEmpty, let value = Double(entryDigits) else { return }
        frequencyHz = value * 10
        entryDigits = ""
        applyFrequencyToDevice()
    }

    // MARK: - 本体への送信（着手順③で実装する）

    /// 確定した周波数を本体へ送る場所。
    /// 着手順③で、BLE 経由の周波数変更の送信をここへ差し込む。今は送らない。
    func applyFrequencyToDevice() {
        // まだ何もしない。表示とアプリ内状態の保持だけが現段階の動作。
    }
}
