import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 本体からのシンボル列の流し（種別 728 の自発送信）の開始・停止と、
/// 生存の合図を担う。手順は本体側の確定仕様
/// （DONGLE-IMAGE11-RESULT.md）のとおり。
///
/// - 開始手順は「種別723の動作1（開始）→ 動作 0xFF（合図）→
///   動作5（設定変更）→ 以後は動作 0xFF を3秒ごと」。取り込みの
///   開始（動作1）で生存の合図の武装が解けるため、開始の直後に
///   動作 0xFF で武装し直す。動作5は本番設定（送信間隔 4＝40ms、
///   ペイロード最大 112）を送る
/// - モード（T61／T98）は種別723の動作8で切り替える（本体側の
///   確定仕様、DONGLE-IMAGE13-RESULT.md）。既定は T61 で、
///   取り込み開始（動作1）のたびに T61 へ戻るため、T98 で流す
///   ときは開始手順の最後に動作8（引き数 1）を続けて送る。
///   T61 のときは送らない。流している最中の切り替えでも動作8を
///   送る（本体はデコーダを再初期化してからモードを設定する）
/// - 開始のたびにこの手順で送り直す。再接続時の流し直しも同じ手順
/// - 流している間は、種別723の状態問い合わせ（動作 0xFF）を3秒ごとに
///   送る。本体は合図が5秒途絶えると自動で止まる仕様なので、この問い
///   合わせが生存の合図を兼ねる
/// - 合図の送信はタイマーと受信駆動の併用。バックグラウンドでは
///   タイマーが回らないため、受信（notify）のたびに呼ばれる
///   noteReceivedActivity でも、前回の合図から一定時間を超えて
///   いたら合図を送る。流している間は枠が届き続けるので、画面を
///   開いていなくても合図が途絶えない
/// - 停止は種別723の動作 0
/// - 周波数の変更は種別723の動作7で本体へ送る（本体側の確定
///   仕様、dongle14）。接続していなければ送らない。流している
///   最中は、動作7だけで同調が切り替わるかどうか本体側の
///   確定情報が無いため、安全側に倒して「停止（動作0）→
///   動作7 → 開始手順（合図とモードの送り直しを含む）」の
///   順で送り直す
/// - 状態は 723 の応答フラグで判定する（0 = 停止中、0以外 = 取り込み中）
/// - 自分から停止を送っていないのに本体が止まっていたら、本体側の
///   自動停止（合図の途絶など）とみなし、開始手順を送り直して
///   再開する。バックグラウンドで合図が間に合わず本体が止まっても、
///   戻ってきたときに止まったままにならないようにするため。
///   ただし短時間（30秒以内）に繰り返す場合（5回まで）は暴走と
///   みなして諦め、従来どおり停止状態にして通知で知らせる
/// - 接続が切れたら合図を止める。再接続したら、本人が開始したままの
///   意図が残っていれば、開始から流し直す
/// - 購読が成立したら、開始手順の前に種別700のハンドシェイクを
///   1回送り、種別701の返事を待つ（最大で制限時間まで）。
///   返事が組み立てられないまま制限時間が過ぎても開始は止めない
///   （本体側の実測では、701 が途中で止まった回でも後続の制御は
///   効いた。700 を送ること自体が要点の可能性があるため、待ちは
///   開始の必須条件にしない）。接続のたびに同じ手順を繰り返す
/// - ハンドシェイクの次に、開始手順の前に、本体の現状
///   （いま表示している側の現在の周波数）を種別720の読み取りで
///   取得する。現用レコードへのポインタ（0x20000184）を読み、
///   その先のレコード +0x40 の周波数欄を読む2往復。読み取れた
///   値は onDeviceFrequency で表示側へ渡し、そちらを正とする。
///   1往復ごとに制限時間を設け、失敗・時間切れのときは従来の
///   表示（アプリ側の保持値）のまま開始へ進み、失敗は
///   onStateSyncFailed で知らせる
/// - 重要な制御のうち冪等な2つ（動作6＝ドングル解除と
///   動作7＝周波数切り替え）は、初回送信に加えて間隔をあけた
///   再送を2回まで行う（ControlRetrier が予定を管理する）。
///   BLE では種別723の返事が戻らないため、効いたかどうかを
///   アプリからは知る手段がないための安全策。
///   開始（動作1）は手順の一部なので繰り返さない
/// - 送信の振り分けは2つ。従来の送信先（sendPayload、
///   応答なし書き込み）へ出すのは、生存の合図（動作
///   0xFF）と、接続を確立するまでの送信（ハンドシェイク
///   の種別700、現状読み取りの種別720）。制御専用の送信先
///   （sendControlPayload）へ出すのは、種別723の制御
///   （開始・停止・設定変更・解除・周波数・モード
///   切り替え）。実体は BLEManager の制御用書き込みで、
///   応答あり書き込みで1件ずつ順番に送り、書き込みが
///   エラーで戻ってきたら送り直す（同じ iPhone の
///   nRF Connect から応答ありで送った動作7が届いた実証に
///   合わせた形）。応答なし書き込み＋汎用キューで送って
///   いた頃は、アプリからの動作6・動作7が一度も
///   届かなかった。合図を応答なしに分けるのは、周期送信
///   の合図が応答ありの順番待ちの後ろに詰まって、制御を
///   塞ぐ形をなくすため。700 と 720 を従来の送信先へ
///   戻したのは 0.53 の回帰対策（0.51 で制御専用経路へ
///   移したところ、実機で接続が確立しなくなったため）。
///   接続確立までの送信は、応答の完了を待って次へ進む
///   経路には依存させない
final class StreamController: ObservableObject {
    /// 動作5で送る本番設定。送信間隔は10ms単位で 4（= 40ms）。
    static let settingsIntervalTicks: UInt16 = 4
    /// 動作5で送る本番設定。ペイロード最大（バイト）。
    static let settingsMaxPayloadBytes: UInt8 = 112
    /// 本体が流しているかどうか（723 の応答で確認できた状態）
    @Published private(set) var isStreaming = false
    /// 本体とつながっているかどうか（購読が成立している間）。
    /// 周波数の変更を本体へ送るかどうかの判定に使う。
    private(set) var isConnected = false
    /// 流し中の周波数変更に伴う再開始の途中かどうか。再開始の
    /// 停止への応答（フラグ 0）を、本体の自動停止と取り違えて
    /// 開始の意図を落とさないための守り。開始への応答
    /// （フラグ 0 以外）が届いたら下ろす。
    private var retuneRestartPending = false
    /// 開始の意図があるかどうか。切断をまたいでも保持し、
    /// 再接続時に流し直すかの判定に使う。
    @Published private(set) var wantsStreaming = false
    /// 直近の 723 応答フラグ
    @Published private(set) var lastStatusFlag: UInt32?
    /// 今どのモードで流すか（本体のデコーダのモード）。
    /// 開始手順と、流し中の切り替えで使う。選択そのものは
    /// ParameterPackStore が保持し、ContentView がこちらへ写す。
    private(set) var streamMode: StreamMode = .t61

    /// 生存の合図（動作 0xFF）専用の送信先。ContentView が
    /// BLEManager の書き込み（応答なし）へつなぐ。
    var sendPayload: ((Data) -> Void)?
    /// 種別723の制御専用の送信先。ContentView が BLEManager
    /// の制御用書き込みへつなぐ。未設定のときは sendPayload
    /// で送る（検証ハーネスで送信先を1つだけ差し替えている
    /// 項目との互換のため）。
    var sendControlPayload: ((Data) -> Void)?
    /// 開始が押されたときに呼ばれる。受け側の通し番号の追跡を
    /// リセットするために ContentView がつなぐ。
    var onStartRequested: (() -> Void)?

    private var keepaliveTimer: Timer?
    /// タイマー駆動の合図の間隔（秒）。本体の自動停止は
    /// 合図が5秒途絶えたときなので、3秒に広げても2秒の
    /// 余裕が残る。書き込みの総量を減らすために広げた
    /// （以前は2秒）。
    static let keepaliveInterval: TimeInterval = 3.0
    /// 受信駆動の合図を送る間隔の目安（秒）。タイマーの
    /// 間隔と同じ3秒にそろえる。本体の自動停止は5秒
    /// 途絶えたときなので、バックグラウンドで受信のたびに
    /// 判定しても間隔はこの値＋枠1つ分（約40ms）で収まり、
    /// 制限まで約2秒の余裕がある。
    static let receiveDrivenKeepaliveThreshold: TimeInterval = 3.0
    /// 直近に生存の合図（動作 0xFF）を送った時刻。タイマーと
    /// 受信駆動の両方の送信で更新する。
    private var lastKeepaliveAt: Date?

    /// 意図しない停止からの自動再開を数える窓（秒）と上限。
    /// この窓の中で上限まで再開しても止まり続ける場合は、
    /// 本体側に再開しても直らない事情があるとみなして諦める。
    static let autoRestartWindow: TimeInterval = 30
    static let autoRestartLimit = 5
    /// 自動再開の履歴（送った時刻）。窓より古いものは数えない。
    /// 開始への応答が来ても消さない（開始直後に止まる繰り返しも
    /// 暴走として数えるため）。開始・停止・切断の区切りで消す。
    private var autoRestartTimes: [Date] = []
    /// 自動再開を上限まで繰り返して諦めたときに呼ばれる。
    /// ContentView が通知へつなぐ。
    var onAutoRestartGaveUp: (() -> Void)?

    /// ハンドシェイクの返事（種別701）を待つ制限時間（秒）。
    /// 実測では返事が途中で止まって枠にならないこともあった
    /// ため、待ちはこの時間で打ち切って開始へ進む。
    static let handshakeTimeout: TimeInterval = 2.5
    /// ハンドシェイクの返事待ちかどうか。購読の成立から、
    /// 返事が届くか制限時間が過ぎるまでの間だけ立つ。
    @Published private(set) var handshakePending = false
    private var handshakeTimer: Timer?
    /// ハンドシェイクの世代。接続のたびに進め、古い接続の
    /// 待ちのタイマーが新しい接続の開始を早めないようにする。
    private var handshakeGeneration = 0

    /// 重要な制御（動作6・動作7）の再送予定。
    private let retrier = ControlRetrier()
    private var retryTimer: Timer?

    /// 現状読み取り（種別720）の制限時間（1往復ごと、秒）。
    /// 2往復あるので、応答が全く無い場合でも開始はこの
    /// 2倍までしか遅れない。
    static let stateSyncTimeout: TimeInterval = 1.0
    /// 現状読み取りの途中かどうか。ハンドシェイクの完了から、
    /// 読み取りが終わるか失敗するまでの間だけ立つ。
    @Published private(set) var stateSyncPending = false
    /// 直近に読み取れた本体の現在の周波数（Hz）。
    @Published private(set) var deviceFrequencyHz: Double?
    /// 本体の現状が読み取れているかどうか。読み取りに失敗した
    /// 接続では false のままで、その間は表示がアプリ側の
    /// 保持値であることが分かるようにするための材料。
    @Published private(set) var deviceStateSynced = false
    /// 現状が読み取れたときに呼ばれる。ContentView が
    /// ReceiverState の表示へつなぐ。
    var onDeviceFrequency: ((Double) -> Void)?
    /// 現状読み取りが失敗したときに呼ばれる。ContentView が
    /// 通知へつなぐ。
    var onStateSyncFailed: (() -> Void)?

    /// 現状読み取りの段階（ポインタ→周波数の順）。
    private enum StateSyncStep { case pointer, frequency }
    private var stateSyncStep: StateSyncStep = .pointer
    private var stateSyncTimer: Timer?
    /// 現状読み取りの世代。接続のたびに進め、古い接続の
    /// 待ちのタイマーが新しい接続の読み取りを終わらせない
    /// ようにする（ハンドシェイクの世代と同じ作り）。
    private var stateSyncGeneration = 0
    /// 読み取り要求に付けるセッション用の magic（接続ごとに
    /// 乱数で決める。既存クライアントと同じ作法）。
    private var stateSyncMagic: UInt32 = 0
    /// 周波数欄の読み取り先（現用レコード＋0x40）。
    private var stateSyncFrequencyAddress: UInt32 = 0

    /// 720 の magic に使う値。700 のセッション番号
    /// （handshakePayload の 0x4B313050）にそろえる
    /// （CLAUDE-REPLY-20261209-2335 の指摘7。720 がセッションを
    /// 照合している場合に黙って捨てられないため）。
    static let sessionMagic: UInt32 = 0x4B31_3050

    /// 流しの途絶の見張り（0.58）。BLE では 723 の返事が戻らない
    /// ため、本体の自動停止（合図の途絶など）を返事で知ることが
    /// できない（指摘8）。代わりに「受信が途絶えた時間」で判定し、
    /// streamSilenceLimit を超えたら開始手順を送り直す。
    static let streamSilenceLimit: TimeInterval = 8.0
    static let livenessCheckInterval: TimeInterval = 2.0
    private var livenessTimer: Timer?
    private var lastActivityAt: Date?

    #if canImport(UIKit)
    /// 購読成立から開始手順の終わりまでのバックグラウンド実行枠
    /// （指摘4。バックグラウンドではタイマーが回らず、700・720 の
    /// 待ちの時間切れが来ないまま開始が出ない形を防ぐ）。
    private var startupBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    #endif

    private func beginStartupBackgroundTask() {
        #if canImport(UIKit)
        endStartupBackgroundTask()
        startupBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "k10dongle.startup"
        ) { [weak self] in
            self?.endStartupBackgroundTask()
        }
        #endif
    }

    private func endStartupBackgroundTask() {
        #if canImport(UIKit)
        if startupBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(startupBackgroundTask)
            startupBackgroundTask = .invalid
        }
        #endif
    }

    // MARK: - 操作

    func startStreaming() {
        wantsStreaming = true
        autoRestartTimes.removeAll()
        onStartRequested?()
        beginCapture()
        startKeepalive()
        endStartupBackgroundTask()
    }

    func stopStreaming() {
        // ハンドシェイクの返事待ちの間に止められたら、待ちの
        // 後に開始手順が進んでしまわないよう待ちを取り消す。
        // 現状読み取りの途中で止められた場合も同じ。
        cancelHandshake()
        cancelStateSync()
        wantsStreaming = false
        retuneRestartPending = false
        autoRestartTimes.removeAll()
        stopKeepalive()
        endStartupBackgroundTask()
        isStreaming = false
        sendAction(0)
    }

    /// 周波数の変更を本体へ反映する（種別723の動作7）。
    /// パネルの状態機械（ReceiverState）から、周波数が確定・
    /// 変更されるたびに呼ばれる。
    /// 接続していなければ何も送らない（アプリ内状態だけが
    /// 変わる）。接続していて流していないときは動作7だけを
    /// 送る。流している最中は「停止（動作0）→ 動作7 → 開始
    /// 手順」の順で送り直す（開始手順の中で合図の武装と
    /// モードの送り直しも行われる）。合図のタイマーは張った
    /// ままにし、開始手順の中で武装し直される。
    /// 本体は BandOf で判定できない周波数を無視する。同調の
    /// たびの読み戻しは行わない（接続時の現状読み取りは、
    /// 開始手順の前に別に行う）。
    func applyFrequency(_ frequencyHz: Double) {
        guard isConnected else { return }
        if wantsStreaming {
            retuneRestartPending = true
            sendAction(0)
            sendTune(frequencyHz)
            beginCapture()
        } else {
            sendTune(frequencyHz)
        }
    }

    /// 流すモードを設定する。流している最中なら、本体へ動作8を
    /// 送ってその場で切り替える。流していないときは保持だけ変え、
    /// 次の開始手順で反映する。再接続時の流し直しも開始手順を
    /// 通るため、保持が合っていれば切り替え直しになる。
    /// 受け側の切り替え（セッションを閉じる等）は ContentView が
    /// StreamReceiver.handleStreamModeSwitch で先に行う。
    func applyStreamMode(_ mode: StreamMode) {
        streamMode = mode
        if wantsStreaming {
            sendModeSwitch()
        }
    }

    /// ドングルモード（本体が音を出さない状態）を解除する。
    /// 種別723の動作6を送る。BLE（ポート2）からのときだけ有効で、
    /// 解除すると本体は通常どおり音を出すようになる。
    /// セッション画面の管理操作から呼ばれる。
    /// 解除は冪等なので、初回に加えて再送も行う（ControlRetrier）。
    func releaseDongleMode() {
        sendWithRetries(
            payload: DongleProtocol.captureControlPayload(action: 6),
            slot: .release)
    }

    // MARK: - 接続の変化

    /// 購読が成立した（接続した、または再接続した）ときに呼ばれる。
    /// 接続したら自動で流しを始める（受信機の電源を入れる相当）。
    /// ただし開始手順の前に、種別700のハンドシェイクを挟む
    /// （beginHandshake）。手動で止める操作はセットモードの
    /// 接続設定に置く。止めた後に切断・再接続した場合は、
    /// 電源を入れ直した扱いでまた始める。
    func handleSubscribed() {
        isConnected = true
        beginStartupBackgroundTask()
        beginHandshake()
    }

    /// 切断されたときに呼ばれる。合図は止めるが、開始の意図は残す。
    /// ハンドシェイクの返事待ちと、重要な制御の再送予定も
    /// ここで取り消す（切断後に送り直さないため）。
    func handleDisconnected() {
        isConnected = false
        cancelHandshake()
        cancelStateSync()
        cancelRetries()
        retuneRestartPending = false
        autoRestartTimes.removeAll()
        stopKeepalive()
        endStartupBackgroundTask()
        isStreaming = false
    }

    // MARK: - ハンドシェイク

    /// 購読の成立直後のハンドシェイク。種別700を1回送り、
    /// 種別701の返事を待ってから開始手順へ進む。返事が
    /// 組み立てられないまま制限時間が過ぎても開始は止めない
    /// （700 を送ること自体が要点の可能性があるため）。
    /// 送信は従来の送信先（sendPayload）から出す。接続を
    /// 確立するまでの送信は、制御専用経路（応答あり・1件
    /// ずつ）の完了待ちに依存させないため（0.53 の回帰対策。
    /// 詳しくはクラスの説明の送信の振り分けを参照）。
    private func beginHandshake() {
        handshakeGeneration += 1
        let generation = handshakeGeneration
        handshakePending = true
        sendPayload?(DongleProtocol.handshakePayload(now: Date()))
        handshakeTimer?.invalidate()
        handshakeTimer = Timer.scheduledTimer(
            withTimeInterval: Self.handshakeTimeout, repeats: false
        ) { [weak self] _ in
            self?.finishHandshake(generation: generation)
        }
    }

    /// 種別701の返事が組み立てられたときに StreamReceiver から
    /// 呼ばれる。返事待ちの間なら、制限時間を待たずに開始
    /// 手順へ進む。待ちでないとき（開始済み・切断後）は何もしない。
    func handleHandshakeResponse() {
        finishHandshake(generation: handshakeGeneration)
    }

    /// ハンドシェイクの待ちを終えて、現状読み取りへ進む
    /// （開始手順は読み取りの後）。世代が合わない呼び出し
    /// （古い接続のタイマー）は無視する。
    private func finishHandshake(generation: Int) {
        guard handshakePending, generation == handshakeGeneration else { return }
        handshakePending = false
        handshakeTimer?.invalidate()
        handshakeTimer = nil
        beginStateSync()
    }

    /// ハンドシェイクの待ちを取り消す（開始へは進まない）。
    /// 切断と手動停止で使う。
    private func cancelHandshake() {
        handshakeGeneration += 1
        handshakePending = false
        handshakeTimer?.invalidate()
        handshakeTimer = nil
    }

    // MARK: - 現状読み取り

    /// 現状読み取りを始める。まず現用レコードへのポインタ
    /// （0x20000184）を種別720で読み、応答が来たらその先の
    /// レコード +0x40 の周波数欄を読む。
    /// 送信はハンドシェイクと同じく従来の送信先
    /// （sendPayload）から出す（接続確立までの経路を制御
    /// 専用経路の完了待ちに依存させないため）。
    private func beginStateSync() {
        stateSyncGeneration += 1
        let generation = stateSyncGeneration
        stateSyncPending = true
        deviceStateSynced = false
        stateSyncStep = .pointer
        stateSyncMagic = Self.sessionMagic
        sendPayload?(DongleProtocol.readMemoryPayload(
            address: DongleProtocol.currentRecordPointerAddress,
            length: 4, magic: stateSyncMagic))
        armStateSyncTimer(generation: generation)
    }

    /// 種別720の応答ペイロードを受け取る。StreamReceiver が
    /// 振り分ける。読み取り中でないとき（開始済み・切断後）は
    /// 何もしない。アドレスや長さが合わない応答は、読み取りの
    /// 応答ではないもの（種別719への応答など）として無視し、
    /// 制限時間の判定に任せる。
    func handleMemoryReadResponse(payload: Data) {
        guard stateSyncPending else { return }
        switch stateSyncStep {
        case .pointer:
            guard let data = DongleProtocol.parseReadMemoryResponse(
                    payload,
                    address: DongleProtocol.currentRecordPointerAddress,
                    length: 4) else { return }
            let pointer = [UInt8](data).u32LE(at: 0)
            // ポインタは RAM の範囲内だけを相手にする。
            // 範囲外は読み違いとして、その場で失敗にする。
            guard (0x2000_0000..<0x2001_0000).contains(pointer) else {
                failStateSync(generation: stateSyncGeneration)
                return
            }
            stateSyncFrequencyAddress =
                pointer + DongleProtocol.recordFrequencyOffset
            stateSyncStep = .frequency
            sendPayload?(DongleProtocol.readMemoryPayload(
                address: stateSyncFrequencyAddress,
                length: 4, magic: stateSyncMagic))
            armStateSyncTimer(generation: stateSyncGeneration)
        case .frequency:
            guard let data = DongleProtocol.parseReadMemoryResponse(
                    payload,
                    address: stateSyncFrequencyAddress,
                    length: 4) else { return }
            let units = [UInt8](data).u32LE(at: 0)
            guard let hz = DongleProtocol.frequencyHz(
                fromUnits: units) else {
                failStateSync(generation: stateSyncGeneration)
                return
            }
            completeStateSync(frequencyHz: hz)
        }
    }

    /// 読み取りが終わったので、値を表示側へ渡して開始手順へ
    /// 進む。
    private func completeStateSync(frequencyHz: Double) {
        stateSyncPending = false
        stateSyncTimer?.invalidate()
        stateSyncTimer = nil
        deviceFrequencyHz = frequencyHz
        deviceStateSynced = true
        onDeviceFrequency?(frequencyHz)
        startStreaming()
    }

    /// 読み取りの失敗（制限時間切れ、範囲外の値）。従来の
    /// 表示（アプリ側の保持値）のまま開始へ進み、失敗は
    /// 通知で知らせる。世代が合わない呼び出しは無視する。
    private func failStateSync(generation: Int) {
        guard stateSyncPending,
              generation == stateSyncGeneration else { return }
        stateSyncPending = false
        stateSyncTimer?.invalidate()
        stateSyncTimer = nil
        deviceStateSynced = false
        onStateSyncFailed?()
        startStreaming()
    }

    /// 現状読み取りを取り消す（開始へは進まない）。切断と
    /// 手動停止で使う。
    private func cancelStateSync() {
        stateSyncGeneration += 1
        stateSyncPending = false
        stateSyncTimer?.invalidate()
        stateSyncTimer = nil
    }

    /// 1往復ごとの制限時間のタイマーを張り直す。
    private func armStateSyncTimer(generation: Int) {
        stateSyncTimer?.invalidate()
        stateSyncTimer = Timer.scheduledTimer(
            withTimeInterval: Self.stateSyncTimeout, repeats: false
        ) { [weak self] _ in
            self?.failStateSync(generation: generation)
        }
    }

    // MARK: - 応答の処理

    /// 種別723の応答ペイロードを受け取る。StreamReceiver が振り分ける。
    /// now は自動再開の回数を数えるための時刻（検証で差し替える）。
    func handleResponse(payload: Data, now: Date = Date()) {
        guard let flag = DongleProtocol.captureControlFlag(from: payload) else { return }
        lastStatusFlag = flag
        if flag != 0 {
            isStreaming = true
            retuneRestartPending = false
        } else {
            isStreaming = false
            if wantsStreaming && !retuneRestartPending {
                // 自分から停止を送っていないのに本体が止まっている。
                // 自分から停止した場合は stopStreaming で開始の
                // 意図が落ちているので、ここへ入るのは使う人が
                // 停止を押していない場合だけになる。本体側の
                // 自動停止（合図の途絶など）とみなし、開始手順を
                // 送り直して再開する。合図は止めない（タイマーは
                // 張ったままで、開始手順の中で武装し直される）。
                // 受信側の追跡リセット（onStartRequested）は
                // 呼ばない（接続は生きていて、枠の通し番号は
                // 続いているため）。
                // （周波数変更に伴う再開始の途中の停止応答は、
                // retuneRestartPending が立っている間はここへ入らない）
                autoRestart(now: now, reason: "statusFlag0")
            }
        }
    }

    /// 意図しない停止からの再開。短時間に繰り返す場合は暴走と
    /// みなして諦める（従来の handleResponse の処理を切り出した）。
    private func autoRestart(now: Date, reason: String) {
        BLELogStore.shared.recordConnection(
            stage: "stream.autoRestart", detail: reason)
        autoRestartTimes = autoRestartTimes.filter {
            now.timeIntervalSince($0) < Self.autoRestartWindow
        }
        if autoRestartTimes.count >= Self.autoRestartLimit {
            wantsStreaming = false
            autoRestartTimes.removeAll()
            stopKeepalive()
            onAutoRestartGaveUp?()
        } else {
            autoRestartTimes.append(now)
            beginCapture()
        }
    }

    // MARK: - 内部

    /// 開始の手順。動作1（開始）→ 動作 0xFF（合図。武装し直す）→
    /// 動作5（設定変更）の順で送る。取り込みの開始で武装が解けるため、
    /// 開始のたびにこの順で送り直す。再接続時の流し直しもここを通る。
    /// 取り込み開始のたびに本体のモードは T61 へ戻るため、T98 で
    /// 流すときは最後に動作8（引き数 1）を続けて送る。順序は
    /// 崩さないこと（動作8は開始の後に送るのが確定仕様）。
    private func beginCapture() {
        // 開始直後は流しが来るまで少しかかるので、途絶の数え始めを
        // ここに置く。
        lastActivityAt = Date()
        sendAction(1)
        sendKeepalive(now: Date())
        sendControl(DongleProtocol.captureSettingsPayload(
            intervalTicks: Self.settingsIntervalTicks,
            maxPayloadBytes: Self.settingsMaxPayloadBytes))
        if streamMode == .t98 {
            sendModeSwitch()
        }
    }

    /// 動作8（モード切り替え）を、保持しているモードの引き数で送る。
    private func sendModeSwitch() {
        sendControl(DongleProtocol.captureModePayload(
            modeArgument: streamMode.deviceArgument))
    }

    /// 動作7（周波数切り替え）を送る。同調の手順（流し中は
    /// 停止→動作7→開始し直し）の形は変えず、動作7の枠その
    /// ものにだけ再送を足す（同じ周波数への切り替えは冪等）。
    private func sendTune(_ frequencyHz: Double) {
        sendWithRetries(
            payload: DongleProtocol.captureTunePayload(
                frequencyHz: frequencyHz),
            slot: .tune)
    }

    /// 種別723の動作を送る。キープアライブ（動作 0xFF）だけは
    /// 従来の送信先へ出し、それ以外の制御は制御専用の送信先
    /// へ出す（周期送信のキープアライブが、応答あり書き込みの
    /// 順番待ちで制御を塞がないようにするため）。
    private func sendAction(_ action: UInt8) {
        let payload = DongleProtocol.captureControlPayload(action: action)
        if action == 0xFF {
            sendPayload?(payload)
        } else {
            sendControl(payload)
        }
    }

    /// 制御フレームを制御専用の送信先へ出す。未設定のときは
    /// 従来の送信先で送る。
    private func sendControl(_ payload: Data) {
        if let sendControlPayload {
            sendControlPayload(payload)
        } else {
            sendPayload?(payload)
        }
    }

    // MARK: - 重要な制御の再送

    /// 重要な制御フレームを送り、再送予定も登録する。
    /// 初回はその場で送る。再送は ControlRetrier の間隔で、
    /// タイマーが期限の来た分を送る。初回も再送も、制御
    /// 専用の送信先へ出す。
    private func sendWithRetries(payload: Data, slot: ControlRetrier.Slot) {
        sendControl(payload)
        retrier.register(slot: slot, payload: payload, now: Date())
        armRetryTimer()
    }

    /// 次の再送予定に合わせてタイマーを張り直す。
    /// 予定が無ければタイマーは止めたままにする。
    private func armRetryTimer() {
        retryTimer?.invalidate()
        retryTimer = nil
        guard let fireAt = retrier.nextFireDate else { return }
        retryTimer = Timer.scheduledTimer(
            withTimeInterval: max(0, fireAt.timeIntervalSinceNow),
            repeats: false
        ) { [weak self] _ in
            self?.fireDueRetries()
        }
    }

    /// 期限が来た再送を送り、次のタイマーを張り直す。
    private func fireDueRetries() {
        for payload in retrier.takeDue(now: Date()) {
            sendControl(payload)
        }
        armRetryTimer()
    }

    /// 再送予定を全部取り消す。切断時に使う。
    private func cancelRetries() {
        retrier.cancelAll()
        retryTimer?.invalidate()
        retryTimer = nil
    }

    private func startKeepalive() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = Timer.scheduledTimer(
            withTimeInterval: Self.keepaliveInterval, repeats: true
        ) { [weak self] _ in
            self?.sendKeepalive(now: Date())
        }
        livenessTimer?.invalidate()
        livenessTimer = Timer.scheduledTimer(
            withTimeInterval: Self.livenessCheckInterval, repeats: true
        ) { [weak self] _ in
            self?.checkStreamLiveness(now: Date())
        }
    }

    /// 受信の途絶を見て、流しが止まっていれば開始手順を送り直す。
    func checkStreamLiveness(now: Date) {
        guard wantsStreaming, isConnected,
              !handshakePending, !stateSyncPending,
              let lastActivityAt else { return }
        guard now.timeIntervalSince(lastActivityAt)
                > Self.streamSilenceLimit else { return }
        isStreaming = false
        self.lastActivityAt = now
        autoRestart(now: now, reason: "silence")
    }

    private func stopKeepalive() {
        keepaliveTimer?.invalidate()
        keepaliveTimer = nil
        lastKeepaliveAt = nil
        livenessTimer?.invalidate()
        livenessTimer = nil
        lastActivityAt = nil
    }

    /// 生存の合図（動作 0xFF）を送り、送った時刻を残す。
    /// タイマーと受信駆動の両方からここを通す。
    private func sendKeepalive(now: Date) {
        lastKeepaliveAt = now
        sendAction(0xFF)
    }

    /// フォアグラウンドへ戻ってきたときに ContentView から
    /// 呼ばれる。バックグラウンドの間に本体が自動停止
    /// （合図の途絶）で止まっていた場合、そのままでは止まった
    /// ことに気づけないため、状態問い合わせ（動作 0xFF）を
    /// 1回送って応答を引き出す。応答が handleResponse を
    /// 通ることで、意図しない停止なら開始手順が送り直され、
    /// 流れていれば取り込み中として状態が合う。接続して
    /// いない・流す意図が無いときは何もしない。
    func refreshStatusOnForeground() {
        guard isConnected, wantsStreaming else { return }
        sendKeepalive(now: Date())
    }

    /// 受信（notify）のたびに StreamReceiver から呼ばれる。
    /// バックグラウンドではタイマーが回らないため、前回の
    /// 合図から一定時間を超えていたら、受信をきっかけに合図を
    /// 送る。フォアグラウンドではタイマー（3秒間隔）が先に
    /// 送っているので、ここから送ることはほぼ無い。
    func noteReceivedActivity(now: Date = Date()) {
        if wantsStreaming { lastActivityAt = now }
        guard wantsStreaming, isConnected else { return }
        if let lastKeepaliveAt,
           now.timeIntervalSince(lastKeepaliveAt)
            < Self.receiveDrivenKeepaliveThreshold {
            return
        }
        sendKeepalive(now: now)
    }
}
