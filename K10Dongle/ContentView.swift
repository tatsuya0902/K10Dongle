import SwiftUI

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
    @EnvironmentObject private var fontStore: DeviceFontStore
    @EnvironmentObject private var streamController: StreamController
    @EnvironmentObject private var streamReceiver: StreamReceiver
    @StateObject private var recorder = SessionRecorder()
    @StateObject private var liveAudio = LiveAudioController()
    @StateObject private var livePlayback = LivePlayback()

    /// T61受信の画面を出しているか
    @State private var showingT61 = false

    /// 2 つの画面を入れ替える。上に重ねて表示する形（fullScreenCover）
    /// では、横にしても中身が縦の大きさのまま残ることがあったため。
    /// 受信機の画面は、裏での働きを保つために隠すだけにする。
    private var pages: some View {
        Color.clear
            .overlay {
                GeometryReader { g in
                    // 受信機の画面は縦の並びしか無いので、横のときは
                    // 縦の並びのまま、高さに収まるよう縮めて中央に出す
                    let wide = g.size.width > g.size.height
                    let w: CGFloat = wide ? 412 : g.size.width
                    let h: CGFloat = wide ? 840 : g.size.height
                    ReceiverView(recorder: recorder, showingT61: $showingT61)
                        .frame(width: w, height: h)
                        .scaleEffect(wide ? g.size.height / h : 1)
                        .frame(width: g.size.width, height: g.size.height)
                }
                .opacity(showingT61 ? 0 : 1)
                .allowsHitTesting(!showingT61)
                .accessibilityHidden(showingT61)
            }
            .overlay {
                if showingT61 {
                    T61ReceiverView(onClose: { showingT61 = false })
                }
            }
            .background(Color(red: 0.07, green: 0.07, blue: 0.08).ignoresSafeArea())
    }

    var body: some View {
        pages
            .preferredColorScheme(.dark)
            .onAppear {
                packStore.restorePacks()
                fontStore.restoreLastFont()
                // 受信の流れ: 生バイト列の保存も枠の振り分けも
                // StreamReceiver が担う。
                bleManager.onReceive = { data in
                    streamReceiver.receive(data)
                }
                streamReceiver.recorder = recorder
                // BLE の診断記録（送信側は BLEManager が直接
                // 残し、受信側はここでつないだ記録先へ残す）。
                streamReceiver.logStore = BLELogStore.shared
                streamReceiver.rssiProvider = { bleManager.lastRSSI }
                streamReceiver.onControlResponse = { payload in
                    streamController.handleResponse(payload: payload)
                }
                streamReceiver.onHandshakeResponse = {
                    streamController.handleHandshakeResponse()
                }
                streamReceiver.onMemoryReadResponse = { payload in
                    streamController.handleMemoryReadResponse(payload: payload)
                }
                // 接続時に読み取れた本体の現在の周波数は、表示へ
                // 反映してそちらを正とする。読み取れなかった
                // ときは、表示がアプリ側の保持値であることが
                // 分かるよう通知に出す。
                streamController.onDeviceFrequency = { frequencyHz in
                    receiverState.applyDeviceFrequency(frequencyHz)
                }
                streamController.onStateSyncFailed = {
                    receiverState.setNotice(
                        "本体の現状を読み取れませんでした（表示はアプリの保持値です）")
                }
                streamReceiver.onReceiveActivity = {
                    streamController.noteReceivedActivity()
                }
                // ライブ再生の結線。受けた dibit 列と途切れを
                // 復号器へ渡し、出た PCM を再生側へ渡す。
                // トリガー保存とは独立に動く。
                streamReceiver.onLiveSymbols = { dibits in
                    liveAudio.feed(dibits: dibits)
                }
                streamReceiver.onLiveBreak = {
                    liveAudio.breakContinuity()
                }
                liveAudio.onPCM = { samples in
                    livePlayback.append(samples)
                }
                liveAudio.onActivationChanged = { _ in
                    updateLivePlaybackRunning()
                }
                updateLiveAudio()
                // 状態の復元で、画面が出る前に購読まで戻って
                // いた場合は、接続の変化が届かないため、ここで
                // StreamController 側の状態を合わせる（流しの
                // 開始手順を送り直す）。
                if bleManager.connectionState == .subscribed {
                    streamController.handleSubscribed()
                }
                // 信号トリガー保存のセッション開始に要る情報は、
                // 押された時点ではなく一致した時点の方式データと
                // 周波数で組み立てる。モードは選択中のものを使い、
                // 見張るパターンもそのモードの節から組み立てる。
                streamReceiver.triggerSessionProvider = {
                    guard let pack = packStore.currentPack else { return nil }
                    return SignalTrigger.SessionInfo(
                        modeName: packStore.effectiveDisplayName,
                        frequencyHz: receiverState.frequencyHz,
                        modeId: packStore.effectiveModeId,
                        symbolRateHz: pack.symbolRateHz,
                        recordSymbolDetail: packStore.selectedMode == .t98
                            && pack.t98 != nil,
                        patterns: SignalTrigger.patterns(
                            from: pack, mode: packStore.selectedMode))
                }
                streamController.sendPayload = { payload in
                    bleManager.write(DongleProtocol.buildFrame(payload: payload))
                }
                // 種別723の制御は、制御用の書き込み
                // （応答あり・1件ずつ・エラー時は送り直し）で送る。
                // 生存の合図と、接続確立までの送信（種別700・
                // 720）は上の sendPayload（従来の書き込み）から出す。
                streamController.sendControlPayload = { payload in
                    bleManager.writeControl(DongleProtocol.buildFrame(payload: payload))
                }
                // 流すモードの保持を、選択中のモードに合わせておく
                // （開始前なので送信はしない）。
                streamController.applyStreamMode(packStore.selectedMode)
                streamController.onStartRequested = {
                    streamReceiver.resetTracking()
                }
                // 意図しない停止からの自動再開を上限まで繰り返して
                // 諦めたときは、止まったことが分かるよう通知に出す。
                streamController.onAutoRestartGaveUp = {
                    receiverState.setNotice("本体が停止しました")
                }
                recorder.streamSummaryProvider = {
                    streamReceiver.sessionSummary()
                }
                // パネルの状態機械への写しと依頼先。
                syncPanelModes()
                receiverState.onStreamModeRequested = { mode in
                    packStore.selectMode(mode)
                }
                // 周波数の確定・変更は、本体へ動作7で反映する
                // （接続していなければ StreamController 側で送らない）。
                receiverState.onFrequencyChangeRequested = { frequencyHz in
                    streamController.applyFrequency(frequencyHz)
                }
                // アナログのチャンネル（特小）の呼び出し。
                // ドングルモード中は本体から音が出ないため、
                // 流しを止め、ドングルモードを解除（動作6）して
                // から動作7で同調し、本体から音が出る形にする。
                receiverState.onAnalogChannelRequested = { frequencyHz in
                    streamController.stopStreaming()
                    streamController.releaseDongleMode()
                    streamController.applyFrequency(frequencyHz)
                }
                streamReceiver.triggerRequiredHits =
                    Self.requiredHits(forSqlLevel: receiverState.sqlLevel)
                updateTriggerArming()
            }
            .onChange(of: bleManager.connectionState) { _, newState in
                // 自動再接続では .subscribed → .connecting →
                // .connected → .subscribed と動き、.idle を通ら
                // ない。購読から離れたら、その時点で切断の扱いを
                // する（開始手順の送り直しは、購読が戻ったときの
                // handleSubscribed 側で行う）。
                if newState == .subscribed {
                    streamController.handleSubscribed()
                } else {
                    streamController.handleDisconnected()
                }
                updateLivePlaybackRunning()
            }
            .onChange(of: scenePhase) { _, newPhase in
                // フォアグラウンドへ戻ってきたときの回復。
                // バックグラウンドで接続が落ちていたら再接続を
                // 試み、接続が残っていたら状態問い合わせで
                // 本体の状態と合わせ直す（バックグラウンドの
                // 間に本体が自動停止していた場合の取り戻し）。
                guard newPhase == .active else { return }
                bleManager.reconnectIfNeeded()
                if bleManager.connectionState == .subscribed {
                    streamController.refreshStatusOnForeground()
                }
            }
            .onChange(of: packStore.selectedMode) { _, newMode in
                // モードの切り替え。受け側を先に切り替えて（開いている
                // セッションを閉じ、見張るパターンを組み直す）、その後に
                // 本体へ動作8を送る。開始していないときは保持の
                // 付け替えだけで、送信は次の開始手順に任せる。
                streamReceiver.handleStreamModeSwitch()
                streamController.applyStreamMode(newMode)
                syncPanelModes()
                updateTriggerArming()
                updateLiveAudio()
            }
            .onChange(of: packStore.packs) { _, _ in
                syncPanelModes()
                updateTriggerArming()
                updateLiveAudio()
            }
            .onChange(of: receiverState.livePlaybackEnabled) { _, _ in
                updateLiveAudio()
            }
            .onChange(of: streamController.wantsStreaming) { _, _ in
                updateLivePlaybackRunning()
            }
            .onChange(of: receiverState.recordingEnabled) { _, _ in
                updateTriggerArming()
            }
            .onChange(of: recorder.isRecording) { _, _ in
                // 手動録音が終わったら、録音 ON の間はトリガー
                // 待機へ戻す。トリガーのセッション中は待機が
                // 立ったままなので何もしない。
                updateTriggerArming()
            }
            .onChange(of: receiverState.sqlLevel) { _, level in
                streamReceiver.triggerRequiredHits =
                    Self.requiredHits(forSqlLevel: level)
            }
            .onChange(of: receiverState.monitorHeld) { _, held in
                streamReceiver.setMonitorHold(held)
            }
            .onOpenURL { url in
                // ファイルアプリ等で .json を「K10Dongle で開く」と
                // ここへ届く。中身の検証で方式データ／フォント
                // データに振り分けて取り込み、結果は通知に出す
                // (ドキュメントピッカーを通らない取り込み経路)。
                receiverState.setNotice(FileImport.importFile(
                    at: url, packStore: packStore, fontStore: fontStore))
            }
    }

    /// パネルの状態機械へ、方式データで選べるモードを写す。
    private func syncPanelModes() {
        receiverState.configureModes(
            available: packStore.availableModes,
            selected: packStore.selectedMode,
            displayName: packStore.currentPack?.displayName)
    }

    /// スケルチ相当のレベル（0〜32）から、保存を始めるのに要る
    /// 同期語の一致回数（直近1秒以内）への対応づけ。
    /// レベル 0〜10 は1回（従来動作）、11〜21 は2回、22〜32 は3回。
    static func requiredHits(forSqlLevel level: Int) -> Int {
        1 + min(max(level, 0), 32) / 11
    }

    /// ライブ再生の有効・無効を、現在の設定・モード・
    /// 方式データで更新し、再生側の開始・停止もあわせて決める。
    private func updateLiveAudio() {
        liveAudio.update(enabled: receiverState.livePlaybackEnabled,
                         mode: packStore.selectedMode,
                         pack: packStore.currentPack)
        updateLivePlaybackRunning()
    }

    /// 再生側を回すのは、接続していて流しの意図がある間。
    /// ライブ再生の設定とは切り離してあり、回している間は
    /// 復号音声が無い間も無音を流し続ける（LivePlayback
    /// 側の仕組み）。音声を流し続けることで、バック
    /// グラウンドでもアプリが生き続けて接続が保たれる
    /// 土台になる。復号音声を鳴らすかどうかは、ライブ
    /// 再生の有効・無効（liveAudio.isActive）に合わせる。
    /// 切断・流し停止のときは止めて、音声セッションも
    /// 解放する。
    private func updateLivePlaybackRunning() {
        if LiveAudioController.shouldRunOutput(
            isConnected: streamController.isConnected,
            wantsStreaming: streamController.wantsStreaming) {
            livePlayback.setAudible(liveAudio.isActive)
            livePlayback.start()
        } else {
            livePlayback.stop()
        }
    }

    /// 録音 ON の間は、方式データがあれば信号トリガーの待機を
    /// 保つ。OFF なら待機をやめる（開いているセッションも閉じる）。
    private func updateTriggerArming() {
        if receiverState.recordingEnabled {
            if packStore.currentPack != nil,
               !streamReceiver.triggerArmed,
               !recorder.isRecording {
                streamReceiver.armTrigger()
            }
        } else if streamReceiver.triggerArmed {
            streamReceiver.disarmTrigger()
        }
    }
}
