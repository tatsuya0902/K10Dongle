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
    /// 録っている最中のセッションを削除対象から外すために使う。
    @ObservedObject var recorder: SessionRecorder
    @State private var sessions: [SessionInfo] = []
    @State private var importingPack = false
    @State private var exportTarget: SessionInfo?
    @State private var deleteTarget: SessionInfo?
    @State private var dongleModeReleased = false
    @StateObject private var player = AudioPlayer()

    /// そのセッションを今まさに録っている最中かどうか。
    private func isRecordingNow(_ session: SessionInfo) -> Bool {
        recorder.isRecording && recorder.currentSessionName == session.id
    }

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
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(session.id)
                                        .font(.headline.monospaced())
                                    HStack(spacing: 8) {
                                        if !session.modeName.isEmpty {
                                            Text(session.modeName)
                                        }
                                        if session.recordKind == "signal" {
                                            Text("トリガー保存")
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
                                if !isRecordingNow(session) {
                                    Button(role: .destructive) {
                                        deleteTarget = session
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("削除")
                                }
                            }
                            DecodeControls(session: session, player: player)
                            T98ExportControls(session: session)
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            if !isRecordingNow(session) {
                                Button(role: .destructive) {
                                    deleteTarget = session
                                } label: {
                                    Label("削除", systemImage: "trash")
                                }
                            }
                        }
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
        .confirmationDialog(
            "このセッションを削除しますか",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible,
            presenting: deleteTarget
        ) { session in
            Button("削除する", role: .destructive) {
                deleteSession(session)
            }
            Button("キャンセル", role: .cancel) {}
        } message: { session in
            Text("\(session.id) のフォルダごと削除します。元に戻せません。")
        }
        .onAppear { sessions = SessionStore.list() }
    }

    /// セッションをフォルダごと削除し、一覧を読み直す。
    /// 再生中なら先に止める。録っている最中のセッションは
    /// 呼び出し側で対象から外してある。
    private func deleteSession(_ session: SessionInfo) {
        if let playing = player.playingURL,
           playing.path.hasPrefix(
               SessionStore.directoryURL(for: session.id).path) {
            player.stop()
        }
        if SessionStore.delete(sessionId: session.id) {
            sessions = SessionStore.list()
        }
        deleteTarget = nil
    }
}

/// セッションの復号と再生の操作。
/// 方式データに復号用の値が入っているときだけ復号ボタンを出す。
/// 復号すると decoded.wav と decoded.json がセッションに増え、
/// 書き出しにも一緒に出る。
private struct DecodeControls: View {
    let session: SessionInfo
    @ObservedObject var player: AudioPlayer
    @EnvironmentObject private var packStore: ParameterPackStore
    @State private var stats: T61Decoder.Stats?
    @State private var hasWav = false
    @State private var decoding = false
    @State private var failed = false

    private var dir: URL { SessionStore.directoryURL(for: session.id) }
    private var wavURL: URL { T61SessionDecoder.decodedWavURL(dir) }
    private var canDecode: Bool {
        guard let pack = packStore.currentPack else { return false }
        guard pack.t61 != nil && pack.mcelp != nil else { return false }
        // 方式の違うセッションへ T61 の復号を誤って適用しない。
        // セッション側に識別子が無い（古い）場合は従来どおり許可する。
        // 両方の節があるパックでは、T61 で保存したセッションの
        // 識別子（モード付き）とだけ照合する。
        return session.modeId.isEmpty || session.modeId == packStore.modeId(for: .t61)
    }
    private var isPlayingThis: Bool {
        player.playingURL == wavURL && player.isPlaying
    }

    var body: some View {
        Group {
            if canDecode || hasWav {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        if canDecode {
                            Button(hasWav ? "再復号" : "復号") { decode() }
                                .disabled(decoding)
                        }
                        if hasWav {
                            Button {
                                player.toggle(url: wavURL)
                            } label: {
                                Label(isPlayingThis ? "停止" : "再生",
                                      systemImage: isPlayingThis ? "stop.fill" : "play.fill")
                            }
                        }
                        if decoding {
                            ProgressView()
                        }
                    }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                    if let stats {
                        Text("復号: フレーム \(stats.frames) / ブロック \(stats.blocks) / 検査一致 \(stats.hashOK)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if hasWav {
                        Text("復号済み")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if failed {
                        Text("復号できませんでした")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .onAppear { refresh() }
    }

    private func refresh() {
        hasWav = T61SessionDecoder.hasDecoded(dir)
        stats = T61SessionDecoder.loadStats(dir)
    }

    private func decode() {
        guard let pack = packStore.currentPack, !decoding else { return }
        decoding = true
        failed = false
        let dir = dir
        Task.detached(priority: .userInitiated) {
            let outcome = T61SessionDecoder.decodeSession(dir: dir, pack: pack)
            await MainActor.run {
                decoding = false
                if let outcome {
                    stats = outcome.stats
                    hasWav = true
                } else {
                    failed = true
                }
            }
        }
    }
}

/// T98 セッションのパソコン側向け書き出しの操作。
/// シンボル列の詳細記録（symbols.jsonl）があるセッションで、
/// 方式データに T98 の値が入っているときだけ出す。
/// 生成すると t98.burst / t98.llr / t98_export.json がセッションに
/// 増え、書き出しにも一緒に出る。
private struct T98ExportControls: View {
    let session: SessionInfo
    @EnvironmentObject private var packStore: ParameterPackStore
    @State private var outcome: T98SessionExport.Outcome?
    @State private var exporting = false
    @State private var failed = false

    private var dir: URL { SessionStore.directoryURL(for: session.id) }
    private var canExport: Bool {
        guard session.hasSymbols, let pack = packStore.currentPack else { return false }
        guard pack.t98 != nil else { return false }
        // 両方の節があるパックでは、T98 で保存したセッションの
        // 識別子（モード付き）とだけ照合する。
        return session.modeId.isEmpty || session.modeId == packStore.modeId(for: .t98)
    }

    var body: some View {
        Group {
            if canExport {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        Button(outcome != nil ? "T98再書き出し" : "T98書き出し") { export() }
                            .disabled(exporting)
                        if exporting {
                            ProgressView()
                        }
                    }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                    if let outcome {
                        Text("T98: フレーム \(outcome.framesFound) / バースト \(outcome.bursts) / 欠け \(outcome.missingSymbols) シンボル")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if failed {
                        Text("書き出しできませんでした")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .onAppear {
            outcome = T98SessionExport.loadOutcome(dir)
        }
    }

    private func export() {
        guard let pack = packStore.currentPack, !exporting else { return }
        exporting = true
        failed = false
        let dir = dir
        Task.detached(priority: .userInitiated) {
            let result = T98SessionExport.exportSession(dir: dir, pack: pack)
            await MainActor.run {
                exporting = false
                if let result {
                    outcome = result
                } else {
                    failed = true
                }
            }
        }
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
