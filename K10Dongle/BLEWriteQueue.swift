import Foundation

/// fff2 への書き込み種別の選び方と、応答なし書き込みの送信キュー。
///
/// CoreBluetooth に依存しない形に切り出してある。BLEManager が
/// 特性のプロパティを真偽値で渡して使い、検証ハーネス
/// （ui-rebuild）でも同じコードをそのまま検証できる。

enum BLEWriteKind: Equatable {
    case withResponse
    case withoutResponse
}

enum BLEWriteSelection {
    /// 特性のプロパティから書き込み種別を選ぶ（制御フレーム
    /// 以外の送信経路用）。
    ///
    /// 生存の合図（動作 0xFF）以外の送信は
    /// BLEControlWriteSelection と BLEControlWriteQueue の
    /// 専用経路で送るため、ここを通るのはキープアライブだけ
    /// （応答なし書き込みは合図だけに限る）。
    /// 応答なし（writeWithoutResponse）に対応していれば、そちらを
    /// 優先する。応答あり（withResponse）は CoreBluetooth の中で
    /// 1件ずつしか進まず、周期送信のキープアライブが後ろの
    /// 送信を塞がないようにするため。
    /// 応答なしに対応していない特性だけ、応答ありへ落とす。
    /// どちらにも対応していなければ nil（その特性には書けない）。
    static func kind(writeWithoutResponse: Bool,
                     write: Bool) -> BLEWriteKind? {
        if writeWithoutResponse { return .withoutResponse }
        if write { return .withResponse }
        return nil
    }
}

enum BLEControlWriteSelection {
    /// 制御フレーム（種別723、キープアライブを除く）の
    /// 書き込み種別の選び方。
    ///
    /// 応答あり（write）に対応していれば応答ありを最優先する。
    /// 同じ iPhone の nRF Connect から応答あり書き込みで送った
    /// 動作7の枠が本体に届いた実証（2026-12-09）に合わせた
    /// 選び方で、応答なし＋汎用キューで送っていたアプリからは
    /// 動作6・動作7が一度も届かなかった。
    /// 応答ありに非対応で応答なしだけに対応する特性では、
    /// 応答なしへ落とす。どちらにも対応していなければ nil。
    static func kind(write: Bool,
                     writeWithoutResponse: Bool) -> BLEWriteKind? {
        if write { return .withResponse }
        if writeWithoutResponse { return .withoutResponse }
        return nil
    }
}

/// 制御フレーム専用の送信キュー（応答あり書き込み用）。
///
/// 応答あり書き込みは1件ずつしか進められないため、順番は
/// ここで管理する。先頭の1件を取り出して送り、応答
/// （didWriteValueFor）が返ってから次を取り出す。
/// 制御フレームは落とさない。上限を超えたら古いものから
/// 落とす BLEWriteQueue とは扱いを分けてある（キープアライブ
/// の繰り返しに押し出されて制御が消える経路を断つため）。
/// 書き込みがエラーで戻ってきたフレームは、先頭へ戻して
/// 送り直す（試行回数の上限あり）。上限まで失敗が続いた
/// フレームは捨てて次へ進む（詰まった1件が後ろ全部を
/// 止めないため）。
/// この送り直しは書き込み自体の失敗への対処で、種別723の
/// 冪等な制御（動作6・動作7）を時間をおいて送り直す
/// ControlRetrier とは層が違う。両方が働いても、専用キュー
/// の中で順番は保たれる。
/// CoreBluetooth に依存しない形に切り出してあり、検証
/// ハーネス（ui-rebuild）でも同じコードをそのまま検証できる。
final class BLEControlWriteQueue {
    /// 1つのフレームへの送信試行の上限（初回＋送り直し2回）。
    static let maxAttempts = 3

    private struct Item {
        let frame: Data
        var attempts: Int
    }

    private var items: [Item] = []
    private var inFlightItem: Item?

    /// 送信待ちのフレーム列（検証用）。
    var pending: [Data] { items.map(\.frame) }
    /// 送信済みで応答待ちのフレームがあるかどうか。
    var inFlight: Bool { inFlightItem != nil }
    /// 応答待ちのフレームそのもの（診断記録用。書き込みの
    /// 結果がどの枠へのものかを記録に残すために使う）。
    var inFlightFrame: Data? { inFlightItem?.frame }
    /// 応答待ちのフレームの、これまでの送信試行回数
    /// （診断記録用）。
    var inFlightAttempts: Int { inFlightItem?.attempts ?? 0 }

    /// 送信待ち＋応答待ちの合計件数。
    var count: Int { items.count + (inFlightItem != nil ? 1 : 0) }
    var isEmpty: Bool { items.isEmpty && inFlightItem == nil }

    /// 末尾へフレームを足す。落とすことはしない。
    func enqueue(_ data: Data) {
        items.append(Item(frame: data, attempts: 0))
    }

    /// 次に送るフレームを取り出す。応答待ちのフレームが
    /// ある間は nil（1件ずつ順番に送るため）。
    func beginNext() -> Data? {
        guard inFlightItem == nil, !items.isEmpty else { return nil }
        inFlightItem = items.removeFirst()
        return inFlightItem?.frame
    }

    /// 送信したフレームへの応答が成功で返ったときに呼ぶ。
    /// 次のフレームを取り出せるようになる。
    func completeInFlight() {
        inFlightItem = nil
    }

    /// 送信したフレームへの応答がエラーで返ったときに呼ぶ。
    /// 試行回数が上限未満なら、そのフレームを先頭へ戻して
    /// 送り直せるようにし、true を返す。上限に達したら
    /// フレームを捨てて false を返す（呼び出し側は次の
    /// フレームへ進む）。応答待ちが無ければ false。
    @discardableResult
    func failInFlight() -> Bool {
        guard var item = inFlightItem else { return false }
        inFlightItem = nil
        item.attempts += 1
        guard item.attempts < Self.maxAttempts else { return false }
        items.insert(item, at: 0)
        return true
    }

    /// たまっているフレームを全部捨て、応答待ちも下ろす。
    /// 切断したとき用で、つなぎ直した後に切断前の古い制御を
    /// 送ってしまわないため。
    func clear() {
        items.removeAll()
        inFlightItem = nil
    }
}

/// 応答なし書き込みの送信キュー。
///
/// 応答なし書き込みは、相手が受け付けられる間
/// （canSendWriteWithoutResponse）だけ実際に送れる。送れない間に
/// 来たフレームはここへ FIFO でためておき、受け付けが再開した
/// とき（peripheralIsReady）に古いものから流し直す。順序は保つ。
final class BLEWriteQueue {
    /// キューにためるフレーム数の上限。
    static let maxPending = 64

    private(set) var pending: [Data] = []

    var count: Int { pending.count }
    var isEmpty: Bool { pending.isEmpty }

    /// 末尾へフレームを足す。足した結果が上限を超えたら、先頭
    /// （最も古いフレーム）から落として上限に収め、落とした数を返す。
    ///
    /// このキューに積まれるのは制御フレーム以外のフレームで、
    /// 大半は3秒ごとに送られるキープアライブ（同じ内容の
    /// 繰り返し）。種別723の制御フレームは専用の
    /// BLEControlWriteQueue で送るため、ここには入らない。
    /// 上限に達するのは相手が長時間受け付けないときだけで、その
    /// 場合は古いキープアライブを抱え込むより、古いものから
    /// 落として新しいフレームを入れられる方を優先する。落とす
    /// のは常に最も古いフレームで、残った分の順序は変わらない。
    @discardableResult
    func enqueue(_ data: Data) -> Int {
        pending.append(data)
        var dropped = 0
        while pending.count > Self.maxPending {
            pending.removeFirst()
            dropped += 1
        }
        return dropped
    }

    /// 先頭のフレームを取り出す。空なら nil。
    func dequeue() -> Data? {
        guard !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    /// たまっているフレームを全部捨てる。切断したとき用で、
    /// つなぎ直した後に切断前の古い制御を送ってしまわないため。
    func clear() {
        pending.removeAll()
    }
}

/// 間隔をあけて1件ずつ送る送信キュー（0.58〜）。
///
/// 流しの最中は応答あり書き込みを使わない方針に合わせ、制御も
/// 合図も応答なしで、前の送信から一定時間あけて1件ずつ出す
/// （CLAUDE-REPLY-20261209-2335 の指摘1）。間隔の管理は
/// BLEManager が持ち、このキューは順序と間引きだけを担う。
/// - 制御（種別723の動作 0xFF 以外）は落とさない
/// - 合図（動作 0xFF）は、まだ出ていない合図が残っていれば
///   新しく積まない（同じ内容の繰り返しで行列を伸ばさない）
/// - 上限を超えたら、制御以外の古いものから落とす
/// CoreBluetooth に依存しない形にしてあり、検証ハーネスでも
/// そのまま検証できる。
final class PacedWriteQueue {
    enum Kind: Equatable {
        case control
        case keepalive
        case legacy
    }

    struct Item: Equatable {
        let frame: Data
        let kind: Kind
    }

    static let maxPending = 32

    private(set) var items: [Item] = []

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }

    /// 末尾へ積む。合図を間引いたときは false。
    /// dropped には上限で落とした件数を足す。
    @discardableResult
    func enqueue(_ frame: Data, kind: Kind, dropped: inout Int) -> Bool {
        if kind == .keepalive,
           items.contains(where: { $0.kind == .keepalive }) {
            return false
        }
        items.append(Item(frame: frame, kind: kind))
        while items.count > Self.maxPending,
              let index = items.firstIndex(where: { $0.kind != .control }) {
            items.remove(at: index)
            dropped += 1
        }
        return true
    }

    func peek() -> Item? { items.first }

    func removeFirst() {
        if !items.isEmpty { items.removeFirst() }
    }

    func clear() {
        items.removeAll()
    }
}
