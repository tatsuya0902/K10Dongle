import ActivityKit
import Foundation

/// CarPlay・ロック画面に出す内容（ライブアクティビティ）。
/// アプリ本体と、表示する側（K10DongleWidget）の両方で使う。
struct T61ActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// 道の名前と向き。高速の外なら、その旨の文
        var road = ""
        var direction = ""
        /// 503.3 の形。無ければ空
        var kp = ""
        /// 約・推定
        var note = ""
        /// 「梶原トンネルまで 1.2km」「宇治トンネルの中」。無ければ空
        var tunnel = ""
        var inTunnel = false
        /// 鳴っている局。無ければ空（待機中）
        var station = ""
        var frequency = ""
        /// 車両側か（色を変える）
        var isCar = false
        /// 待機中・停止中・未接続
        var status = ""
    }
}
