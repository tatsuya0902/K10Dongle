import Foundation

/// 受信画面の表示状態。
/// 周波数や方式は、パラメータパックと本体側の制御が入ってから意味を持つ。
/// この段階では表示の置き場所と、ダミーの初期値だけを持つ。
final class ReceiverState: ObservableObject {
    enum TuningSource: String {
        case vfo = "VFO"
        case memory = "MEM"
    }

    /// 表示用の周波数（Hz）。初期値は一般的な表示確認用のダミー。
    @Published var frequencyHz: Double = 145_000_000
    /// VFO / メモリーの表示切替（枠だけ。メモリーの中身は後段で扱う）
    @Published var tuningSource: TuningSource = .vfo
    /// メモリーチャンネル番号の表示（枠だけ）
    @Published var memoryChannel: Int = 1
    /// Sメーターの仮表示値（0.0〜1.0）。実値の換算は後段で差し替える。
    @Published var sMeterLevel: Double = 0
    /// 受信中かどうか（notifyが届いている間の表示用）
    @Published var isReceiving: Bool = false

    var frequencyText: String {
        let mhz = frequencyHz / 1_000_000
        return String(format: "%08.4f", mhz)
    }
}
