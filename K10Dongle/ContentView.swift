import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var receiverState: ReceiverState
    @EnvironmentObject private var packStore: ParameterPackStore
    @StateObject private var recorder = SessionRecorder()
    @State private var showingSessions = false
    @State private var importingPack = false

    var body: some View {
        ReceiverView(
            recorder: recorder,
            onShowSessions: { showingSessions = true },
            onImportPack: { importingPack = true }
        )
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingSessions) {
            SessionListView()
        }
        .fileImporter(
            isPresented: $importingPack,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                packStore.importPack(from: url)
            }
        }
        .onAppear {
            packStore.restoreLastPack()
            bleManager.onReceive = { [weak recorder] data in
                recorder?.appendTransportData(data, rssi: bleManager.lastRSSI)
            }
        }
    }
}
