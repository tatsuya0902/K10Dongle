import SwiftUI

/// 録音データ1件の詳細画面。
/// 一覧の行をタップするとシートで開く。保存済みデータの扱いは
/// 本体と関係ないので、受信機の操作文法ではなく普通のアプリの
/// 作法（詳細画面に操作を集める）に寄せている。
/// 復号・再生、デジ簡書き出し、書き出し、削除はここに置く。
struct SessionDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let session: SessionInfo
    /// 一覧と共有する再生。一覧側で作ったものを渡し、詳細を
    /// 閉じても再生状態が壊れないようにする。
    @ObservedObject var player: AudioPlayer
    /// 録っている最中のデータは削除対象から外す。
    let canDelete: Bool
    /// 削除したときに一覧へ知らせる（読み直し用）。
    var onDeleted: () -> Void = {}

    @State private var exportRequested = false

    var body: some View {
        NavigationStack {
            List {
                Section("基本情報") {
                    LabeledContent("日時", value: session.id)
                    if !session.modeName.isEmpty {
                        LabeledContent("方式", value: session.modeName)
                    }
                    if session.recordKind == "signal" {
                        LabeledContent("種別", value: "自動録音")
                    } else if session.recordKind == "manual" {
                        LabeledContent("種別", value: "手動録音")
                    }
                    LabeledContent("サイズ", value: session.sizeText)
                }
                DecodeControls(session: session, player: player)
                T98ExportControls(session: session)
                Section {
                    Button {
                        exportRequested = true
                    } label: {
                        Label("書き出し", systemImage: "square.and.arrow.up")
                    }
                    if canDelete {
                        Button(role: .destructive) {
                            deleteSession()
                        } label: {
                            Label("削除", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("詳細")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $exportRequested) {
            ActivityViewController(
                items: SessionStore.fileURLs(for: session.id).map { $0 as Any })
        }
    }

    /// セッションをフォルダごと削除する。確認は挟まず、
    /// 選んだらその場で消す。再生中なら先に止める。
    /// 削除できたら一覧へ知らせて詳細を閉じる。
    private func deleteSession() {
        if let playing = player.playingURL,
           playing.path.hasPrefix(
               SessionStore.directoryURL(for: session.id).path) {
            player.stop()
        }
        if SessionStore.delete(sessionId: session.id) {
            onDeleted()
            dismiss()
        }
    }
}

/// セッションの復号と再生の操作。
/// 方式データに復号用の値が入っているときだけ復号ボタンを出す。
/// 復号すると decoded.wav と decoded.json がセッションに増え、
/// 書き出しにも一緒に出る。
struct DecodeControls: View {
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
        guard let pack = packStore.pack(for: .t61) else { return false }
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
                Section("復号と再生") {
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
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("復号中")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let stats {
                        Text("フレーム \(stats.frames) / ブロック \(stats.blocks) / 検査一致 \(stats.hashOK)")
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
        guard let pack = packStore.pack(for: .t61), !decoding else { return }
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
struct T98ExportControls: View {
    let session: SessionInfo
    @EnvironmentObject private var packStore: ParameterPackStore
    @State private var outcome: T98SessionExport.Outcome?
    @State private var exporting = false
    @State private var failed = false

    private var dir: URL { SessionStore.directoryURL(for: session.id) }
    private var canExport: Bool {
        guard session.hasSymbols, let pack = packStore.pack(for: .t98) else { return false }
        guard pack.t98 != nil else { return false }
        // 両方の節があるパックでは、T98 で保存したセッションの
        // 識別子（モード付き）とだけ照合する。
        return session.modeId.isEmpty || session.modeId == packStore.modeId(for: .t98)
    }

    var body: some View {
        Group {
            if canExport {
                Section("デジ簡書き出し") {
                    Button(outcome != nil ? "デジ簡再書き出し" : "デジ簡書き出し") { export() }
                        .disabled(exporting)
                    if exporting {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("書き出し中")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let outcome {
                        Text("フレーム \(outcome.framesFound) / バースト \(outcome.bursts) / 欠け \(outcome.missingSymbols) シンボル")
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
        guard let pack = packStore.pack(for: .t98), !exporting else { return }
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
