import Foundation

/// 本体からのシンボル列の流し（種別 0x2D6 の自発送信）の開始・停止と、
/// 生存の合図を担う。
///
/// - 開始と停止は種別723で行う（開始 = 動作 1、停止 = 動作 0）
/// - 流している間は、種別723の状態問い合わせ（動作 0xFF）を約2秒ごとに
///   送る。本体は合図が5秒途絶えると自動で止まる仕様なので、この問い
///   合わせが生存の合図を兼ねる
/// - 状態は 723 の応答フラグで判定する（0 = 停止中、0以外 = 取り込み中）
/// - 接続が切れたら合図を止める。再接続したら、本人が開始したままの
///   意図が残っていれば、開始から流し直す
final class StreamController: ObservableObject {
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
        sendAction(1)
        startKeepalive()
    }

    func stopStreaming() {
        wantsStreaming = false
        stopKeepalive()
        isStreaming = false
        sendAction(0)
    }

    // MARK: - 接続の変化

    /// 購読が成立した（接続した、または再接続した）ときに呼ばれる。
    /// 開始の意図が残っていれば開始から流し直し、無ければ状態だけ
    /// 問い合わせて表示を本体に合わせる。
    func handleSubscribed() {
        if wantsStreaming {
            sendAction(1)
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
