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
            // 周波数で組み立てる。
            streamReceiver.triggerSessionProvider = {
                guard let pack = packStore.currentPack else { return nil }
                return SignalTrigger.SessionInfo(
                    modeName: pack.displayName,
                    frequencyHz: receiverState.frequencyHz,
                    modeId: pack.modeId,
                    symbolRateHz: pack.symbolRateHz,
                    recordSymbolDetail: pack.t98 != nil,
                    patterns: SignalTrigger.patterns(from: pack))
            }
            streamController.sendPayload = { payload in
                bleManager.write(DongleProtocol.buildFrame(payload: payload))
            }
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
    }
}
