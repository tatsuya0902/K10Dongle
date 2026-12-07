import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 保存済みセッションの一覧（日時・方式名・サイズ）。
/// 方式データの読み込みもここから行う。
/// 各セッションは共有シートで書き出せる（生バイト列、枠ごとの記録、
/// 欠け集計などをパソコンで解析するため）。
struct SessionListView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var packStore: ParameterPackStore
    @EnvironmentObject private var bleManager: BLEManager
    @EnvironmentObject private var streamController: StreamController
    @State private var sessions: [SessionInfo] = []
    @State private var importingPack = false
    @State private var exportTarget: SessionInfo?
    @State private var dongleModeReleased = false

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
                        HStack(spacing: 8) {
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
                            Spacer()
                            Button {
                                exportTarget = session
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("書き出し")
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Button("ドングルモード解除") {
                            streamController.releaseDongleMode()
                            dongleModeReleased = true
                        }
                        .disabled(bleManager.connectionState != .subscribed)
                        if dongleModeReleased {
                            Text("解除を送りました")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("本体が音を出さない状態（ドングルモード）を解除します。解除すると、本体は通常どおり音を出すようになります。接続中だけ押せます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let pack = packStore.currentPack {
                        Text("現在の方式データ: \(pack.displayName)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let error = packStore.lastError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, 8)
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
        .sheet(item: $exportTarget) { session in
            ActivityViewController(
                items: SessionStore.fileURLs(for: session.id).map { $0 as Any })
        }
        .onAppear { sessions = SessionStore.list() }
    }
}

/// iOS の共有シート。セッション内のファイルをそのまま渡す。
private struct ActivityViewController: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
