import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
    @EnvironmentObject private var streamController: StreamController
    @EnvironmentObject private var streamReceiver: StreamReceiver
    @StateObject private var recorder = SessionRecorder()
    @State private var showingSessions = false

    var body: some View {
        ReceiverView(
            recorder: recorder,
            onShowSessions: { showingSessions = true }
        )
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingSessions) {
            SessionListView(recorder: recorder)
        }
        .onAppear {
            packStore.restoreLastPack()
            // 受信の流れ: 生バイト列の保存も枠の振り分けも
            // StreamReceiver が担う。
            bleManager.onReceive = { data in
                streamReceiver.receive(data)
            }
            streamReceiver.recorder = recorder
            streamReceiver.rssiProvider = { bleManager.lastRSSI }
            streamReceiver.onControlResponse = { payload in
                streamController.handleResponse(payload: payload)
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
                    recordSymbolDetail: packStore.selectedMode == .t98 && pack.t98 != nil,
                    patterns: SignalTrigger.patterns(
                        from: pack, mode: packStore.selectedMode))
            }
            streamController.sendPayload = { payload in
                bleManager.write(DongleProtocol.buildFrame(payload: payload))
            }
            // 流すモードの保持を、選択中のモードに合わせておく
            // （開始前なので送信はしない）。
            streamController.applyStreamMode(packStore.selectedMode)
            streamController.onStartRequested = {
                streamReceiver.resetTracking()
            }
            recorder.streamSummaryProvider = {
                streamReceiver.sessionSummary()
            }
        }
        .onChange(of: bleManager.connectionState) { _, newState in
            switch newState {
            case .subscribed:
                streamController.handleSubscribed()
            case .idle:
                streamController.handleDisconnected()
            default:
                break
            }
        }
        .onChange(of: packStore.selectedMode) { _, newMode in
            // モードの切り替え。受け側を先に切り替えて（開いている
            // セッションを閉じ、見張るパターンを組み直す）、その後に
            // 本体へ動作8を送る。開始していないときは保持の
            // 付け替えだけで、送信は次の開始手順に任せる。
            streamReceiver.handleStreamModeSwitch()
            streamController.applyStreamMode(newMode)
        }
    }
}
