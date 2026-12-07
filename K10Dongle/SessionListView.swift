import SwiftUI
import UniformTypeIdentifiers

/// 保存済みセッションの一覧（日時・方式名・サイズ）。
/// 方式データの読み込みもここから行う。
struct SessionListView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var packStore: ParameterPackStore
    @State private var sessions: [SessionInfo] = []
    @State private var importingPack = false

    var body: some View {
        NavigationStack {
            Group {
                if sessions.isEmpty {
                    ContentUnavailableView(
                        "セッションがありません",
                        systemImage: "waveform.slash",
                        description: Text("保存を開始すると、ここに日時とサイズが出ます。"))
                } else {
                    List(sessions) { session in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(session.id)
                                .font(.headline.monospaced())
                            HStack(spacing: 8) {
                                if !session.modeName.isEmpty {
                                    Text(session.modeName)
                                }
                                Text(session.sizeText)
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("保存済みセッション")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("方式データ読込") { importingPack = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let pack = packStore.currentPack {
                    Text("現在の方式データ: \(pack.displayName)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                }
                if let error = packStore.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                }
            }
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
        .onAppear { sessions = SessionStore.list() }
    }
}
