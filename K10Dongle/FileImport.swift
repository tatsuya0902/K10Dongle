import Foundation

/// ドキュメントピッカーを通らないファイル取り込みの共通処理。
///
/// 実機では、ピッカー (SwiftUI の fileImporter でも、UIKit の
/// UIDocumentPickerViewController を直接出す形でも) は開いて
/// ファイルも見えるのに、タップが選択に結びつかない症状が
/// 続いた。そのため、取り込みの主経路はピッカーに頼らない
/// 2つにする:
///
/// 1. アプリ内フォルダ経由: ファイルアプリで K10Dongle の
///    フォルダ (Documents 直下) へ入れたファイルを、セット
///    モードの一覧画面から選んで取り込む。
/// 2. 「K10Dongle で開く」経路: ファイルアプリ等で .json を
///    このアプリで開くと、開かれたファイルを取り込む
///    (受け取りは ContentView の onOpenURL)。
///
/// どちらの経路も、ファイルの中身の検証で方式データか
/// フォントデータかを振り分ける。検証と取り込みそのものは
/// ParameterPackStore / DeviceFontStore の Data 版に寄せて
/// あるので、結果はピッカー経路とも一致する。
enum FileImport {

    /// 取り込むファイルの種類 (中身の検証で決まる)。
    enum Kind {
        case pack
        case font
    }

    /// アプリ内フォルダの一覧に出すファイル1件。
    struct Entry: Equatable {
        var name: String
        var sizeText: String
    }

    /// アプリ内フォルダ (Documents) の直下。
    /// ファイルアプリの「この iPhone 内」→「K10Dongle」に
    /// 出る場所 (UIFileSharingEnabled で公開される)。
    static var documentsDirectory: URL {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// アプリ内フォルダ直下の .json ファイルの一覧 (名前順)。
    /// Packs / Fonts / 録音データ等のサブフォルダの中身は
    /// 対象にしない (控えや録音が一覧に混ざらないように)。
    static func listDocumentsFiles() -> [Entry] {
        listFiles(in: documentsDirectory)
    }

    static func listFiles(in directory: URL) -> [Entry] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return [] }
        return urls
            .filter { url in
                url.pathExtension.lowercased() == "json"
                    && ((try? url.resourceValues(
                        forKeys: [.isRegularFileKey]))?.isRegularFile
                        ?? false)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let size = (try? url.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return Entry(
                    name: url.lastPathComponent,
                    sizeText: ByteCountFormatter.string(
                        fromByteCount: Int64(size), countStyle: .file))
            }
    }

    /// データの中身から種類を判定する。方式データとフォント
    /// データは必須のキーが重ならないため、復号できる方で
    /// 一意に決まる。どちらでもなければ nil。
    static func classify(data: Data) -> Kind? {
        if (try? JSONDecoder().decode(
            ParameterPack.self, from: data)) != nil {
            return .pack
        }
        if (try? JSONDecoder().decode(
            DeviceFontData.self, from: data)) != nil {
            return .font
        }
        return nil
    }

    /// ファイルを取り込み、結果の文言 (成功・失敗とも理由を
    /// 含む) を返す。呼び出し側はそのまま通知に出す。
    static func importFile(
        at url: URL,
        packStore: ParameterPackStore,
        fontStore: DeviceFontStore
    ) -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            return importData(data, packStore: packStore,
                              fontStore: fontStore)
        } catch {
            return "ファイルを読み込めませんでした: \(error.localizedDescription)"
        }
    }

    /// データを取り込む。中身の検証で振り分け、取り込み先の
    /// 結果 (成功なら名前、失敗なら理由) をそのまま返す。
    static func importData(
        _ data: Data,
        packStore: ParameterPackStore,
        fontStore: DeviceFontStore
    ) -> String {
        switch classify(data: data) {
        case .pack:
            packStore.importPack(data: data)
            if let error = packStore.lastError { return error }
            if let pack = packStore.lastImportedPack {
                return "方式データを読み込みました: \(pack.displayName)"
            }
            return "方式データを読み込めませんでした"
        case .font:
            fontStore.importFont(data: data)
            if let error = fontStore.lastError { return error }
            if let name = fontStore.fontName {
                return "フォントデータを読み込みました: \(name)"
            }
            return "フォントデータを読み込めませんでした"
        case nil:
            return "方式データでもフォントデータでもないファイルです"
        }
    }
}
