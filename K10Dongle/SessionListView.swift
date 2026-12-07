import SwiftUI

/// 保存済みセッションの一覧（日時・方式名・サイズ）。
struct SessionListView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [SessionInfo] = []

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
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
        .onAppear { sessions = SessionStore.list() }
    }
}
