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
        NavigationStack {
            ReceiverView(recorder: recorder)
                .navigationTitle("K10Dongle")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("セッション") { showingSessions = true }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("パック読込") { importingPack = true }
                    }
                }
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
        }
        .onAppear {
            packStore.restoreLastPack()
            bleManager.onReceive = { [weak recorder] data in
                recorder?.appendTransportData(data, rssi: bleManager.lastRSSI)
            }
        }
    }
}
