import Foundation
import CoreGraphics
import CoreText
import ImageIO

/// Renders a lightweight picture preview of a chart. DOCX files store the native
/// chart in an `mc:Choice` and this picture in an `mc:Fallback`, so Word/WPS keep
/// full chart editing while macOS Quick Look can still display the chart.
enum ChartPreviewRenderer {
    private static let palette: [(CGFloat, CGFloat, CGFloat)] = [
        (0.267, 0.447, 0.769),
        (0.929, 0.490, 0.192),
        (0.647, 0.647, 0.647),
        (1.000, 0.753, 0.000),
        (0.357, 0.612, 0.835),
        (0.439, 0.678, 0.278)
    ]

    static func makePNG(spec: ChartSpec, widthPt: Double, heightPt: Double) -> Data? {
        let width = max(80.0, widthPt)
        let height = max(60.0, heightPt)
        let scale = 2.0
        let pixelWidth = Int((width * scale).rounded())
        let pixelHeight = Int((height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0,
              let context = CGContext(data: nil,
                                      width: pixelWidth,
                                      height: pixelHeight,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let type = ChartSupport.normalizedType(spec.type)
        let titleFont = CTFontCreateWithName("PingFangSC-Semibold" as CFString, 12, nil)
        let labelFont = CTFontCreateWithName("PingFangSC-Regular" as CFString, 8, nil)
        let dark = CGColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1)
        let lightGray = CGColor(red: 0.86, green: 0.86, blue: 0.86, alpha: 1)

        func text(_ string: String, font: CTFont, color: CGColor, x: CGFloat, baseline: CGFloat, align: String = "left") {
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            var originX = x
            if align == "center" { originX -= lineWidth / 2 }
            if align == "right" { originX -= lineWidth }
            context.textPosition = CGPoint(x: originX, y: baseline)
            CTLineDraw(line, context)
        }

        var topInset: CGFloat = 14
        if let title = spec.title, !title.isEmpty {
            text(title, font: titleFont, color: dark, x: CGFloat(width / 2), baseline: CGFloat(height) - 18, align: "center")
            topInset = 30
        }
        let showLegend = spec.series.count > 1 || type == "pie" || type == "doughnut"
        if showLegend {
            var legendX: CGFloat = 46
            let legendBaseline = CGFloat(height) - 29
            for (index, series) in spec.series.enumerated() {
                let color = colorFor(index)
                context.setFillColor(color)
                context.fill(CGRect(x: legendX, y: legendBaseline - 1, width: 7, height: 7))
                text(series.name, font: labelFont, color: dark, x: legendX + 10, baseline: legendBaseline)
                let estimated = CGFloat(series.name.count) * 5.2 + 18
                legendX += min(estimated, 110)
            }
            topInset = 40
        }

        let leftMargin: CGFloat = 42
        let rightMargin: CGFloat = 16
        let bottomMargin: CGFloat = 30
        let plot = CGRect(x: leftMargin,
                          y: bottomMargin,
                          width: max(10, CGFloat(width) - leftMargin - rightMargin),
                          height: max(10, CGFloat(height) - bottomMargin - topInset))

        if type == "pie" || type == "doughnut" {
            drawPie(context: context, spec: spec, plot: plot, doughnut: type == "doughnut", colorFor: colorFor)
            return encodePNG(context)
        }

        // Value range
        let allValues = spec.series.flatMap(\.values)
        var maxValue = allValues.max() ?? 1
        var minValue = allValues.min() ?? 0
        if maxValue == minValue {
            maxValue += 1
            minValue -= minValue > 0 ? 0 : 1
        }
        minValue = min(0, minValue)
        maxValue = max(0, maxValue)
        if maxValue == minValue { maxValue = minValue + 1 }
        let range = maxValue - minValue

        func yPos(_ value: Double, in rect: CGRect) -> CGFloat {
            let ratio = CGFloat((value - minValue) / range)
            return rect.minY + ratio * rect.height
        }

        // Grid lines and value labels
        for tick in 0...4 {
            let value = minValue + range * Double(tick) / 4.0
            let y = yPos(value, in: plot)
            context.setStrokeColor(lightGray)
            context.setLineWidth(tick == 0 ? 1.0 : 0.5)
            context.move(to: CGPoint(x: plot.minX, y: y))
            context.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.strokePath()
            let label = formatNumber(value)
            text(label, font: labelFont, color: dark, x: plot.minX - 5, baseline: y - 3, align: "right")
        }

        let categoryCount = max(1, spec.categories.count, spec.series.map { $0.values.count }.max() ?? 0)
        let slotWidth = plot.width / CGFloat(categoryCount)

        // Category labels
        let stride = max(1, Int(ceil(CGFloat(categoryCount) / 10.0)))
        for index in 0..<categoryCount {
            guard index % stride == 0 else { continue }
            let label = index < spec.categories.count ? spec.categories[index] : "\(index + 1)"
            let truncated = label.count > 6 ? String(label.prefix(6)) + "…" : label
            text(truncated, font: labelFont, color: dark, x: plot.minX + slotWidth * (CGFloat(index) + 0.5), baseline: plot.minY - 13, align: "center")
        }

        switch type {
        case "bar":
            let slotHeight = plot.height / CGFloat(categoryCount)
            let groupWidth = slotHeight * 0.7
            let barHeight = groupWidth / CGFloat(max(1, spec.series.count))
            let zeroX = xPos(0, minValue: minValue, range: range, plot: plot)
            for (sIndex, series) in spec.series.enumerated() {
                let color = colorFor(sIndex)
                context.setFillColor(color)
                for (cIndex, value) in series.values.enumerated() where cIndex < categoryCount {
                    let x0 = xPos(0, minValue: minValue, range: range, plot: plot)
                    let x1 = xPos(value, minValue: minValue, range: range, plot: plot)
                    let y = plot.minY + slotHeight * CGFloat(cIndex) + (slotHeight - groupWidth) / 2 + CGFloat(sIndex) * barHeight
                    let rect = CGRect(x: min(x0, x1), y: y, width: max(1, abs(x1 - x0)), height: max(1, barHeight - 1))
                    context.fill(rect)
                }
            }
            _ = zeroX
            context.setStrokeColor(dark)
            context.setLineWidth(0.8)
            context.move(to: CGPoint(x: zeroX, y: plot.minY))
            context.addLine(to: CGPoint(x: zeroX, y: plot.maxY))
            context.strokePath()
        case "line", "area", "scatter":
            for (sIndex, series) in spec.series.enumerated() {
                let color = colorFor(sIndex)
                let count = series.values.count
                guard count > 0 else { continue }
                var points: [CGPoint] = []
                for i in 0..<count {
                    let denominator = max(1, categoryCount - 1)
                    let x = plot.minX + slotWidth * (CGFloat(i) / CGFloat(denominator)) * CGFloat(max(1, categoryCount - 1)) + slotWidth * 0.5
                    points.append(CGPoint(x: min(plot.maxX, x), y: yPos(series.values[i], in: plot)))
                }
                if type == "area", points.count >= 2 {
                    let path = CGMutablePath()
                    path.move(to: CGPoint(x: points[0].x, y: plot.minY))
                    for point in points { path.addLine(to: point) }
                    path.addLine(to: CGPoint(x: points[points.count - 1].x, y: plot.minY))
                    path.closeSubpath()
                    context.addPath(path)
                    context.setFillColor(CGColor(red: color.components?[0] ?? 0.267, green: color.components?[1] ?? 0.447, blue: color.components?[2] ?? 0.769, alpha: 0.28))
                    context.fillPath()
                }
                if points.count >= 2 {
                    context.setStrokeColor(color)
                    context.setLineWidth(1.6)
                    context.move(to: points[0])
                    for point in points.dropFirst() { context.addLine(to: point) }
                    context.strokePath()
                }
                for point in points {
                    context.setFillColor(color)
                    context.fillEllipse(in: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4))
                }
            }
            context.setStrokeColor(dark)
            context.setLineWidth(0.8)
            context.move(to: CGPoint(x: plot.minX, y: plot.minY))
            context.addLine(to: CGPoint(x: plot.maxX, y: plot.minY))
            context.strokePath()
        default:
            // column / clustered
            let groupWidth = slotWidth * 0.7
            let barWidth = groupWidth / CGFloat(max(1, spec.series.count))
            for (sIndex, series) in spec.series.enumerated() {
                let color = colorFor(sIndex)
                context.setFillColor(color)
                for (cIndex, value) in series.values.enumerated() where cIndex < categoryCount {
                    let zeroY = yPos(0, in: plot)
                    let valueY = yPos(value, in: plot)
                    let x = plot.minX + slotWidth * CGFloat(cIndex) + (slotWidth - groupWidth) / 2 + CGFloat(sIndex) * barWidth
                    let rect = CGRect(x: x, y: min(zeroY, valueY), width: max(1, barWidth - 0.8), height: max(1, abs(valueY - zeroY)))
                    context.fill(rect)
                }
            }
            context.setStrokeColor(dark)
            context.setLineWidth(0.8)
            context.move(to: CGPoint(x: plot.minX, y: plot.minY))
            context.addLine(to: CGPoint(x: plot.maxX, y: plot.minY))
            context.strokePath()
        }

        return encodePNG(context)
    }

    private static func xPos(_ value: Double, minValue: Double, range: Double, plot: CGRect) -> CGFloat {
        plot.minX + CGFloat((value - minValue) / range) * plot.width
    }

    private static func drawPie(context: CGContext, spec: ChartSpec, plot: CGRect, doughnut: Bool, colorFor: (Int) -> CGColor) {
        let values = spec.series.first?.values ?? []
        let total = values.reduce(0) { $0 + max(0, $1) }
        guard total > 0 else { return }
        let radius = min(plot.width, plot.height) / 2 * 0.92
        let center = CGPoint(x: plot.midX, y: plot.midY)
        var start = CGFloat.pi / 2
        for (index, value) in values.enumerated() {
            let sweep = CGFloat(max(0, value) / total) * CGFloat.pi * 2
            let end = start - sweep
            context.move(to: center)
            context.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
            context.closePath()
            context.setFillColor(colorFor(index))
            context.fillPath()
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.setLineWidth(1)
            context.strokePath()
            start = end
        }
        if doughnut {
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fillEllipse(in: CGRect(x: center.x - radius * 0.55, y: center.y - radius * 0.55, width: radius * 1.1, height: radius * 1.1))
        }
    }

    private static func colorFor(_ index: Int) -> CGColor {
        let color = palette[index % palette.count]
        return CGColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
    }

    private static func formatNumber(_ value: Double) -> String {
        if abs(value - value.rounded()) < 0.005 { return String(Int(value.rounded())) }
        return String(format: "%.1f", value)
    }

    private static func encodePNG(_ context: CGContext) -> Data? {
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}