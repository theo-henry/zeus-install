import AppKit
import SwiftUI

/// The EU spend of this week in the title bar (`ModeBarView`), for an EU tab: a bar of the week total against the weekly
/// limit, and next to it the session cost of the selected tab. The bar is EU green, amber from 80 % of the limit, and red
/// and full with a warning sign at or over the limit (the limit is not enforced). A click opens the week pop-up.
final class WeekCostView: NSView {
    static let barWidth: CGFloat = 96
    static let amber = NSColor(srgbRed: 232/255, green: 163/255, blue: 23/255, alpha: 1)
    static let red = NSColor(srgbRed: 229/255, green: 72/255, blue: 77/255, alpha: 1)

    private let warning = NSImageView()
    private let bar = WeekBar()
    private let amount = NSTextField(labelWithString: "")
    private var popover: NSPopover?
    private var popoverClosedAt: Date?
    private(set) var report: EUWeekReport?

    init() {
        super.init(frame: .zero)
        warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        warning.contentTintColor = Self.red
        amount.font = NSFont(name: "ObjectSans-Regular", size: 12) ?? .systemFont(ofSize: 12)
        amount.textColor = TabColors.dimText
        amount.lineBreakMode = .byClipping
        amount.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = NSStackView(views: [warning, bar, amount])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            bar.widthAnchor.constraint(equalToConstant: Self.barWidth),
            bar.heightAnchor.constraint(equalToConstant: 6),
            heightAnchor.constraint(equalToConstant: 20),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    func show(_ report: EUWeekReport) {
        self.report = report
        bar.fill = report.fill
        bar.color = Self.color(report.level)
        warning.isHidden = report.level != .over
        amount.stringValue = report.session ?? ""
        amount.isHidden = report.session == nil
        toolTip = report.tooltip
        setAccessibilityLabel(report.accessibility)
        (popover?.contentViewController as? NSHostingController<WeekPopoverView>)?.rootView = WeekPopoverView(report: report)
    }

    static func color(_ level: EUWeekReport.Level) -> NSColor {
        switch level {
        case .normal: return ModeBarView.euGreen
        case .warning: return amber
        case .over: return red
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func mouseDown(with event: NSEvent) {
        if let popoverClosedAt, Date().timeIntervalSince(popoverClosedAt) < 0.3 { return }
        togglePopover()
    }

    override func accessibilityPerformPress() -> Bool {
        togglePopover()
        return true
    }

    func closePopover() { popover?.performClose(nil) }

    var popoverShown: Bool { popover?.isShown == true }

    /// Opens the week pop-up below the bar, or closes it when it shows.
    func togglePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let report else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
        let content = NSHostingController(rootView: WeekPopoverView(report: report))
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        popover.show(relativeTo: bounds, of: self, preferredEdge: .minY)
        self.popover = popover
        Trace.log("week popup: " + report.lines.joined(separator: " | "))
    }
}

extension WeekCostView: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) { popoverClosedAt = Date() }
}

/// The bar: a dim track and a rounded fill.
private final class WeekBar: NSView {
    var fill: Double = 0 { didSet { needsDisplay = true } }
    var color: NSColor = ModeBarView.euGreen { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.white.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        guard fill > 0 else { return }
        // A small spend still shows: the fill is at least as wide as it is high.
        let width = max(bounds.height, bounds.width * CGFloat(fill))
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height), xRadius: radius, yRadius: radius).fill()
    }
}

/// The week pop-up: the week against the limit, when it resets, the spend per used day, this session and chat, the chats
/// and models that cost most, and the rate and unpriced-call warnings when they apply.
struct WeekPopoverView: View {
    let report: EUWeekReport

    private static let regular = "ObjectSans-Regular"
    private static let semibold = "PPObjectSans-Semibold"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if report.level == .over {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: WeekCostView.red))
                    }
                    Text(report.title).font(.custom(Self.semibold, size: 14))
                }
                bar
                if let line = report.overLine { wrapped(line).foregroundStyle(Color(nsColor: WeekCostView.red)) }
                if let line = report.endedLine { wrapped(line).foregroundStyle(.secondary) }
                wrapped(report.resetLine).foregroundStyle(.secondary)
            }
            if !report.dayLines.isEmpty {
                section("Per day") {
                    ForEach(report.dayLines, id: \.label) { line in
                        HStack {
                            Text(line.label)
                            Spacer(minLength: 12)
                            Text(line.chats).foregroundStyle(.secondary)
                            Text(line.amount).monospacedDigit().frame(minWidth: 78, alignment: .trailing)
                        }
                    }
                }
            }
            if let line = report.sessionLine { wrapped(line) }
            if !report.topChats.isEmpty { amounts("Top chats this week", report.topChats) }
            if !report.models.isEmpty { amounts("Per model", report.models) }
            if let footer = report.footer { wrapped(footer).font(.custom(Self.regular, size: 11)).foregroundStyle(.secondary) }
        }
        .font(.custom(Self.regular, size: 12))
        .foregroundStyle(Brand.foreground)
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    /// Text that wraps over as many lines as it needs, at its full line height.
    private func wrapped(_ text: String) -> some View {
        Text(text).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }

    private var bar: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.16))
                if report.fill > 0 {
                    Capsule().fill(Color(nsColor: WeekCostView.color(report.level)))
                        .frame(width: max(8, geometry.size.width * report.fill))
                }
            }
        }
        .frame(height: 8)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.custom(Self.semibold, size: 12)).foregroundStyle(.secondary)
            content()
        }
    }

    private func amounts(_ title: String, _ lines: [EUWeekReport.AmountLine]) -> some View {
        section(title) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack {
                    Text(line.label).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 12)
                    Text(line.amount).monospacedDigit()
                }
            }
        }
    }
}
