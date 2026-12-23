import SwiftUI

@main
struct K10DongleApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var bleManager = BLEManager()
    @StateObject private var receiverState = ReceiverState()
    @StateObject private var packStore = ParameterPackStore()
    @StateObject private var fontStore = DeviceFontStore()
    @StateObject private var streamController = StreamController()
    @StateObject private var streamReceiver = StreamReceiver()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bleManager)
                .environmentObject(receiverState)
                .environmentObject(packStore)
                .environmentObject(fontStore)
                .environmentObject(streamController)
                .environmentObject(streamReceiver)
        }
    }
}
