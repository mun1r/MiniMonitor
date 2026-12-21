import AppKit

// MARK: - Sparkline (area gradient + crisp line, right-aligned history)

final class SparklineView: NSView {
    /// Points in a full history; matches MM_HISTORY_LEN (60 pts = 2 min
    /// at the 2 s chart cadence; the power chart pushes on its 5-6 s
    /// power cadence instead and hides the "2m" badge).
    static let historyLength = 60

    var lineColor: NSColor = Theme.cpu {
        didSet { if lineColor !== oldValue { needsDisplay = true } }
    }
    var autoScale = false {
        didSet { if autoScale != oldValue { needsDisplay = true } }
    }
    var autoScaleFloor = 10_240.0 {
        didSet { if autoScaleFloor != oldValue { needsDisplay = true } }
    }
    var showSpanBadge = true {
        didSet { if showSpanBadge != oldValue { needsDisplay = true } }
    }
    var accessibilityValueFormatter: ((Double) -> String)? {
        didSet { refreshAccessibilityValue() }
    }

    private var points: [Double] = []
    private var lastAccessibilityValue: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        refreshAccessibilityValue()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        refreshAccessibilityValue()
    }

    override var isOpaque: Bool { false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .levelIndicator }

    func update(values: [Double]) {
        let clamped = Array(values.prefix(Self.historyLength))
        let changed = clamped != points
        points = clamped
        // Always refresh: an empty/NaN history must not leave the
        // previous finite value announced as current.
        refreshAccessibilityValue()
        if changed { needsDisplay = true }
    }

    private func refreshAccessibilityValue() {
        let value: String
        if let latest = points.last, latest.isFinite {
            value = accessibilityValueFormatter?(latest)
                ?? (autoScale ? formatRate(latest) : format("%.1f%%", latest))
        } else {
            value = "N/A"
        }
        guard value != lastAccessibilityValue else { return }
        lastAccessibilityValue = value
        setAccessibilityValue(value)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds
        guard bounds.width > 2, bounds.height > 2, !points.isEmpty,
              let context = NSGraphicsContext.current?.cgContext else { return }

        var maxValue = 100.0
        if autoScale {
            let latestMaximum = points.filter(\.isFinite).max() ?? 0
            maxValue = max(autoScaleFloor, latestMaximum) * 1.12
        }

        let padTop: CGFloat = 3.0
        let padBottom: CGFloat = 3.0
        let usableHeight = max(bounds.height - padTop - padBottom, 1)
        let width = bounds.width
        let step = width / CGFloat(Self.historyLength - 1)

        // Keep original sample indices for stable time spacing. Non-finite
        // values split the line into segments instead of connecting across gaps.
        var segments: [[CGPoint]] = []
        var currentSegment: [CGPoint] = []
        for (index, value) in points.enumerated() {
            guard value.isFinite else {
                if !currentSegment.isEmpty {
                    segments.append(currentSegment)
                    currentSegment = []
                }
                continue
            }
            let norm = min(max(value / maxValue, 0), 1)
            let x = points.count == 1
                ? width
                : width - CGFloat(points.count - 1 - index) * step
            currentSegment.append(CGPoint(x: x, y: padBottom + CGFloat(norm) * usableHeight))
        }
        if !currentSegment.isEmpty { segments.append(currentSegment) }
        let firstPoint = segments.first?.first
        let latestPoint = points.last?.isFinite == true ? segments.last?.last : nil

        // Subtle chart frame + faint baseline/mid gridlines and readable "2m"
        // window label so partial history clearly reads as a 2-minute timeline.
        let bgPath = CGPath(roundedRect: bounds, cornerWidth: 5, cornerHeight: 5, transform: nil)
        context.setFillColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.04, increased: 0.09)).cgColor)
        context.addPath(bgPath)
        context.fillPath()

        context.setStrokeColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.11, increased: 0.32)).cgColor)
        context.setLineWidth(Theme.increaseContrast ? 1.25 : 1)
        for fraction in [0.0, 0.5] {
            let y = padBottom + CGFloat(fraction) * usableHeight
            context.move(to: CGPoint(x: 4, y: y))
            context.addLine(to: CGPoint(x: width - 4, y: y))
        }
        context.strokePath()

        // Dashed placeholder track on the unfilled left side while history collects.
        if let first = firstPoint, first.x > 16 {
            context.saveGState()
            context.setStrokeColor(lineColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.28, increased: 0.55)).cgColor)
            context.setLineWidth(1.0)
            context.setLineDash(phase: 0, lengths: [2.5, 3.0])
            context.move(to: CGPoint(x: 4, y: padBottom))
            context.addLine(to: CGPoint(x: first.x, y: padBottom))
            context.strokePath()
            context.restoreGState()
        }

        // Draw each contiguous valid segment independently. This leaves a
        // visible gap wherever the sampler recorded an unavailable GPU sample.
        var locations: [CGFloat] = [0, 1]
        if let gradient = CGGradient(colorsSpace: Self.sRGB,
                                     colors: [lineColor.withAlphaComponent(0.28).cgColor,
                                              lineColor.withAlphaComponent(0).cgColor] as CFArray,
                                     locations: &locations) {
            for segment in segments where segment.count >= 2 {
                let areaPath = CGMutablePath()
                areaPath.move(to: CGPoint(x: segment[0].x, y: 0))
                for point in segment { areaPath.addLine(to: point) }
                areaPath.addLine(to: CGPoint(x: segment[segment.count - 1].x, y: 0))
                areaPath.closeSubpath()
                context.saveGState()
                context.addPath(areaPath)
                context.clip()
                context.drawLinearGradient(gradient,
                                           start: CGPoint(x: 0, y: bounds.height),
                                           end: .zero,
                                           options: [])
                context.restoreGState()
            }
        }

        let linePath = CGMutablePath()
        for segment in segments where segment.count >= 2 {
            linePath.move(to: segment[0])
            for point in segment.dropFirst() { linePath.addLine(to: point) }
        }
        context.setStrokeColor(lineColor.cgColor)
        context.setLineWidth(Theme.increaseContrast ? 2.1 : 1.7)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(linePath)
        context.strokePath()

        // Only show a live-edge dot when the newest sample is valid.
        if let last = latestPoint {
            let r: CGFloat = 2.6
            let cx = min(max(last.x, r), width - r)
            let cy = min(max(last.y, r), bounds.height - r)
            context.setFillColor(lineColor.cgColor)
            context.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        }

        // "2m" span badge drawn on a subtle translucent pill so high curves never obscure it.
        if showSpanBadge, bounds.height >= 28 {
            let spanText = "2m" as NSString
            let spanAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium),
                .foregroundColor: Theme.secondaryText,
            ]
            let textSize = spanText.size(withAttributes: spanAttrs)
            let badgeRect = CGRect(x: 3, y: bounds.height - textSize.height - 3,
                                   width: textSize.width + 5, height: textSize.height + 1)
            context.setFillColor(NSColor.windowBackgroundColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.68, increased: 0.92)).cgColor)
            context.addPath(CGPath(roundedRect: badgeRect, cornerWidth: 3, cornerHeight: 3, transform: nil))
            context.fillPath()
            spanText.draw(at: CGPoint(x: badgeRect.minX + 2.5, y: badgeRect.minY + 0.5), withAttributes: spanAttrs)
        }
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
}

// MARK: - Per-core CPU bars (Mac mini M4: 6 E + 4 P)

/// Ten vertical level bars for Mac mini M4 in Mach processor order:
/// 6 Efficiency cores (left) separated from 4 Performance cores (right).
final class CoreBarsView: NSView {
    private static let effCount = 6
    private static let totalCores = 10

    private var values: [Double] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityLabel("Per-core CPU utilization")
        setAccessibilityValue("N/A")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setAccessibilityLabel("Per-core CPU utilization")
        setAccessibilityValue("N/A")
    }

    override var isOpaque: Bool { false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .levelIndicator }

    func update(values: [Double]) {
        // Ignore invalid samples rather than allowing NaN/Infinity to poison
        // the average or produce undefined drawing geometry.
        let valid = values.filter { $0.isFinite }.map { min(max($0, 0), 100) }
        guard valid != self.values else { return }
        self.values = valid
        if !valid.isEmpty {
            let avg = valid.reduce(0, +) / Double(valid.count)
            setAccessibilityValue(format("%.0f%% average across %d valid cores", avg, valid.count))
        } else {
            setAccessibilityValue("N/A")
        }
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds
        guard bounds.width > 0, bounds.height > 0, !values.isEmpty,
              let context = NSGraphicsContext.current?.cgContext else { return }

        // 6E+4P layout only on the 10-core M4; other counts draw plain bars.
        let isM4Layout = values.count == Self.totalCores
        let count = values.count
        let labelBand: CGFloat = isM4Layout ? 11 : 0
        let barHeight = max(bounds.height - labelBand, 8)
        let gap: CGFloat = 3
        let clusterGap: CGFloat = isM4Layout ? 8 : 0
        let barWidth = (bounds.width - gap * CGFloat(count - 1) - clusterGap) / CGFloat(count)
        guard barWidth > 0.5 else { return }

        let cornerX = min(2, barWidth * 0.5)
        let trackCornerY = min(2, barHeight * 0.5)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold),
            .foregroundColor: Theme.secondaryText,
        ]
        if isM4Layout {
            let pStartX = CGFloat(Self.effCount) * (barWidth + gap) + clusterGap
            let labelY = barHeight + 1
            ("E" as NSString).draw(at: CGPoint(x: 0, y: labelY), withAttributes: attrs)
            ("P" as NSString).draw(at: CGPoint(x: pStartX, y: labelY), withAttributes: attrs)
        }

        var x: CGFloat = 0
        for index in 0..<count {
            if isM4Layout && index == Self.effCount { x += clusterGap }
            let value = values[index]
            let track = CGRect(x: x, y: 0, width: barWidth, height: barHeight)
            context.setFillColor(NSColor.labelColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.14, increased: 0.30)).cgColor)
            context.addPath(CGPath(roundedRect: track,
                                   cornerWidth: cornerX,
                                   cornerHeight: trackCornerY, transform: nil))
            context.fillPath()

            if value >= 1.0 {
                let fraction = CGFloat(min(value, 100) / 100)
                let fillHeight = min(max(barHeight * fraction, 1.0), barHeight)
                let fill = CGRect(x: x, y: 0, width: barWidth, height: fillHeight)
                let color = value >= 85 ? Theme.hot : value >= 60 ? Theme.warn : Theme.cpu
                context.setFillColor(color.cgColor)
                context.addPath(CGPath(roundedRect: fill,
                                       cornerWidth: cornerX,
                                       cornerHeight: min(2, fillHeight * 0.5), transform: nil))
                context.fillPath()
            }
            x += barWidth + gap
        }
    }
}

// MARK: - Pill progress bar (storage)

final class PillBarView: NSView {
    var fillColor: NSColor = Theme.storage {
        didSet { if fillColor !== oldValue { needsDisplay = true } }
    }

    /// Unit wording for VoiceOver, e.g. "% used" for storage and "%"
    /// for CPU/GPU utilization. The bar itself is only a fraction.
    var accessibilityValueSuffix = "% used" {
        didSet {
            lastQuantized = -1
            refreshAccessibilityValue()
        }
    }

    private(set) var progress: Double = 0
    private var isValueAvailable = false
    private var lastQuantized = -1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityValue("N/A")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setAccessibilityValue("N/A")
    }

    override var isOpaque: Bool { false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .progressIndicator }

    /// Unavailable is distinct from a measured 0%: the track draws empty
    /// but VoiceOver announces N/A instead of a fabricated zero.
    func update(progress newProgress: Double, available: Bool) {
        let clamped = available && newProgress.isFinite
            ? min(max(newProgress, 0), 1) : 0
        let changed = clamped != progress || available != isValueAvailable
        progress = clamped
        isValueAvailable = available && newProgress.isFinite
        refreshAccessibilityValue()
        if changed { needsDisplay = true }
    }

    private func refreshAccessibilityValue() {
        guard isValueAvailable else {
            if lastQuantized != -1 {
                lastQuantized = -1
                setAccessibilityValue("N/A")
            }
            return
        }
        let quantized = Int((progress * 1000).rounded())
        if quantized != lastQuantized {
            lastQuantized = quantized
            setAccessibilityValue(format("%.0f%@", progress * 100,
                                         accessibilityValueSuffix))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds
        guard bounds.width > 0, bounds.height > 0,
              let context = NSGraphicsContext.current?.cgContext else { return }

        let radius = bounds.height * 0.5
        let trackPath = CGPath(roundedRect: bounds,
                               cornerWidth: min(radius, bounds.width * 0.5),
                               cornerHeight: radius,
                               transform: nil)
        context.setFillColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.12, increased: 0.26)).cgColor)
        context.addPath(trackPath)
        context.fillPath()
        if Theme.increaseContrast {
            context.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.45).cgColor)
            context.setLineWidth(1)
            context.addPath(trackPath)
            context.strokePath()
        }

        let fillWidth = bounds.width * CGFloat(progress)
        if fillWidth > 1 {
            context.saveGState()
            context.addPath(trackPath)
            context.clip()
            let fillRect = CGRect(x: 0, y: 0, width: fillWidth, height: bounds.height)
            let fillPath = CGPath(roundedRect: fillRect,
                                  cornerWidth: min(radius, fillWidth * 0.5),
                                  cornerHeight: radius,
                                  transform: nil)
            context.setFillColor(fillColor.cgColor)
            context.addPath(fillPath)
            context.fillPath()
            context.restoreGState()
        }
    }
}

// MARK: - Hairline separator

final class HairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        updateColor()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        updateColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    func refreshAccessibilityDisplay() {
        updateColor()
        needsDisplay = true
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.12, increased: 0.38)).cgColor
        }
    }
}

// MARK: - Dual-series sparkline (Network ↓/↑ & Disk Read/Write)

final class DualSparklineView: NSView {
    static let historyLength = 60

    var primaryColor: NSColor = Theme.cpu {
        didSet { if primaryColor !== oldValue { needsDisplay = true } }
    }
    var secondaryColor: NSColor = Theme.good {
        didSet { if secondaryColor !== oldValue { needsDisplay = true } }
    }
    var autoScaleFloor: Double = 20_480.0 {
        didSet { if autoScaleFloor != oldValue { needsDisplay = true } }
    }
    var primaryLabel = "Down" {
        didSet { refreshAccessibilityValue(); refreshAccessibilityLabel() }
    }
    var secondaryLabel = "Up" {
        didSet { refreshAccessibilityValue(); refreshAccessibilityLabel() }
    }
    /// Base VoiceOver label; the pattern cue is appended only while
    /// Differentiate Without Color is on.
    var accessibilityBaseLabel = "History" {
        didSet { refreshAccessibilityLabel() }
    }

    private var primaryPoints: [Double] = []
    private var secondaryPoints: [Double] = []
    private var lastAccessibilityValue: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        refreshAccessibilityValue()
        refreshAccessibilityLabel()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        refreshAccessibilityValue()
        refreshAccessibilityLabel()
    }

    override var isOpaque: Bool { false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .levelIndicator }

    func refreshAccessibilityDisplay() {
        refreshAccessibilityLabel()
        needsDisplay = true
    }

    private func refreshAccessibilityLabel() {
        if Theme.differentiateWithoutColor {
            setAccessibilityLabel(
                "\(accessibilityBaseLabel), \(primaryLabel) solid line, \(secondaryLabel) dashed line")
        } else {
            setAccessibilityLabel(accessibilityBaseLabel)
        }
    }

    func update(primary: [Double], secondary: [Double]) {
        let p = Array(primary.prefix(Self.historyLength))
        let s = Array(secondary.prefix(Self.historyLength))
        let changed = p != primaryPoints || s != secondaryPoints
        primaryPoints = p
        secondaryPoints = s
        refreshAccessibilityValue()
        if changed { needsDisplay = true }
    }

    private func refreshAccessibilityValue() {
        let latestPrimary = primaryPoints.last.flatMap {
            $0.isFinite ? formatRate($0) : nil
        } ?? "N/A"
        let latestSecondary = secondaryPoints.last.flatMap {
            $0.isFinite ? formatRate($0) : nil
        } ?? "N/A"
        let value = "\(primaryLabel) \(latestPrimary), \(secondaryLabel) \(latestSecondary)"
        guard value != lastAccessibilityValue else { return }
        lastAccessibilityValue = value
        setAccessibilityValue(value)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds
        guard bounds.width > 4, bounds.height > 4,
              let context = NSGraphicsContext.current?.cgContext else { return }

        let bgPath = CGPath(roundedRect: bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
        context.setFillColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.04, increased: 0.09)).cgColor)
        context.addPath(bgPath)
        context.fillPath()

        let padTop: CGFloat = 14.0
        let padBottom: CGFloat = 4.0
        let usableHeight = max(bounds.height - padTop - padBottom, 1)
        let width = bounds.width

        let maxP = primaryPoints.filter(\.isFinite).max() ?? 0
        let maxS = secondaryPoints.filter(\.isFinite).max() ?? 0
        let maxValue = max(autoScaleFloor, max(maxP, maxS)) * 1.12

        // Ceiling scale line + scale label (e.g. "20 KB/s"). It is
        // dashed normally; under Differentiate Without Color the
        // secondary series owns the dash pattern, so the ceiling
        // becomes a faint dotted line instead of competing with it.
        let topY = padBottom + usableHeight
        context.saveGState()
        context.setStrokeColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.14, increased: 0.36)).cgColor)
        context.setLineWidth(Theme.increaseContrast ? 1.25 : 1)
        context.setLineDash(phase: 0,
                            lengths: Theme.differentiateWithoutColor ? [1, 3] : [2, 3])
        context.move(to: CGPoint(x: 4, y: topY))
        context.addLine(to: CGPoint(x: width - 4, y: topY))
        context.strokePath()
        context.restoreGState()

        context.setStrokeColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.10, increased: 0.30)).cgColor)
        context.setLineWidth(Theme.increaseContrast ? 1.25 : 1)
        context.move(to: CGPoint(x: 4, y: padBottom))
        context.addLine(to: CGPoint(x: width - 4, y: padBottom))
        context.strokePath()

        let scaleText = formatRate(maxValue) as NSString
        let scaleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
            .foregroundColor: Theme.secondaryText,
        ]
        scaleText.draw(at: CGPoint(x: 5, y: bounds.height - 13), withAttributes: scaleAttrs)

        let step = width / CGFloat(Self.historyLength - 1)
        drawSeries(primaryPoints, color: primaryColor, maxValue: maxValue,
                   width: width, step: step, padBottom: padBottom,
                   usableHeight: usableHeight, dashed: false, in: context)
        drawSeries(secondaryPoints, color: secondaryColor, maxValue: maxValue,
                   width: width, step: step, padBottom: padBottom,
                   usableHeight: usableHeight,
                   dashed: Theme.differentiateWithoutColor, in: context)
    }

    private func drawSeries(_ values: [Double],
                            color: NSColor,
                            maxValue: Double,
                            width: CGFloat,
                            step: CGFloat,
                            padBottom: CGFloat,
                            usableHeight: CGFloat,
                            dashed: Bool,
                            in context: CGContext) {
        guard !values.isEmpty else { return }
        let segments = values.enumerated().reduce(into: [[CGPoint]]()) { result, item in
            let (index, value) = item
            guard value.isFinite else {
                if result.last?.isEmpty == false { result.append([]) }
                return
            }
            let norm = min(max(value / maxValue, 0), 1)
            let x = values.count == 1
                ? width
                : width - CGFloat(values.count - 1 - index) * step
            let point = CGPoint(x: x, y: padBottom + CGFloat(norm) * usableHeight)
            if result.isEmpty { result.append([point]) }
            else if result[result.count - 1].isEmpty { result[result.count - 1].append(point) }
            else { result[result.count - 1].append(point) }
        }
        for segment in segments where segment.count >= 2 {
            let path = CGMutablePath()
            path.move(to: segment[0])
            for point in segment.dropFirst() { path.addLine(to: point) }
            context.saveGState()
            context.setStrokeColor(color.cgColor)
            context.setLineWidth(Theme.increaseContrast ? 2.0 : 1.6)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            if dashed {
                context.setLineDash(phase: 0, lengths: [5, 3])
            }
            context.addPath(path)
            context.strokePath()
            context.restoreGState()
            if dashed, let last = segment.last {
                // A live-edge marker reinforces the dashed series at the
                // newest sample without relying on its color.
                let r: CGFloat = 2.4
                context.setFillColor(color.cgColor)
                context.fillEllipse(in: CGRect(x: last.x - r, y: last.y - r,
                                               width: r * 2, height: r * 2))
            }
        }
    }
}
