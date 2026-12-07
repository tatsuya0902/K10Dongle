import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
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
            bleManager.onReceive = { [weak recorder] data in
                recorder?.appendTransportData(data, rssi: bleManager.lastRSSI)
            }
        }
    }
}
