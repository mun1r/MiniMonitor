import AppKit

// MARK: - Menu bar thermal icon & accessibility summary

extension AppDelegate {
    // MARK: Menu bar

    /// The ECG takes only its intrinsic width plus padding. Thermal
    /// transitions and accessibility symbols never resize the status item.
    func applyMenuBarMode() {
        statusItem.length = CGFloat(iconOnlyMenuBarWidth(
            symbolWidth: iconOnlyImage.map { Double($0.size.width) }))
        updateMenuBarAccessibility(with: latestSnapshot)
        updateThermalIcon(force: true)
    }

    @objc func accessibilityDisplayOptionsDidChange(
        _ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.updateThermalIcon(force: true)
        }
    }

    @objc func thermalStateDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateMenuBarAccessibility(with: self.latestSnapshot)
            self.updateThermalIcon()
            if let latest = self.latestSnapshot, self.isPopoverOpen {
                self.dashboard?.update(with: latest)
                self.resizePopoverToFit()
            }
        }
    }

    /// Render an ECG by default, or a state-specific glyph for the system's
    /// Differentiate Without Color option. Both use the original icon canvas.
    private func renderThermalIconImage(thermalRawValue: Int,
                                        differentiateWithoutColor: Bool,
                                        increasedContrast: Bool,
                                        appearance: NSAppearance) -> NSImage? {
        guard let base = iconOnlyImage else { return nil }
        let symbolName = thermalIconSymbolName(rawValue: thermalRawValue,
                                               differentiateWithoutColor: differentiateWithoutColor)
        let source: NSImage
        if symbolName == "waveform.path.ecg" {
            source = base
        } else {
            guard let glyph = Symbol.image(name: symbolName, size: 13, weight: .semibold)
            else { return nil }
            source = glyph
        }
        guard source.size.width > 0, source.size.height > 0 else { return nil }

        let isTemplate = menuBarThermalIconIsTemplate(rawValue: thermalRawValue)
        let image = NSImage(size: base.size, flipped: false) { rect in
            let scale = min(rect.width / source.size.width, rect.height / source.size.height)
            let size = NSSize(width: source.size.width * scale,
                              height: source.size.height * scale)
            let fitted = NSRect(x: rect.midX - size.width / 2,
                                y: rect.midY - size.height / 2,
                                width: size.width, height: size.height)
            // Use the status button's appearance (not the app/popover's).
            appearance.performAsCurrentDrawingAppearance {
                source.draw(in: fitted, from: .zero, operation: .sourceOver, fraction: 1.0)
                if isTemplate {
                    NSColor.black.setFill()
                } else {
                    Theme.menuBarThermalIndicatorColor(rawValue: thermalRawValue,
                                                       increasedContrast: increasedContrast).setFill()
                }
                rect.fill(using: .sourceIn)
            }
            return true
        }
        image.isTemplate = isTemplate
        return image
    }

    private func updateThermalIcon(force: Bool = false) {
        guard let button = statusItem.button else { return }
        let rawValue = ProcessInfo.processInfo.thermalState.rawValue
        let appearance = button.effectiveAppearance
        if !force && lastIconThermalRawValue == rawValue
            && lastIconAppearanceName == appearance.name {
            return
        }
        lastIconThermalRawValue = rawValue
        lastIconAppearanceName = appearance.name
        // Read accessibility settings only on a redraw (the workspace
        // notification forces one), not during every sample.
        let differentiate = Theme.differentiateWithoutColor
        let contrast = Theme.increaseContrast
        if let image = renderThermalIconImage(thermalRawValue: rawValue,
                                              differentiateWithoutColor: differentiate,
                                              increasedContrast: contrast,
                                              appearance: appearance) {
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = image
        } else {
            // Last-resort vector drawing stays icon-only. If color alone
            // is insufficient, distinct closed outlines remain identifiable.
            let isTemplate = menuBarThermalIconIsTemplate(rawValue: rawValue)
            let fallback = NSImage(size: NSSize(width: 18, height: 14), flipped: false) { rect in
                appearance.performAsCurrentDrawingAppearance {
                    if isTemplate {
                        NSColor.black.setStroke()
                    } else {
                        Theme.menuBarThermalIndicatorColor(rawValue: rawValue,
                                                           increasedContrast: contrast).setStroke()
                    }
                    let path = NSBezierPath()
                    path.lineWidth = 1.5
                    path.lineCapStyle = .round
                    path.lineJoinStyle = .round
                    let level = differentiate ? thermalIconLevel(rawValue: rawValue) : .nominal
                    switch level {
                    case .nominal:
                        path.move(to: NSPoint(x: 1, y: rect.midY))
                        path.line(to: NSPoint(x: 5, y: rect.midY))
                        path.line(to: NSPoint(x: 7, y: 11))
                        path.line(to: NSPoint(x: 10, y: 3))
                        path.line(to: NSPoint(x: 12, y: rect.midY))
                        path.line(to: NSPoint(x: 17, y: rect.midY))
                    case .fair:
                        path.append(NSBezierPath(ovalIn: NSRect(x: 4, y: 2, width: 10, height: 10)))
                    case .serious:
                        path.move(to: NSPoint(x: 9, y: 13))
                        path.line(to: NSPoint(x: 15, y: 7))
                        path.line(to: NSPoint(x: 9, y: 1))
                        path.line(to: NSPoint(x: 3, y: 7))
                        path.close()
                    case .critical:
                        path.move(to: NSPoint(x: 9, y: 13))
                        path.line(to: NSPoint(x: 16, y: 2))
                        path.line(to: NSPoint(x: 2, y: 2))
                        path.close()
                    case .unknown:
                        path.append(NSBezierPath(rect: NSRect(x: 4, y: 2, width: 10, height: 10)))
                    }
                    path.stroke()
                }
                return true
            }
            fallback.isTemplate = isTemplate
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = fallback
        }
    }

    private func updateMenuBarAccessibility(with snapshot: MMMonitorSnapshot?) {
        let thermal = Theme.thermalStatus()
        var parts = ["Thermal state \(thermal.label)"]
        if let snapshot {
            let power = snapshot.powerPresentation
            parts.append(snapshot.cpuAvailable
                ? format("CPU %.0f percent", snapshot.cpuUsage) : "CPU unavailable")
            parts.append(snapshot.memoryAvailable
                ? format("Memory %.0f percent", snapshot.memoryPercent) : "Memory unavailable")
            parts.append(power.available
                ? format("%@ %.1f W", power.label, power.watts) : "Power unavailable")
        } else {
            parts.append("CPU, memory and power unavailable")
        }
        let accessibilityValue = parts.joined(separator: ", ")
        if accessibilityValue != lastStatusAccessibilityValue {
            lastStatusAccessibilityValue = accessibilityValue
            statusItem.button?.setAccessibilityValue(accessibilityValue)
        }
    }

    func updateMenuBar(with snapshot: MMMonitorSnapshot) {
        updateMenuBarAccessibility(with: snapshot)
        updateThermalIcon()
    }
}
