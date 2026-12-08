import SwiftUI

/// 実機フォントの字形ビットマップで文字列を描く部品。
///
/// 表示部の座標系 (320x240) のピクセル単位で組み、u は
/// 1ピクセル分の大きさ。字形のある文字列だけを描き、字形が
/// 無い場合は呼び出し側が標準フォントに落とす。
struct BitmapText: View {
    var text: String
    var kind: DeviceFont.Kind
    var font: DeviceFont
    var u: CGFloat
    var color: Color = .white

    private var widthPx: Int { font.textWidth(text, kind: kind) }
    private var heightPx: Int { font.textHeight(kind: kind) }

    var body: some View {
        Canvas { context, _ in
            var path = Path()
            var cursor = 0
            for ch in text {
                guard let entry = font.glyph(for: ch, kind: kind)
                else { continue }
                let glyph = entry.glyph
                for y in 0..<glyph.height {
                    for x in 0..<glyph.width where glyph.pixel(x: x, y: y) {
                        path.addRect(CGRect(
                            x: CGFloat(cursor + x) * u,
                            y: CGFloat(y) * u,
                            width: u, height: u))
                    }
                }
                cursor += entry.advance
            }
            context.fill(path, with: .color(color))
        }
        .frame(width: CGFloat(widthPx) * u,
               height: CGFloat(heightPx) * u)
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
