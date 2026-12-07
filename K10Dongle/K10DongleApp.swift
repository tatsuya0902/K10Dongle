import SwiftUI

@main
struct K10DongleApp: App {
    @StateObject private var bleManager = BLEManager()
    @StateObject private var receiverState = ReceiverState()
    @StateObject private var packStore = ParameterPackStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bleManager)
                .environmentObject(receiverState)
                .environmentObject(packStore)
        }
    }
}
