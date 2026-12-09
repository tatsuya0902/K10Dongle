import SwiftUI

/// 実機フォントの字形ビットマップで文字列を描く部品。
///
/// 表示部の座標系 (320x240) のピクセル単位で組み、u は
/// 1ピクセル分の大きさ。字形のある文字列だけを描き、字形が
/// 無い場合は呼び出し側が標準フォントに落とす。
///
/// 日本語フォントと見出し用フォントでは、描く前に文字列
/// 全体のビットマップを組み立て、斜めの橋渡し埋め
/// (DeviceFont.bridgeFilled) を掛けてから、各ピクセルの
/// 矩形を少し広げて描く。斜めの線は角でしか接しない画素
/// の階段でできていて、矩形の広げだけでは点と点が
/// つながらず点線に見えるため、先にビットマップの段階で
/// 点をつないでおく。
struct BitmapText: View {
    var text: String
    var kind: DeviceFont.Kind
    var font: DeviceFont
    var u: CGFloat
    var color: Color = .white
    /// 呼び出し側が全文を幅に収めるために掛けた縮小率
    /// (fitScale)。u には既に反映済みで、ここでは線の
    /// 広げ量を決めるためだけに使う。
    var scale: CGFloat = 1

    @Environment(\.displayScale) private var displayScale

    /// 線の広げ量 (字形ピクセル単位、矩形の片側分)。
    /// 日本語フォントと見出し用フォントが対象で、周波数の
    /// 大数字・小数字はもともと太いので広げない。広げた
    /// 矩形は文字列の枠 (幅 widthPx、高さ heightPx) の
    /// 内側で止めるため、隣の文字や行へはみ出さない。
    private var bold: CGFloat {
        switch kind {
        case .menu, .label:
            return CGFloat(DeviceFont.boldExpansion(scale: Double(scale)))
        case .huge, .small:
            return 0
        }
    }

    private var widthPx: Int { font.textWidth(text, kind: kind) }
    /// 描画枠の高さ。種類の高さと、文字列に含まれる字形の
    /// 高さのうち大きい方を取り、字形が枠からはみ出して
    /// 上下が切れることがないようにする。
    private var heightPx: Int {
        max(font.textHeight(kind: kind),
            text.map { font.glyph(for: $0, kind: kind)?.glyph.height ?? 0 }
                .max() ?? 0)
    }

    /// 文字列全体のビットマップ (行優先、幅 widthPx、
    /// 高さ heightPx)。字形を送りの位置に並べて組み立て、
    /// 日本語フォントと見出し用フォントでは斜めの橋渡し
    /// 埋めを掛ける。周波数の大数字・小数字はもともと
    /// 太く、斜めの階段もないので掛けない。
    private var cells: [Bool] {
        var grid = [Bool](repeating: false,
                          count: widthPx * heightPx)
        var cursor = 0
        for ch in text {
            guard let entry = font.glyph(for: ch, kind: kind)
            else { continue }
            let glyph = entry.glyph
            for y in 0..<glyph.height where y < heightPx {
                for x in 0..<glyph.width
                        where glyph.pixel(x: x, y: y) {
                    let gx = cursor + x
                    if gx < widthPx {
                        grid[y * widthPx + gx] = true
                    }
                }
            }
            cursor += entry.advance
        }
        switch kind {
        case .menu, .label:
            return DeviceFont.bridgeFilled(grid, width: widthPx,
                                           height: heightPx)
        case .huge, .small:
            return grid
        }
    }

    var body: some View {
        Canvas { context, _ in
            // 字形ピクセルの矩形の縁は、端末ピクセルに吸着
            // させてから描く。1単位は端末ピクセルの整数倍
            // ではない (表示部の幅 347pt・@2x では約2.17px)
            // ため、そのまま描くと各行の縁が端末ピクセルの
            // 途中に来て、行ごとの不透明度がばらつく。特に
            // 縮小表示 (fitScale 0.6 では1行が約1.3px) では
            // 最上行のピークが 0.84 まで落ちることを再現で
            // 確認した (~/workspace/k10-dongle-verify/
            // font-top-clip/)。縁をそろえると、各行が端末
            // ピクセルを過不足なく埋め、どの行も不透明度が
            // 最大まで出る。隣り合う矩形は縁の値を共有する
            // ため、吸着しても隙間はできない。
            let scale = displayScale
            func snap(_ v: CGFloat) -> CGFloat {
                (v * scale).rounded() / scale
            }
            let grid = cells
            var path = Path()
            for y in 0..<heightPx {
                // 線を見やすくするため、ピクセルの矩形を
                // bold の分だけ広げる。広げる範囲は文字列
                // の枠の内側までで止める (上下左右とも)。
                let top = max(0, CGFloat(y) - bold)
                let bottom = min(CGFloat(heightPx),
                                 CGFloat(y + 1) + bold)
                let y0 = snap(top * u)
                let y1 = snap(bottom * u)
                for x in 0..<widthPx
                        where grid[y * widthPx + x] {
                    let left = max(0, CGFloat(x) - bold)
                    let right = min(CGFloat(widthPx),
                                    CGFloat(x + 1) + bold)
                    let x0 = snap(left * u)
                    let x1 = snap(right * u)
                    path.addRect(CGRect(
                        x: x0, y: y0,
                        width: x1 - x0, height: y1 - y0))
                }
            }
            context.fill(path, with: .color(color))
        }
        .frame(width: CGFloat(widthPx) * u,
               height: CGFloat(heightPx) * u)
    }
}

/// 実機フォントで文字列を描く部品。字形のある文字は
/// ビットマップで描き、字形が無い文字だけを標準フォントで
/// 描く。字形が無い文字の場所取りは DeviceFont.displayWidth
/// と同じ missingAdvance の幅で、幅の測定と描画がずれない。
/// scale は全文を幅に収めるための縮小率 (1 が等倍) で、
/// ビットマップの描画単位と、字形が無い文字の場所取りと
/// 大きさの両方に効かせる。
struct MixedBitmapText: View {
    var text: String
    var kind: DeviceFont.Kind
    var font: DeviceFont
    var u: CGFloat
    var color: Color = .white
    /// 字形が無い文字を描く標準フォント。
    var fallbackFont: Font
    /// 全文を幅に収めるための縮小率。
    var scale: CGFloat = 1

    private struct Segment {
        var text: String
        var isBitmap: Bool
    }

    private var segments: [Segment] {
        var result: [Segment] = []
        for ch in text {
            let bitmap = font.hasGlyph(for: ch, kind: kind)
            if let last = result.last, last.isBitmap == bitmap {
                result[result.count - 1].text.append(ch)
            } else {
                result.append(Segment(text: String(ch), isBitmap: bitmap))
            }
        }
        return result
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                if segment.isBitmap {
                    BitmapText(text: segment.text, kind: kind,
                               font: font, u: u * scale, color: color,
                               scale: scale)
                } else {
                    // 標準フォントの文字は、等倍の大きさで置いて
                    // から scaleEffect で縮小し、外側の枠を
                    // 縮小後の大きさにして、場所取りがビット
                    // マップ側の縮小とそろうようにする。
                    let slotW = CGFloat(segment.text.count
                        * font.missingAdvance(kind: kind)) * u
                    let slotH = CGFloat(font.textHeight(kind: kind)) * u
                    Text(segment.text)
                        .font(fallbackFont)
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .frame(width: slotW, height: slotH)
                        .scaleEffect(scale)
                        .frame(width: slotW * scale,
                               height: slotH * scale)
                }
            }
        }
    }
}

/// 周波数表示全体を実機フォントで描く部品。
///
/// 配置は実画面の実測に基づく。大数字 (整数部 + 小数点 +
/// 小数部上位) の後ろに、送りの合計だけ進んだ位置へ小数字、
/// さらに小数字の送りの合計 + 3 へ MHz を置く。小数字と
/// MHz の縦位置は、インクの下端が大数字のインク下端に
/// そろう位置 (大数字の帯の上端から 小数字は行22、MHz は
/// 行30)。全体の高さは大数字のセル 48。
struct FrequencyBitmap: View {
    var integer: String
    var fractionHigh: String
    var fractionLow: String
    var font: DeviceFont
    var u: CGFloat
    var color: Color = .white

    private var bigText: String { integer + "." + fractionHigh }
    private var hugeTotal: Int { font.huge.advanceSum(bigText) }
    private var smallTotal: Int { font.small.advanceSum(fractionLow) }
    private var widthPx: Int {
        hugeTotal + smallTotal + 3 + font.label.textWidth("MHz")
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            BitmapText(text: bigText, kind: .huge, font: font,
                       u: u, color: color)
            BitmapText(text: fractionLow, kind: .small, font: font,
                       u: u, color: color)
                .offset(x: CGFloat(hugeTotal) * u, y: 22 * u)
            BitmapText(text: "MHz", kind: .label, font: font,
                       u: u, color: color)
                .offset(x: CGFloat(hugeTotal + smallTotal + 3) * u,
                        y: 30 * u)
        }
        .frame(width: CGFloat(widthPx) * u, height: 48 * u,
               alignment: .topLeading)
    }
}
