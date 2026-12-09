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
    /// 種別723の制御フレームは BLEControlWriteSelection と
    /// BLEControlWriteQueue の専用経路で送るため、ここを通る
    /// のはキープアライブ（動作 0xFF）、ハンドシェイク
    /// （種別700）、メモリ読み取り（種別720）だけ。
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
/// CoreBluetooth に依存しない形に切り出してあり、検証
/// ハーネス（ui-rebuild）でも同じコードをそのまま検証できる。
final class BLEControlWriteQueue {
    private(set) var pending: [Data] = []
    /// 送信済みで応答待ちのフレームがあるかどうか。
    private(set) var inFlight = false

    /// 送信待ち＋応答待ちの合計件数。
    var count: Int { pending.count + (inFlight ? 1 : 0) }
    var isEmpty: Bool { pending.isEmpty && !inFlight }

    /// 末尾へフレームを足す。落とすことはしない。
    func enqueue(_ data: Data) {
        pending.append(data)
    }

    /// 次に送るフレームを取り出す。応答待ちのフレームが
    /// ある間は nil（1件ずつ順番に送るため）。
    func beginNext() -> Data? {
        guard !inFlight, !pending.isEmpty else { return nil }
        inFlight = true
        return pending.removeFirst()
    }

    /// 送信したフレームへの応答が返ったときに呼ぶ。
    /// 次のフレームを取り出せるようになる。
    func completeInFlight() {
        inFlight = false
    }

    /// たまっているフレームを全部捨て、応答待ちも下ろす。
    /// 切断したとき用で、つなぎ直した後に切断前の古い制御を
    /// 送ってしまわないため。
    func clear() {
        pending.removeAll()
        inFlight = false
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
    /// 大半は1.5〜2秒ごとに送られるキープアライブ（同じ内容の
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
