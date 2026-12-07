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
            SessionListView()
        }
        .onAppear {
            packStore.restoreLastPack()
            // 受信の流れ: 生バイト列はそのまま保存し、枠の振り分けは
            // StreamReceiver が担う。
            bleManager.onReceive = { [weak recorder] data in
                recorder?.appendTransportData(data, rssi: bleManager.lastRSSI)
                streamReceiver.receive(data)
            }
            streamReceiver.recorder = recorder
            streamReceiver.rssiProvider = { bleManager.lastRSSI }
            streamReceiver.onControlResponse = { payload in
                streamController.handleResponse(payload: payload)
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
