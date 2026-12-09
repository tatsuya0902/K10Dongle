import Foundation

/// ライブ再生（実時間の復号・再生）の結線を担う。
///
/// StreamReceiver から dibit 列と途切れを受け、LiveT61Decoder
/// で復号した PCM を再生側（LivePlayback）へ渡す。トリガー
/// 保存とは独立に動く（ライブ再生が OFF でも保存は続くし、
/// 保存していなくてもライブ再生はできる）。
///
/// 鳴らすのは T61 のときだけ。ライブ再生の設定が ON で、
/// 選択中のモードが T61 で、方式データに T61 と M-CELP の
/// 節がそろっているときに有効になる（shouldBeActive）。
/// 有効・無効の切り替わりは onActivationChanged で知らせる。
///
/// 音を出すかどうか（shouldBeActive）と、再生側の出力
/// 経路を回し続けるかどうかは分けて考える。出力経路は
/// 接続維持の土台なので、ライブ再生が無効でも、接続
/// していて流しの意図がある間は回し続ける
/// （shouldRunOutput）。その間、復号音声は出ず無音だけが
/// 流れる。再生側（LivePlayback）の開始・停止と、音を
/// 出すかどうかの切り替えは ContentView が決める。
final class LiveAudioController: ObservableObject {
    /// PCM（320 サンプル単位）の渡し先。ContentView が
    /// LivePlayback へつなぐ。
    var onPCM: (([Int16]) -> Void)?
    /// 有効・無効が切り替わったときの通知先。ContentView が
    /// 再生側の開始・停止の再判定へつなぐ。
    var onActivationChanged: ((Bool) -> Void)?

    /// いまライブ再生が有効かどうか。
    private(set) var isActive = false

    private var decoder: LiveT61Decoder?
    /// 復号器を組み立てた方式データ（変わったら組み直す）
    private var configuredPack: ParameterPack?

    /// ライブ再生を有効にする条件。
    /// - 設定（livePlaybackEnabled）が ON
    /// - 選択中のモードが T61（T98 では鳴らさない）
    /// - 方式データに T61 と M-CELP の節がある
    static func shouldBeActive(enabled: Bool, mode: StreamMode,
                               pack: ParameterPack?) -> Bool {
        guard enabled, mode == .t61, let pack else { return false }
        return pack.t61 != nil && pack.mcelp != nil
    }

    /// 再生側の出力経路を回し続ける条件（接続維持のため）。
    /// ライブ再生の設定や復号の有効・無効とは切り離し、
    /// 接続していて流しの意図がある間だけ true。復号
    /// 音声を鳴らすかどうかは shouldBeActive で別に決まる。
    static func shouldRunOutput(isConnected: Bool,
                                wantsStreaming: Bool) -> Bool {
        isConnected && wantsStreaming
    }

    /// 現在の設定・モード・方式データで状態を更新する。
    /// 設定の切り替え、モードの切り替え、方式データの
    /// 読み込みのたびに ContentView が呼ぶ。
    func update(enabled: Bool, mode: StreamMode, pack: ParameterPack?) {
        let active = Self.shouldBeActive(
            enabled: enabled, mode: mode, pack: pack)
        if active, let pack, let t61 = pack.t61, let mcelp = pack.mcelp {
            if decoder == nil || configuredPack != pack {
                let fresh = LiveT61Decoder(params: t61, tables: mcelp)
                fresh.onPCM = { [weak self] samples in
                    self?.onPCM?(samples)
                }
                decoder = fresh
                configuredPack = pack
            }
        } else {
            decoder = nil
            configuredPack = nil
        }
        if active != isActive {
            isActive = active
            onActivationChanged?(active)
        }
    }

    /// StreamReceiver から届いた dibit 列を復号器へ渡す。
    /// 無効のときは何もしない。
    func feed(dibits: [UInt8]) {
        decoder?.feed(dibits)
    }

    /// 列の途切れ。復号器の状態を作り直す。
    func breakContinuity() {
        decoder?.breakContinuity()
    }
}
