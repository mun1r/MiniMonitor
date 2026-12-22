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
    var spanLabel: String? = "2m" {
        didSet { if spanLabel != oldValue { needsDisplay = true } }
    }
    var showScaleLabel = false {
        didSet { if showScaleLabel != oldValue { needsDisplay = true } }
    }
    var scaleLabelFormatter: ((Double) -> String)?
    var accessibilityValueFormatter: ((Double) -> String)? {
        didSet { refreshAccessibilityValue() }
    }

    private var points: [Double] = []
    private var pointColors: [NSColor] = []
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

    func update(values: [Double], pointColors newColors: [NSColor] = []) {
        let clamped = Array(values.prefix(Self.historyLength))
        let colors = Array(newColors.prefix(Self.historyLength))
        let changed = !historyValuesEqual(clamped, points) ||
            colors.count != pointColors.count ||
            zip(colors, pointColors).contains { $0 !== $1 }
        points = clamped
        pointColors = colors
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

        let maxValue = autoScale
            ? chartCeiling(values: points, floor: autoScaleFloor) : 100.0

        let drawsScale = showScaleLabel && autoScale && bounds.height >= 36
        let padTop: CGFloat = drawsScale ? 14.0 : 3.0
        let padBottom: CGFloat = 3.0
        let usableHeight = max(bounds.height - padTop - padBottom, 1)
        let width = bounds.width
        // Right inset so the live-edge line/dot is not clipped.
        let plotRight = width - 3
        let step = (plotRight - 3) / CGFloat(Self.historyLength - 1)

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
                ? plotRight
                : plotRight - CGFloat(points.count - 1 - index) * step
            currentSegment.append(CGPoint(x: x, y: padBottom + CGFloat(norm) * usableHeight))
        }
        if !currentSegment.isEmpty { segments.append(currentSegment) }
        let firstPoint = segments.first?.first
        let latestPoint = points.last?.isFinite == true ? segments.last?.last : nil

        // Subtle chart frame + faint baseline/mid gridlines and optional ceiling scale.
        let bgPath = CGPath(roundedRect: bounds, cornerWidth: 5, cornerHeight: 5, transform: nil)
        context.setFillColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.04, increased: 0.09)).cgColor)
        context.addPath(bgPath)
        context.fillPath()

        if drawsScale {
            let topY = padBottom + usableHeight
            context.saveGState()
            context.setStrokeColor(NSColor.labelColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.14, increased: 0.36)).cgColor)
            context.setLineWidth(Theme.increaseContrast ? 1.25 : 1)
            context.setLineDash(phase: 0, lengths: [2, 3])
            context.move(to: CGPoint(x: 4, y: topY))
            context.addLine(to: CGPoint(x: width - 4, y: topY))
            context.strokePath()
            context.restoreGState()

            let scaleString = ceilingLabel(
                scaleLabelFormatter?(maxValue) ?? formatRate(maxValue))
            let scaleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                .foregroundColor: Theme.secondaryText,
            ]
            (scaleString as NSString).draw(at: CGPoint(x: 5, y: bounds.height - 13), withAttributes: scaleAttrs)
        }

        context.setStrokeColor(NSColor.labelColor.withAlphaComponent(
            Theme.contrastAlpha(normal: 0.11, increased: 0.32)).cgColor)
        context.setLineWidth(Theme.increaseContrast ? 1.25 : 1)
        for fraction in [0.0, 0.5] {
            let y = padBottom + CGFloat(fraction) * usableHeight
            context.move(to: CGPoint(x: 4, y: y))
            context.addLine(to: CGPoint(x: width - 4, y: y))
        }
        context.strokePath()

        // Dashed placeholder track on the unfilled left side while
        // history collects, at mid-height so it cannot read as zero.
        if let first = firstPoint, first.x > 16 {
            context.saveGState()
            context.setStrokeColor(lineColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.28, increased: 0.55)).cgColor)
            context.setLineWidth(1.0)
            context.setLineDash(phase: 0, lengths: [2.5, 3.0])
            let placeholderY = padBottom + usableHeight * 0.5
            context.move(to: CGPoint(x: 4, y: placeholderY))
            context.addLine(to: CGPoint(x: first.x, y: placeholderY))
            context.strokePath()
            context.restoreGState()
        }

        // Draw each contiguous valid segment independently. This leaves a
        // visible gap wherever the sampler recorded an unavailable GPU sample.
        // Segments carry their sample indices so per-point colors
        // (Power history thermal state) split runs at color changes.
        // Isolated finite points draw as dots, never vanish.
        var indexedSegments: [[(index: Int, point: CGPoint)]] = []
        var currentIndexed: [(index: Int, point: CGPoint)] = []
        for (index, value) in points.enumerated() {
            guard value.isFinite else {
                if !currentIndexed.isEmpty {
                    indexedSegments.append(currentIndexed)
                    currentIndexed = []
                }
                continue
            }
            let norm = min(max(value / maxValue, 0), 1)
            let x = points.count == 1
                ? plotRight
                : plotRight - CGFloat(points.count - 1 - index) * step
            currentIndexed.append((index, CGPoint(
                x: x, y: padBottom + CGFloat(norm) * usableHeight)))
        }
        if !currentIndexed.isEmpty { indexedSegments.append(currentIndexed) }
        func color(at index: Int) -> NSColor {
            index < pointColors.count ? pointColors[index] : lineColor
        }
        for segment in indexedSegments {
            if segment.count == 1 {
                let only = segment[0]
                let r: CGFloat = 2.2
                context.setFillColor(color(at: only.index).cgColor)
                context.fillEllipse(in: CGRect(
                    x: only.point.x - r, y: only.point.y - r,
                    width: r * 2, height: r * 2))
                continue
            }
            // Split into same-color runs, sharing boundary points.
            var runStart = 0
            while runStart < segment.count - 1 {
                var runEnd = runStart + 1
                while runEnd < segment.count - 1 &&
                        color(at: segment[runEnd].index) ===
                            color(at: segment[runStart].index) {
                    runEnd += 1
                }
                let run = Array(segment[runStart...runEnd])
                let runColor = color(at: run[0].index)
                var locations: [CGFloat] = [0, 1]
                if let gradient = CGGradient(
                    colorsSpace: Self.sRGB,
                    colors: [runColor.withAlphaComponent(0.28).cgColor,
                             runColor.withAlphaComponent(0).cgColor] as CFArray,
                    locations: &locations) {
                    let areaPath = CGMutablePath()
                    areaPath.move(to: CGPoint(x: run[0].point.x, y: 0))
                    for item in run { areaPath.addLine(to: item.point) }
                    areaPath.addLine(to: CGPoint(
                        x: run[run.count - 1].point.x, y: 0))
                    areaPath.closeSubpath()
                    context.saveGState()
                    context.addPath(areaPath)
                    context.clip()
                    context.drawLinearGradient(
                        gradient, start: CGPoint(x: 0, y: bounds.height),
                        end: .zero, options: [])
                    context.restoreGState()
                }
                let linePath = CGMutablePath()
                linePath.move(to: run[0].point)
                for item in run.dropFirst() { linePath.addLine(to: item.point) }
                context.setStrokeColor(runColor.cgColor)
                context.setLineWidth(Theme.increaseContrast ? 2.1 : 1.7)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.addPath(linePath)
                context.strokePath()
                runStart = runEnd
            }
        }

        // Only show a live-edge dot when the newest sample is valid.
        if let last = latestPoint {
            let r: CGFloat = 2.6
            let cx = min(max(last.x, r), width - r)
            let cy = min(max(last.y, r), bounds.height - r)
            let dotColor = pointColors.count == points.count
                ? pointColors[pointColors.count - 1] : lineColor
            context.setFillColor(dotColor.cgColor)
            context.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        }

        // Top-right time-span label, matching DualSparklineView's font/position.
        // When there is no dedicated scale header strip (!drawsScale), draw a
        // subtle translucent backdrop so high curves never obscure the label.
        if let span = spanLabel, !span.isEmpty, bounds.height >= 28 {
            let spanText = span as NSString
            let spanAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                .foregroundColor: Theme.secondaryText,
            ]
            let textSize = spanText.size(withAttributes: spanAttrs)
            let drawOrigin = CGPoint(x: width - textSize.width - 5, y: bounds.height - 13)
            if !drawsScale {
                let badgeRect = CGRect(x: drawOrigin.x - 2.5, y: drawOrigin.y - 0.5,
                                       width: textSize.width + 5, height: textSize.height + 1)
                context.setFillColor(NSColor.windowBackgroundColor.withAlphaComponent(
                    Theme.contrastAlpha(normal: 0.68, increased: 0.92)).cgColor)
                context.addPath(CGPath(roundedRect: badgeRect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                context.fillPath()
            }
            spanText.draw(at: drawOrigin, withAttributes: spanAttrs)
        }
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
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
    /// Optional time-window label drawn top-right (e.g. "2m", "Live · 2m").
    var spanLabel: String? = "2m" {
        didSet { if spanLabel != oldValue { needsDisplay = true } }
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
        let changed = !historyValuesEqual(p, primaryPoints) ||
            !historyValuesEqual(s, secondaryPoints)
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

        let maxValue = chartCeiling(
            values: primaryPoints + secondaryPoints, floor: autoScaleFloor)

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

        let scaleText = ceilingLabel(formatRate(maxValue)) as NSString
        let scaleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
            .foregroundColor: Theme.secondaryText,
        ]
        scaleText.draw(at: CGPoint(x: 5, y: bounds.height - 13), withAttributes: scaleAttrs)

        if let span = spanLabel, !span.isEmpty {
            let spanNS = span as NSString
            let spanSize = spanNS.size(withAttributes: scaleAttrs)
            spanNS.draw(at: CGPoint(x: width - spanSize.width - 5, y: bounds.height - 13),
                        withAttributes: scaleAttrs)
        }

        let plotRight = width - 3
        let step = (plotRight - 3) / CGFloat(Self.historyLength - 1)

        // Dashed placeholder based on the first finite point of either
        // series, at mid-height: all-gap history shows no fake zero
        // baseline, and unmeasured samples do not count as filled.
        let firstFinite = [firstFiniteIndex(primaryPoints),
                           firstFiniteIndex(secondaryPoints)]
            .compactMap { $0 }.min()
        let sampleCount = max(primaryPoints.count, secondaryPoints.count)
        let startX: CGFloat
        if let firstFinite, sampleCount > 1 {
            startX = plotRight - CGFloat(sampleCount - 1 - firstFinite) * step
        } else {
            startX = 0
        }
        if startX > 16 {
            context.saveGState()
            context.setStrokeColor(primaryColor.withAlphaComponent(
                Theme.contrastAlpha(normal: 0.24, increased: 0.48)).cgColor)
            context.setLineWidth(1.0)
            context.setLineDash(phase: 0, lengths: [2.5, 3.0])
            let placeholderY = padBottom + usableHeight * 0.5
            context.move(to: CGPoint(x: 4, y: placeholderY))
            context.addLine(to: CGPoint(x: startX, y: placeholderY))
            context.strokePath()
            context.restoreGState()
        }

        drawSeries(primaryPoints, color: primaryColor, maxValue: maxValue,
                   width: plotRight, step: step, padBottom: padBottom,
                   usableHeight: usableHeight, dashed: false, in: context)
        drawSeries(secondaryPoints, color: secondaryColor, maxValue: maxValue,
                   width: plotRight, step: step, padBottom: padBottom,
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
        for segment in segments {
            if segment.count == 1 {
                let only = segment[0]
                let r: CGFloat = 2.2
                context.setFillColor(color.cgColor)
                context.fillEllipse(in: CGRect(x: only.x - r, y: only.y - r,
                                               width: r * 2, height: r * 2))
                continue
            }
            guard segment.count >= 2 else { continue }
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
            if dashed, values.last?.isFinite == true,
               segment.last?.x == width, let last = segment.last {
                // Live-edge marker only (not every segment end): it
                // reinforces the dashed series at the newest sample
                // without relying on its color.
                let r: CGFloat = 2.4
                context.setFillColor(color.cgColor)
                context.fillEllipse(in: CGRect(x: last.x - r, y: last.y - r,
                                               width: r * 2, height: r * 2))
            }
        }
    }
}
