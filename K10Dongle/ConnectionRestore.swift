import Foundation

/// 接続の復元（willRestoreState）と、接続の進み具合の
/// 見張りの判定。
///
/// CoreBluetooth に依存しない形に切り出してある。BLEManager
/// が端末や接続の状態をこちらの写しへ変換して渡し、検証
/// ハーネス（ui-rebuild）でも同じコードをそのまま検証
/// できる。

/// 復元された端末の接続状態の写し（CBPeripheralState に対応）。
enum RestoredPeripheralPhase: Equatable {
    case disconnected
    case connecting
    case connected
    case disconnecting
}

/// willRestoreState で引き受けた端末への振る舞い。
enum RestoreAction: Equatable {
    /// 接続済みとして引き受け、サービスの確認からやり直す。
    case resumeConnected
    /// 保存済み端末として直接接続を試み直す。接続試行の
    /// 途中で復元された場合は、いったん取り消してから
    /// 試み直す（取り消しは BLEManager 側が行う）。
    case retryDirect
    /// 接続試行を取り消して、選択式スキャンへ落とす。
    case selectionScan
    /// 引き受けない（未接続のままにする）。
    case leaveDisconnected
}

enum ConnectionRestore {
    /// 復元された端末への振る舞いを決める。
    ///
    /// 接続試行の途中（connecting／disconnecting）で復元
    /// された端末は、そのまま待っても接続完了も失敗も
    /// 返らないことがあり、状態が張り付く。引き継がず、
    /// 保存済みの端末なら直接接続の試み直し、そうでなければ
    /// 選択式スキャンへ落とす、のどちらかにそろえる。
    /// 切断済みで復元された場合は、保存済みの端末だけ
    /// 試み直し、それ以外は引き受けない（張り付く要素は
    /// 無いため、従来の扱いを維持する）。
    static func action(phase: RestoredPeripheralPhase,
                       isSavedDevice: Bool) -> RestoreAction {
        switch phase {
        case .connected:
            return .resumeConnected
        case .connecting, .disconnecting:
            return isSavedDevice ? .retryDirect : .selectionScan
        case .disconnected:
            return isSavedDevice ? .retryDirect : .leaveDisconnected
        }
    }
}

/// BLEManager の接続状態の写し（見張りの判定用）。
enum ConnectionPhase: Equatable {
    case unavailable
    case idle
    case scanning
    case connecting
    case connected
    case subscribed
}

enum ConnectionWatchdogPolicy {
    /// 進展が無いとみなすまでの時間（秒）。接続試行や
    /// サービス確認は通常これより十分早く進む。
    static let timeout: TimeInterval = 5.0

    /// この状態は進展の見張りの対象か。接続試行中
    /// （connecting）と、接続済みだが購読まで進んでいない
    /// 状態（connected）だけを対象にする。購読中・スキャン中・
    /// 未接続は、進展を待つ状態ではないので対象にしない。
    static func needsWatchdog(_ phase: ConnectionPhase) -> Bool {
        phase == .connecting || phase == .connected
    }
}
