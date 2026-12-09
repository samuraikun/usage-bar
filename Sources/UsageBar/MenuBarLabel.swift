import AppKit
import SwiftUI
import UsageCore

/// メニューバーに出すアイコンと数値。
/// アイコンはメーターで、上から Claude、Codex の使用率（それぞれ最も上限に近い枠）。
/// Antigravity の値が届いていれば、3 本目のメーターとして一番下に足す。
struct MenuBarLabel: View {
    let claudePercent: Double?
    let codexPercent: Double?
    var antigravityPercent: Double? = nil
    let showPercent: Bool
    var language: AppLanguage = .fromSystem()

    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: MeterIcon.image(percents: [claudePercent, codexPercent] + (antigravityPercent.map { [$0] } ?? [])))
            if showPercent {
                Text("Cl \(text(claudePercent))  Cx \(text(codexPercent))" + (antigravityPercent.map { "  Ag \(text($0))" } ?? ""))
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Strings(language: language).menuBarAccessibility(
            claude: text(claudePercent), codex: text(codexPercent), antigravity: antigravityPercent.map(text)))
    }

    private func text(_ percent: Double?) -> String {
        percent.map(Format.percent) ?? "–"
    }
}

enum MeterIcon {
    /// `percents` を上から順に描く（2 本か 3 本）。
    static func image(percents: [Double?]) -> NSImage {
        let size = NSSize(width: 18, height: 16)
        let count = CGFloat(max(percents.count, 1))
        let image = NSImage(size: size, flipped: false) { rect in
            let barHeight: CGFloat = count > 2 ? 4 : 5
            let gap: CGFloat = count > 2 ? 2 : 3
            let total = barHeight * count + gap * (count - 1)
            let topY = (rect.height + total) / 2 - barHeight
            for (index, percent) in percents.enumerated() {
                let y = topY - CGFloat(index) * (barHeight + gap)
                drawBar(percent: percent, in: NSRect(x: 0.5, y: y, width: rect.width - 1, height: barHeight))
            }
            return true
        }
        // テンプレート画像にして、ライト／ダークどちらのメニューバーでも見えるようにする。
        image.isTemplate = true
        return image
    }

    private static func drawBar(percent: Double?, in rect: NSRect) {
        let radius = rect.height / 2
        let track = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        NSColor.black.withAlphaComponent(0.35).setStroke()
        track.lineWidth = 1
        track.stroke()

        guard let percent else { return }
        let fraction = min(max(percent / 100, 0), 1)
        guard fraction > 0 else { return }
        let width = max(rect.height, rect.width * fraction)
        let fill = NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.minY, width: width, height: rect.height), xRadius: radius, yRadius: radius)
        NSColor.black.setFill()
        fill.fill()
    }
}
