import Foundation

/// 重要な制御フレームの再送予定を管理する。
///
/// 対象は冪等な2つの制御だけ。
/// - ドングル解除（種別723の動作6）: 何度届いても、本体は
///   ドングルモードを解除するだけ
/// - 周波数切り替え（種別723の動作7）: 同じ周波数への
///   切り替えが重なっても結果は同じ
///
/// 制御の書き込みは応答なし（WriteWithoutResponse）のため、
/// モジュールが忙しいときに黙って捨てられることがある。
/// あわせて BLE では種別723の返事が本体から戻らないため、
/// アプリは命令が効いたかどうかを知る手段がない。当面の
/// 安全策として、初回送信に加えて間隔をあけた再送を2回
/// まで行う（合計3回）。
///
/// 開始（動作1）は対象にしない。開始は本体のモードを
/// T61 へ戻し、後ろに動作5（設定）と動作8（モード）が続く
/// 手順の一部なので、繰り返すと手順が崩れる。キープアライブ
/// （動作 0xFF）は元々周期的に送り続けるものなので対象外。
///
/// 再送の間隔は、初回送信から0.4秒後に1回目、そこから
/// さらに1.2秒後に2回目（初回から合計1.6秒）。
/// - 0.4秒: 応答なし書き込みが捨てられる主因はモジュール
///   側の受け付けの詰まりで、多くは短時間で解消する。
///   キープアライブの間隔（1.5〜2秒）より十分短く、本体の
///   自動停止（合図が5秒途絶えたとき）にも触れない
/// - 1.2秒: 1回目も落ちた場合の予備。詰まりが長引いている
///   ときに短い間隔で重ねても同じ理由で落ちるため、間隔を
///   広げる。合計でも2秒以内に収まり、解除や同調の体感を
///   損なわない
/// - 合計3回で打ち切る。それ以上は同じ経路の不調が続いて
///   いる可能性が高く、重ねても帯域とモジュールの負荷を
///   増やすだけのため
///
/// 同じ slot へ新しい命令が来たら、古い再送予定は捨てて
/// 新しい方を優先する（世代を進めて管理する）。切断時は
/// 全部捨てる。時刻は引数で受ける形にしてあり、検証
/// ハーネス（ui-rebuild）でも同じコードをそのまま検証
/// できる。タイマーの駆動は StreamController が担う。
final class ControlRetrier {
    /// 再送を管理する置き場所。命令の種類ごとに独立。
    enum Slot: Hashable {
        /// ドングル解除（種別723の動作6）
        case release
        /// 周波数切り替え（種別723の動作7）
        case tune
    }

    /// 再送の間隔（秒）。初回送信→1回目の再送→2回目の
    /// 再送の順に使う。
    static let retryDelays: [TimeInterval] = [0.4, 1.2]

    private struct Pending {
        let slot: Slot
        let generation: Int
        let payload: Data
        let fireAt: Date
    }

    /// slot ごとの現在の世代。新しい命令が来るたびと、
    /// 取り消しのたびに進める。
    private var generations: [Slot: Int] = [:]
    private var pending: [Pending] = []

    /// 残っている再送予定の件数。
    var pendingCount: Int { pending.count }

    /// 次の再送予定の時刻。予定が無ければ nil。
    var nextFireDate: Date? { pending.map(\.fireAt).min() }

    /// 初回送信の直後に呼ぶ。同じ slot の古い再送予定は
    /// 捨て、この payload の再送予定を登録する。
    func register(slot: Slot, payload: Data, now: Date) {
        let generation = (generations[slot] ?? 0) + 1
        generations[slot] = generation
        pending.removeAll { $0.slot == slot }
        var fireAt = now
        for delay in Self.retryDelays {
            fireAt = fireAt.addingTimeInterval(delay)
            pending.append(Pending(slot: slot, generation: generation,
                                   payload: payload, fireAt: fireAt))
        }
    }

    /// 期限が来た再送を取り出す。取り出した分は予定から
    /// 消える。世代が現在のものと違う予定は、古い命令の
    /// 残りとして送らずに捨てる。
    func takeDue(now: Date) -> [Data] {
        var due: [Data] = []
        var rest: [Pending] = []
        for item in pending {
            if item.fireAt <= now {
                if item.generation == generations[item.slot] {
                    due.append(item.payload)
                }
            } else {
                rest.append(item)
            }
        }
        pending = rest
        return due
    }

    /// 1つの slot の再送予定を取り消す。
    func cancel(slot: Slot) {
        generations[slot] = (generations[slot] ?? 0) + 1
        pending.removeAll { $0.slot == slot }
    }

    /// 全部の再送予定を取り消す。切断時に使う。
    func cancelAll() {
        cancel(slot: .release)
        cancel(slot: .tune)
    }
}
