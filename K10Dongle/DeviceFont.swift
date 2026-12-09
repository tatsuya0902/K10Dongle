import Foundation

/// DJ-X100 実機フォントのデータファイルと、その読み込み。
///
/// 字形データはファームウェア由来のため、アプリのビルドや
/// リポジトリには入れず、方式データと同じく外付けの JSON
/// ファイルとして実行時に読み込む。アプリ側は「フォント
/// データがあれば実機フォントで描き、無ければ標準フォントで
/// 描く」という切り替えだけを持つ。
///
/// ファイル形式 (formatVersion 1):
/// - label: 見出し用フォント (セル 10x16、送り 12)
/// - huge: 周波数の大数字 (セル 25x48、送り 30)
/// - small: 周波数の小数字 (セル 13x23、送り 17)
/// - japanese: 日本語フォント (高さ 16、字ごとに幅と送りを持つ)
/// 字形の rows は表示向きの行データで、16進文字列
/// (MSB が左端ピクセル) で持つ。
struct DeviceFontData: Codable, Equatable {
    var formatVersion: Int
    /// 画面に出す名前 (例: "DJ-X100")
    var name: String
    var label: GlyphSetData
    var huge: GlyphSetData
    var small: GlyphSetData
    var japanese: JapaneseGlyphSetData?

    struct GlyphSetData: Codable, Equatable {
        var cellWidth: Int
        var cellHeight: Int
        var defaultAdvance: Int
        /// 送りが既定と違う文字 (例: ラベル用フォントの '.')
        var advanceOverrides: [String: Int]?
        var glyphs: [String: GlyphData]
    }

    struct GlyphData: Codable, Equatable {
        /// 字形ビットマップの幅 (ピクセル)
        var w: Int
        /// 行ごとの16進文字列 (MSB が左端ピクセル)
        var rows: [String]
    }

    struct JapaneseGlyphSetData: Codable, Equatable {
        var cellHeight: Int
        var glyphs: [String: JapaneseGlyphData]
    }

    struct JapaneseGlyphData: Codable, Equatable {
        var w: Int
        var advance: Int
        var rows: [String]
    }
}

/// 復号済みの字形ビットマップ。rows は行ごとのビット列で、
/// ビット (width-1-x) がピクセル x に対応する。
struct BitmapGlyph: Equatable {
    var width: Int
    var height: Int
    var rows: [UInt32]

    func pixel(x: Int, y: Int) -> Bool {
        guard y >= 0, y < height, x >= 0, x < width else { return false }
        return (rows[y] >> UInt32(width - 1 - x)) & 1 == 1
    }
}

/// 1つのフォントセット (ラベル用、大数字、小数字) の実行時表現。
struct DeviceFontSet {
    var cellWidth: Int
    var cellHeight: Int
    var defaultAdvance: Int
    private var advanceOverrides: [Character: Int]
    private var glyphs: [Character: BitmapGlyph]

    init(_ data: DeviceFontData.GlyphSetData) {
        cellWidth = data.cellWidth
        cellHeight = data.cellHeight
        defaultAdvance = data.defaultAdvance
        advanceOverrides = [:]
        for (key, value) in data.advanceOverrides ?? [:] {
            if let ch = key.first, key.count == 1 {
                advanceOverrides[ch] = value
            }
        }
        glyphs = [:]
        for (key, glyph) in data.glyphs {
            guard key.count == 1, let ch = key.first else { continue }
            glyphs[ch] = Self.decode(glyph)
        }
    }

    static func decode(_ glyph: DeviceFontData.GlyphData) -> BitmapGlyph {
        var rows: [UInt32] = []
        for hex in glyph.rows {
            rows.append(UInt32(hex, radix: 16) ?? 0)
        }
        return BitmapGlyph(width: glyph.w, height: glyph.rows.count,
                           rows: rows)
    }

    func glyph(for ch: Character) -> BitmapGlyph? { glyphs[ch] }

    func advance(for ch: Character) -> Int {
        advanceOverrides[ch] ?? defaultAdvance
    }

    /// その文字の字形があるか。
    func hasGlyph(for ch: Character) -> Bool { glyphs[ch] != nil }

    /// 文字列の全文字に字形があるか。
    func canRender(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { glyphs[$0] != nil }
    }

    /// 送りの合計 (末尾の字の後ろの空白を含む)。
    func advanceSum(_ text: String) -> Int {
        text.reduce(0) { $0 + advance(for: $1) }
    }

    /// 表示幅。末尾の字については、送りではなく字形の幅まで。
    func textWidth(_ text: String) -> Int {
        guard let last = text.last, let glyph = glyphs[last] else { return 0 }
        return advanceSum(text) - advance(for: last) + glyph.width
    }
}

/// 日本語フォントの実行時表現。字ごとに幅と送りが違う。
struct JapaneseFontSet {
    var cellHeight: Int
    private var glyphs: [Character: (glyph: BitmapGlyph, advance: Int)]

    init(_ data: DeviceFontData.JapaneseGlyphSetData) {
        cellHeight = data.cellHeight
        glyphs = [:]
        for (key, glyph) in data.glyphs {
            guard key.count == 1, let ch = key.first else { continue }
            let bitmap = BitmapGlyph(
                width: glyph.w, height: glyph.rows.count,
                rows: glyph.rows.map { UInt32($0, radix: 16) ?? 0 })
            glyphs[ch] = (bitmap, glyph.advance)
        }
    }

    func glyph(for ch: Character) -> BitmapGlyph? { glyphs[ch]?.glyph }
    func advance(for ch: Character) -> Int? { glyphs[ch]?.advance }
    func hasGlyph(for ch: Character) -> Bool { glyphs[ch] != nil }
}

/// 読み込んだフォントデータ一式と、描画に使う取り出し口。
struct DeviceFont {
    var name: String
    var label: DeviceFontSet
    var huge: DeviceFontSet
    var small: DeviceFontSet
    var japanese: JapaneseFontSet?

    init(_ data: DeviceFontData) {
        name = data.name
        label = DeviceFontSet(data.label)
        huge = DeviceFontSet(data.huge)
        small = DeviceFontSet(data.small)
        japanese = data.japanese.map { JapaneseFontSet($0) }
    }

    /// 描画の種類。
    enum Kind {
        /// 見出し用フォントだけ
        case label
        /// 周波数の大数字
        case huge
        /// 周波数の小数字
        case small
        /// メニュー用。日本語フォントに字形があればそれで描く
        /// (ASCII と半角カナの1バイト文字も日本語フォント側に
        /// 含まれる)。無い ASCII は見出し用フォントで補う。
        /// 高さは2つのフォントのうち大きい方 (textHeight)。
        case menu
    }

    func set(for kind: Kind) -> DeviceFontSet? {
        switch kind {
        case .label: return label
        case .huge: return huge
        case .small: return small
        case .menu: return nil
        }
    }

    /// その文字をその種類で描けるかと、字形と送り。
    func glyph(for ch: Character, kind: Kind)
        -> (glyph: BitmapGlyph, advance: Int)? {
        switch kind {
        case .label, .huge, .small:
            guard let set = set(for: kind),
                  let glyph = set.glyph(for: ch) else { return nil }
            return (glyph, set.advance(for: ch))
        case .menu:
            if let jp = japanese, let glyph = jp.glyph(for: ch),
               let advance = jp.advance(for: ch) {
                return (glyph, advance)
            }
            if ch.isASCII, let glyph = label.glyph(for: ch) {
                return (glyph, label.advance(for: ch))
            }
            return nil
        }
    }

    /// 文字列の全文字をその種類で描けるか。
    func canRender(_ text: String, kind: Kind) -> Bool {
        !text.isEmpty && text.allSatisfy { glyph(for: $0, kind: kind) != nil }
    }

    /// 文字列の表示幅 (ピクセル)。末尾の字は字形の幅まで。
    func textWidth(_ text: String, kind: Kind) -> Int {
        var total = 0
        var lastAdvance = 0
        var lastWidth = 0
        for ch in text {
            guard let entry = glyph(for: ch, kind: kind) else { return 0 }
            total += entry.advance
            lastAdvance = entry.advance
            lastWidth = entry.glyph.width
        }
        return total - lastAdvance + lastWidth
    }

    /// 文字列の高さ (ピクセル)。
    /// メニュー用は、日本語フォントと見出し用フォントの
    /// どちらで描く文字も欠けないよう、2つのセルのうち
    /// 大きい方を返す。見出し用フォントの高さだけを見ると、
    /// 日本語フォント側のセルが高いデータで字形の上下が
    /// 描画枠からはみ出して切れる。
    func textHeight(kind: Kind) -> Int {
        switch kind {
        case .label: return label.cellHeight
        case .huge: return huge.cellHeight
        case .small: return small.cellHeight
        case .menu:
            return max(label.cellHeight, japanese?.cellHeight ?? 0)
        }
    }

    /// その文字をその種類で描けるか。
    func hasGlyph(for ch: Character, kind: Kind) -> Bool {
        glyph(for: ch, kind: kind) != nil
    }

    /// 字形が無い文字に使う送り (ピクセル)。幅の測定と、
    /// 字形が無い文字を標準フォントで出すときの場所取りに使う。
    func missingAdvance(kind: Kind) -> Int {
        glyph(for: "?", kind: kind)?.advance ?? 12
    }

    /// 表示幅 (ピクセル)。textWidth と違い、字形が無い文字が
    /// あっても 0 にせず、その文字は missingAdvance で数える。
    /// 描画側 (字形が無い文字だけ標準フォントで出す) の
    /// 場所取りと一致する。
    func displayWidth(_ text: String, kind: Kind) -> Int {
        var total = 0
        var lastAdvance = 0
        var lastWidth = 0
        for ch in text {
            if let entry = glyph(for: ch, kind: kind) {
                total += entry.advance
                lastAdvance = entry.advance
                lastWidth = entry.glyph.width
            } else {
                let adv = missingAdvance(kind: kind)
                total += adv
                lastAdvance = adv
                lastWidth = adv
            }
        }
        return total - lastAdvance + lastWidth
    }

    /// 幅に収まる形に詰めた文字列。収まらない場合は、実機
    /// フォントの幅で測って末尾から切り、「…」を付ける
    /// (その種類で「…」の字形が無い場合は付けずに切る)。
    /// 標準フォントに落とす代わりに使う。現在は、縮小
    /// (fitScale) の下限でも収まらない場合の最後の手段で、
    /// 通常の収め方は縮小が担う。
    func fittedText(_ text: String, kind: Kind, maxWidthPx: Int) -> String {
        if displayWidth(text, kind: kind) <= maxWidthPx { return text }
        let ellipsis = hasGlyph(for: "…", kind: kind) ? "…" : ""
        var prefix = text
        while !prefix.isEmpty,
              displayWidth(prefix + ellipsis, kind: kind) > maxWidthPx {
            prefix.removeLast()
        }
        return prefix + ellipsis
    }

    /// 全文を幅に収めるための縮小率の下限。これより小さく
    /// すると字形が読めなくなるため、下限でも収まらない
    /// 文字列は従来の詰め方 (fittedText) に落とす。
    static let minFitScale = 0.4

    /// 全文を幅に収めるための縮小率。表示幅が上限以下なら
    /// 1 (等倍)。上限を超える場合は、末尾を切らずに全文が
    /// ちょうど収まる率を返す。その率が下限 (minFitScale)
    /// を下回る場合は nil を返し、呼び出し側は従来の
    /// 詰め方 (fittedText) に落とす。幅の測定は
    /// displayWidth と同じで、描画側の場所取りと一致する。
    func fitScale(_ text: String, kind: Kind,
                  maxWidthPx: Int) -> Double? {
        let width = displayWidth(text, kind: kind)
        if width <= maxWidthPx { return 1 }
        let scale = Double(maxWidthPx) / Double(width)
        return scale >= Self.minFitScale ? scale : nil
    }

    /// 見やすさのための線の広げ量 (字形ピクセル単位、矩形の
    /// 片側分)。字形データ自体は変えず、描画側 (BitmapText)
    /// で各ピクセルの矩形をこの量だけ広げて描くための値。
    /// 実機フォントは上部が点描状に疎らな字が多く、等倍でも
    /// 細く見えるため、等倍で 0.25 とし、縮小 (fitScale) が
    /// 掛かるほど大きくする。上限は 0.45 で、字形ピクセル
    /// 1つ分の隙間が埋まり切らない範囲に収める。送り幅や
    /// 枠の大きさはこの値では変えない。
    static func boldExpansion(scale: Double) -> Double {
        let s = min(max(scale, 0.1), 1.0)
        return min(0.45, 0.25 / s)
    }

    /// 斜めの橋渡し埋め。文字列のビットマップ (行優先の
    /// [Bool]、幅 width、高さ height) について、空き
    /// ピクセルのうち、上下左右の直角に隣り合う2つ
    /// (北と東、東と南、南と西、西と北) が立っている
    /// ものを埋めて返す。
    ///
    /// 実機フォントの斜めの線は、角でしか接しない画素の
    /// 階段でできている。そのまま拡大すると点線に見え、
    /// 矩形の広げ (boldExpansion) だけでは点と点が
    /// つながらない。橋渡しのピクセルを埋めると、斜めに
    /// 隣り合う画素同士が辺でつながり、線として読める。
    /// 判定は元のビットマップだけを見て1回で行う。
    /// 埋めたピクセルを元に繰り返すと際限なく広がり、
    /// 字の内部の空きまで潰れるため、繰り返さない。
    /// 上下や左右が向かい合う直線の並びには効かない
    /// ので、口や日の内側のような空きは残る。送り幅や
    /// 枠の大きさは変えない。
    static func bridgeFilled(_ cells: [Bool], width: Int,
                             height: Int) -> [Bool] {
        guard width > 0, height > 0,
              cells.count == width * height else { return cells }
        func at(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && x < width && y >= 0 && y < height
                && cells[y * width + x]
        }
        var out = cells
        for y in 0..<height {
            for x in 0..<width where !cells[y * width + x] {
                let n = at(x, y - 1), s = at(x, y + 1)
                let w = at(x - 1, y), e = at(x + 1, y)
                if (n && e) || (e && s) || (s && w) || (w && n) {
                    out[y * width + x] = true
                }
            }
        }
        return out
    }
}

/// フォントデータの保持と、ファイル取り込みを担う。
/// 方式データ (ParameterPackStore) と同じ作りで、読み込んだ
/// ファイルの控えを Documents/Fonts に残し、起動時に復元する。
final class DeviceFontStore: ObservableObject {
    @Published private(set) var font: DeviceFont?
    @Published private(set) var lastError: String?

    /// 画面表示用の名前 (未読込なら nil)。
    var fontName: String? { font?.name }

    static var fontsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Fonts", isDirectory: true)
    }

    /// ファイル取り込みで選ばれた JSON を読み込む。
    func importFont(from url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            importFont(data: data)
        } catch {
            lastError = "フォントデータを読み込めませんでした: \(error.localizedDescription)"
        }
    }

    /// JSON データから取り込む。中身の検証はここで行うので、
    /// 取り込み経路（ファイル選択、アプリ内フォルダ、「開く」）は
    /// どれでも同じ結果になる。
    func importFont(data: Data) {
        do {
            let decoded = try JSONDecoder().decode(DeviceFontData.self, from: data)
            guard decoded.formatVersion == 1 else {
                lastError = "未対応のフォントデータ形式です（バージョン: \(decoded.formatVersion)）"
                return
            }
            try FileManager.default.createDirectory(
                at: Self.fontsDirectory, withIntermediateDirectories: true)
            let dest = Self.fontsDirectory.appendingPathComponent("djx100-font.json")
            try data.write(to: dest, options: .atomic)
            font = DeviceFont(decoded)
            lastError = nil
        } catch {
            lastError = "フォントデータを読み込めませんでした: \(error.localizedDescription)"
        }
    }

    /// 起動時に、前回読み込んだフォントデータがあれば復元する。
    func restoreLastFont() {
        guard font == nil,
              let files = try? FileManager.default.contentsOfDirectory(
                at: Self.fontsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]),
              let latest = files
                .filter({ $0.pathExtension == "json" })
                .sorted(by: {
                    ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
                        > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
                }).first,
              let data = try? Data(contentsOf: latest),
              let decoded = try? JSONDecoder().decode(DeviceFontData.self, from: data)
        else { return }
        font = DeviceFont(decoded)
    }
}
