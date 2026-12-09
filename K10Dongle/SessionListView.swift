import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 録音データの一覧（日時・方式名・サイズ）。
/// セットモードの「録音データ」から開く。保存済みデータの扱いは
/// 本体と関係ないので、受信機の操作文法ではなく普通のアプリの
/// 作法に寄せている。行は表示だけにし、タップで詳細画面を
/// 開く。横スワイプでは詳細・書き出し・削除を出し、選択モード
/// では複数選んでまとめて削除できる。各データは共有シートで
/// 書き出せる（生バイト列、枠ごとの記録、欠け集計などを
/// パソコンで解析するため）。方式データの読み込みとドングル
/// 解除は、セットモードの別の項目に置く。
struct SessionListView: View {
    @Environment(\.dismiss) private var dismiss
    /// 録っている最中のデータを削除対象から外すために使う。
    @ObservedObject var recorder: SessionRecorder
    @State private var sessions: [SessionInfo] = []
    @State private var detailTarget: SessionInfo?
    @State private var exportTarget: SessionInfo?
    @State private var editMode: EditMode = .inactive
    @State private var selectedIds: Set<String> = []
    @StateObject private var player = AudioPlayer()

    /// そのセッションを今まさに録っている最中かどうか。
    private func isRecordingNow(_ session: SessionInfo) -> Bool {
        recorder.isRecording && recorder.currentSessionName == session.id
    }

    private var isEditing: Bool { editMode == .active }

    var body: some View {
        NavigationStack {
            Group {
                if sessions.isEmpty {
                    ContentUnavailableView(
                        "録音データがありません",
                        systemImage: "waveform.slash",
                        description: Text("録音すると、ここに日時とサイズが出ます。"))
                } else {
                    List(selection: $selectedIds) {
                        ForEach(sessions) { session in
                            row(for: session)
                                .tag(session.id)
                                .selectionDisabled(isRecordingNow(session))
                                .swipeActions(edge: .leading) {
                                    Button {
                                        detailTarget = session
                                    } label: {
                                        Label("詳細", systemImage: "info.circle")
                                    }
                                    .tint(.blue)
                                }
                                .swipeActions(edge: .trailing) {
                                    if !isRecordingNow(session) {
                                        Button(role: .destructive) {
                                            deleteSession(session)
                                        } label: {
                                            Label("削除", systemImage: "trash")
                                        }
                                    }
                                    Button {
                                        exportTarget = session
                                    } label: {
                                        Label("書き出し", systemImage: "square.and.arrow.up")
                                    }
                                    .tint(.gray)
                                }
                        }
                    }
                    .environment(\.editMode, $editMode)
                }
            }
            .navigationTitle("録音データ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !sessions.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(isEditing ? "完了" : "選択") {
                            withAnimation {
                                editMode = isEditing ? .inactive : .active
                                if !isEditing { selectedIds.removeAll() }
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
                if isEditing {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Text("\(selectedIds.count) 件選択中")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("削除", role: .destructive) {
                            deleteSelectedSessions()
                        }
                        .disabled(selectedIds.isEmpty)
                    }
                }
            }
        }
        .sheet(item: $detailTarget) { session in
            SessionDetailView(
                session: session,
                player: player,
                canDelete: !isRecordingNow(session),
                onDeleted: { sessions = SessionStore.list() })
        }
        .sheet(item: $exportTarget) { session in
            ActivityViewController(
                items: SessionStore.fileURLs(for: session.id).map { $0 as Any })
        }
        .onAppear { sessions = SessionStore.list() }
    }

    /// 一覧の1行。日時（見出し）と、方式名・自動／手動の別・
    /// サイズ（キャプション）の表示だけにする。操作は行に
    /// 置かず、タップで開く詳細画面と横スワイプに寄せる。
    /// 選択モード中は一覧の選択がタップを扱うので何もしない。
    private func row(for session: SessionInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(session.id)
                .font(.headline.monospaced())
            HStack(spacing: 8) {
                if !session.modeName.isEmpty {
                    Text(session.modeName)
                }
                if session.recordKind == "signal" {
                    Text("自動録音")
                } else if session.recordKind == "manual" {
                    Text("手動録音")
                }
                Text(session.sizeText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if !isEditing {
                detailTarget = session
            }
        }
    }

    /// セッションをフォルダごと削除し、一覧を読み直す。
    /// 横スワイプで選んだら確認を挟まずその場で消す形に
    /// してある。再生中なら先に止める。録っている最中の
    /// セッションは呼び出し側で対象から外してある。
    private func deleteSession(_ session: SessionInfo) {
        stopPlaybackIfInside(sessionIds: [session.id])
        if SessionStore.delete(sessionId: session.id) {
            sessions = SessionStore.list()
        }
    }

    /// 選択したセッションをまとめて削除する。録っている最中の
    /// セッションは選択できない形にしてあるが、念のため
    /// ここでも対象から外す。削除後は一覧を読み直し、
    /// 選択モードを抜ける。
    private func deleteSelectedSessions() {
        let targets = sessions.filter {
            selectedIds.contains($0.id) && !isRecordingNow($0)
        }
        stopPlaybackIfInside(sessionIds: Set(targets.map(\.id)))
        for session in targets {
            SessionStore.delete(sessionId: session.id)
        }
        sessions = SessionStore.list()
        selectedIds.removeAll()
        editMode = .inactive
    }

    /// 再生中の音声が、削除するセッションのフォルダ内に
    /// あれば先に止める。
    private func stopPlaybackIfInside(sessionIds: Set<String>) {
        guard let playing = player.playingURL else { return }
        for id in sessionIds
        where playing.path.hasPrefix(SessionStore.directoryURL(for: id).path) {
            player.stop()
            return
        }
    }
}

/// iOS の共有シート。セッション内のファイルをそのまま渡す。
struct ActivityViewController: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
