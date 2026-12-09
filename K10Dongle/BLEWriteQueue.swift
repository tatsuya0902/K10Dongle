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
    /// 特性のプロパティから書き込み種別を選ぶ。
    ///
    /// 応答なし（writeWithoutResponse）に対応していれば、そちらを
    /// 優先する。応答あり（withResponse）は CoreBluetooth の中で
    /// 1件ずつしか進まず、相手（本体）が流しで忙しくて応答が滞ると、
    /// 後ろに並んだ書き込み（キープアライブやドングル解除）が電話
    /// から出ないまま詰まることが実機で確認できているため。
    /// 応答なしに対応していない特性だけ、応答ありへ落とす。
    /// どちらにも対応していなければ nil（その特性には書けない）。
    static func kind(writeWithoutResponse: Bool,
                     write: Bool) -> BLEWriteKind? {
        if writeWithoutResponse { return .withoutResponse }
        if write { return .withResponse }
        return nil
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
    /// このキューに積まれるのは本体への制御フレームで、大半は
    /// 1.5秒ごとに送られるキープアライブ（同じ内容の繰り返し）。
    /// 上限に達するのは相手が長時間受け付けないときだけで、その
    /// 場合は古いキープアライブを抱え込んで新しい制御（ドングル
    /// 解除や同調）を入れられなくなるより、古いものから落として
    /// 新しい制御を必ず入れられる方を優先する。落とすのは常に
    /// 最も古いフレームで、残った分の順序は変わらない。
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
