import Foundation

/// 本体からのシンボル列の流し（種別 728 の自発送信）の開始・停止と、
/// 生存の合図を担う。手順は本体側の確定仕様
/// （DONGLE-IMAGE11-RESULT.md）のとおり。
///
/// - 開始手順は「種別723の動作1（開始）→ 動作 0xFF（合図）→
///   動作5（設定変更）→ 以後は動作 0xFF を約2秒ごと」。取り込みの
///   開始（動作1）で生存の合図の武装が解けるため、開始の直後に
///   動作 0xFF で武装し直す。動作5は本番設定（送信間隔 4＝40ms、
///   ペイロード最大 112）を送る
/// - 開始のたびにこの手順で送り直す。再接続時の流し直しも同じ手順
/// - 流している間は、種別723の状態問い合わせ（動作 0xFF）を約2秒ごとに
///   送る。本体は合図が5秒途絶えると自動で止まる仕様なので、この問い
///   合わせが生存の合図を兼ねる
/// - 停止は種別723の動作 0
/// - 状態は 723 の応答フラグで判定する（0 = 停止中、0以外 = 取り込み中）
/// - 接続が切れたら合図を止める。再接続したら、本人が開始したままの
///   意図が残っていれば、開始から流し直す
final class StreamController: ObservableObject {
    /// 動作5で送る本番設定。送信間隔は10ms単位で 4（= 40ms）。
    static let settingsIntervalTicks: UInt16 = 4
    /// 動作5で送る本番設定。ペイロード最大（バイト）。
    static let settingsMaxPayloadBytes: UInt8 = 112
    /// 本体が流しているかどうか（723 の応答で確認できた状態）
    @Published private(set) var isStreaming = false
    /// 開始の意図があるかどうか。切断をまたいでも保持し、
    /// 再接続時に流し直すかの判定に使う。
    @Published private(set) var wantsStreaming = false
    /// 直近の 723 応答フラグ
    @Published private(set) var lastStatusFlag: UInt32?

    /// ペイロードの送信先。ContentView が BLEManager の書き込みへつなぐ。
    var sendPayload: ((Data) -> Void)?
    /// 開始が押されたときに呼ばれる。受け側の通し番号の追跡を
    /// リセットするために ContentView がつなぐ。
    var onStartRequested: (() -> Void)?

    private var keepaliveTimer: Timer?
    private let keepaliveInterval: TimeInterval = 2.0

    // MARK: - 操作

    func startStreaming() {
        wantsStreaming = true
        onStartRequested?()
        beginCapture()
        startKeepalive()
    }

    func stopStreaming() {
        wantsStreaming = false
        stopKeepalive()
        isStreaming = false
        sendAction(0)
    }

    /// ドングルモード（本体が音を出さない状態）を解除する。
    /// 種別723の動作6を送る。BLE（ポート2）からのときだけ有効で、
    /// 解除すると本体は通常どおり音を出すようになる。
    /// セッション画面の管理操作から呼ばれる。
    func releaseDongleMode() {
        sendAction(6)
    }

    // MARK: - 接続の変化

    /// 購読が成立した（接続した、または再接続した）ときに呼ばれる。
    /// 開始の意図が残っていれば開始から流し直し、無ければ状態だけ
    /// 問い合わせて表示を本体に合わせる。
    func handleSubscribed() {
        if wantsStreaming {
            beginCapture()
            startKeepalive()
        } else {
            sendAction(0xFF)
        }
    }

    /// 切断されたときに呼ばれる。合図は止めるが、開始の意図は残す。
    func handleDisconnected() {
        stopKeepalive()
        isStreaming = false
    }

    // MARK: - 応答の処理

    /// 種別723の応答ペイロードを受け取る。StreamReceiver が振り分ける。
    func handleResponse(payload: Data) {
        guard let flag = DongleProtocol.captureControlFlag(from: payload) else { return }
        lastStatusFlag = flag
        if flag != 0 {
            isStreaming = true
        } else {
            isStreaming = false
            if wantsStreaming {
                // 自分から停止を送っていないのに本体が止まっている。
                // 本体側の自動停止とみなし、合図の送信も止める。
                // 開始し直すときは使う人が押し直す。
                wantsStreaming = false
                stopKeepalive()
            }
        }
    }

    // MARK: - 内部

    /// 開始の手順。動作1（開始）→ 動作 0xFF（合図。武装し直す）→
    /// 動作5（設定変更）の順で送る。取り込みの開始で武装が解けるため、
    /// 開始のたびにこの順で送り直す。再接続時の流し直しもここを通る。
    private func beginCapture() {
        sendAction(1)
        sendAction(0xFF)
        sendPayload?(DongleProtocol.captureSettingsPayload(
            intervalTicks: Self.settingsIntervalTicks,
            maxPayloadBytes: Self.settingsMaxPayloadBytes))
    }

    private func sendAction(_ action: UInt8) {
        sendPayload?(DongleProtocol.captureControlPayload(action: action))
    }

    private func startKeepalive() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = Timer.scheduledTimer(
            withTimeInterval: keepaliveInterval, repeats: true
        ) { [weak self] _ in
            self?.sendAction(0xFF)
        }
    }

    private func stopKeepalive() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
    }
}
