import Foundation

/// 方式パラメータパック（JSON）。
///
/// 方式ごとの値はアプリのビルドには入れず、このパックで外から読み込む。
/// アプリ側は読み込んだ値を表示と、後段の制御に使うだけ。
/// 同梱のサンプルパックはダミー値のみで、実在の方式の値は入れていない。
struct ParameterPack: Codable, Equatable {
    /// パック形式のバージョン
    var packFormatVersion: Int
    /// 方式の識別子（ファイル名や表示の振り分けに使う）
    var modeId: String
    /// 画面に出す方式名
    var displayName: String
    /// 同期語パターン（シンボル値の並び。意味づけは方式側の定義に従う）
    var syncPattern: [Int]
    /// 取り込みレート（Hz）
    var captureRateHz: Int
    /// チャンネル幅（Hz）
    var channelWidthHz: Int
    /// シンボルレート（Hz）
    var symbolRateHz: Int
    /// 備考（サンプルパックではダミーであることを明記する）
    var note: String?
}

/// 読み込んだパックの保持と、ファイル取り込みを担う。
final class ParameterPackStore: ObservableObject {
    @Published private(set) var currentPack: ParameterPack?
    @Published private(set) var lastError: String?

    static var packsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Packs", isDirectory: true)
    }

    /// ファイル取り込みで選ばれた JSON を読み込み、Packs フォルダへ控えを残す。
    func importPack(from url: URL) {
        do {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            let pack = try JSONDecoder().decode(ParameterPack.self, from: data)
            guard pack.packFormatVersion == 1 else {
                lastError = "未対応の方式データ形式です（バージョン: \(pack.packFormatVersion)）"
                return
            }
            try FileManager.default.createDirectory(
                at: Self.packsDirectory, withIntermediateDirectories: true)
            let dest = Self.packsDirectory.appendingPathComponent("\(pack.modeId).json")
            try data.write(to: dest, options: .atomic)
            currentPack = pack
            lastError = nil
        } catch {
            lastError = "方式データを読み込めませんでした: \(error.localizedDescription)"
        }
    }

    /// 起動時に、前回読み込んだパックがあれば復元する。
    func restoreLastPack() {
        guard currentPack == nil,
              let files = try? FileManager.default.contentsOfDirectory(
                at: Self.packsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]),
              let latest = files
                .filter({ $0.pathExtension == "json" })
                .sorted(by: {
                    ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
                        > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
                }).first,
              let data = try? Data(contentsOf: latest),
              let pack = try? JSONDecoder().decode(ParameterPack.self, from: data)
        else { return }
        currentPack = pack
    }
}
