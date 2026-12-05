import AppKit

/// The update button in the title bar of a chat window, left of the mode bar. It shows only when a newer Zeus release
/// exists, while an update runs, or while the result of Check for Updates… shows (`UpdateCenter`).
/// A click opens the update pop-up.
final class UpdateButton: NSView {
    private static let font = NSFont(name: "PPObjectSans-Semibold", size: 12) ?? .boldSystemFont(ofSize: 12)
    private static let accent = TabColors.focus
    private static let warning = NSColor(srgbRed: 232/255, green: 152/255, blue: 58/255, alpha: 1)

    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private var popover: NSPopover?
    private var hovering = false { didSet { needsDisplay = true } }
    private var tint = UpdateButton.accent

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 11
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        label.font = Self.font
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .white
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.isDisplayedWhenStopped = false
        let stack = NSStackView(views: [icon, spinner, label])
        stack.orientation = .horizontal
        stack.spacing = 5
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: UpdateCenter.changed, object: nil)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    @objc func refresh() {
        let center = UpdateCenter.shared
        isHidden = !center.buttonVisible
        var symbol: String? = "arrow.down.circle.fill"
        var busy = false
        tint = Self.accent
        switch center.state {
        case .checking:
            label.stringValue = "Checking…"
            busy = true
        case .updating(let step, _, _):
            label.stringValue = step == .waiting ? "Update waits" : "Updating…"
            busy = true
        case .failed:
            label.stringValue = "Update failed"
            symbol = "exclamationmark.triangle.fill"
            tint = Self.warning
        case .checked(let failure, _):
            if center.offer != nil {
                label.stringValue = "Update"
            } else if failure != nil {
                label.stringValue = "Check failed"
                symbol = "exclamationmark.triangle.fill"
                tint = Self.warning
            } else {
                label.stringValue = "Up to date"
                symbol = "checkmark.circle.fill"
            }
        case .idle:
            label.stringValue = "Update"
        }
        icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        // One of the two shows: a stopped spinner that stays in the row leaves a gap.
        icon.isHidden = busy
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let offer = center.offer
        toolTip = offer.map { "Zeus \($0) is available. Click to see what is new and to update." } ?? label.stringValue
        setAccessibilityLabel(offer.map { "Update available: Zeus \($0)" } ?? label.stringValue)
        needsDisplay = true
        if let controller = openController { controller.reload() }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = (hovering ? tint.blended(withFraction: 0.15, of: .white) ?? tint : tint).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        togglePopover()
    }

    override func accessibilityPerformPress() -> Bool {
        togglePopover()
        return true
    }

    // MARK: Pop-up

    /// The pop-up that shows and does not close now.
    private var openController: UpdatePopoverController? {
        guard let popover, popover.isShown, let controller = popover.contentViewController as? UpdatePopoverController,
              !controller.isClosing else { return nil }
        return controller
    }

    func togglePopover() {
        if let popover, openController != nil {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    /// Shows the pop-up below the button (which shows first, when it was hidden).
    func showPopover() {
        refresh()
        isHidden = false
        superview?.layoutSubtreeIfNeeded()
        if let controller = openController {
            controller.reload()
            return
        }
        // A pop-up that closes now (its close animation) goes at once: a new result shows in a new pop-up.
        if let old = popover {
            popover = nil
            old.close()
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        let controller = UpdatePopoverController()
        controller.onClose = { [weak popover] in popover?.performClose(nil) }
        // Only the pop-up of now ends a result that shows: a pop-up that a new one replaced does not.
        controller.onClosed = { [weak self, weak popover] in
            guard let self, let popover, popover === self.popover else { return }
            UpdateCenter.shared.popoverClosed()
        }
        popover.contentViewController = controller
        popover.delegate = controller
        self.popover = popover
        popover.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        Trace.log("update button: pop-up \(controller.content.title)")
    }

    #if DEBUG
    /// Test only: "hidden", or "<label> offer=<version> pop-up=<title>|-".
    var state: String {
        guard !isHidden else { return "hidden" }
        let title = openController?.content.title
        return "\(label.stringValue) offer=\(UpdateCenter.shared.offer ?? "-") pop-up=\(title ?? "-")"
    }

    /// Test only: presses a button of the pop-up ("update", "check", "close").
    func press(_ name: String) {
        guard let controller = openController else {
            Trace.log("update button: no pop-up")
            return
        }
        controller.press(name)
    }

    /// Test only: the texts of the pop-up.
    var popoverText: String {
        guard let controller = openController else { return "-" }
        let content = controller.content
        return ([content.title] + content.details).joined(separator: " | ")
    }
    #endif
}

/// The content of the update pop-up: a title, the details and the last check, the release notes, and the buttons.
final class UpdatePopoverController: NSViewController, NSPopoverDelegate {
    var onClose: (() -> Void)?
    /// After the pop-up closed.
    var onClosed: (() -> Void)?
    /// The pop-up closes now.
    private(set) var isClosing = false
    private(set) var content = UpdatePopoverContent(center: UpdateCenter.shared)
    private let stack = NSStackView()

    override func loadView() {
        let view = NSView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            view.widthAnchor.constraint(equalToConstant: 340),
        ])
        self.view = view
        reload()
    }

    func reload() {
        content = UpdatePopoverContent(center: UpdateCenter.shared)
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let width: CGFloat = 340 - 36
        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.spacing = 8
        if content.busy {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            titleRow.addArrangedSubview(spinner)
        }
        let title = NSTextField(wrappingLabelWithString: content.title)
        title.lineBreakStrategy = []
        title.font = NSFont(name: "PPObjectSans-Semibold", size: 14) ?? .boldSystemFont(ofSize: 14)
        title.textColor = TabColors.text
        titleRow.addArrangedSubview(title)
        stack.addArrangedSubview(titleRow)
        for detail in content.details {
            let label = NSTextField(wrappingLabelWithString: detail)
            label.font = NSFont(name: "ObjectSans-Regular", size: 12) ?? .systemFont(ofSize: 12)
            label.textColor = TabColors.dimText
            label.preferredMaxLayoutWidth = width
            // No push of words to the last line: the lines fill the width.
            label.lineBreakStrategy = []
            label.widthAnchor.constraint(equalToConstant: width).isActive = true
            stack.addArrangedSubview(label)
        }
        if let notes = content.notes {
            let text = NSTextView()
            text.string = notes
            text.isEditable = false
            text.drawsBackground = false
            text.font = NSFont(name: "ObjectSans-Regular", size: 12) ?? .systemFont(ofSize: 12)
            text.textColor = TabColors.text
            text.textContainerInset = NSSize(width: 6, height: 6)
            let scroll = NSScrollView()
            scroll.documentView = text
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = true
            scroll.backgroundColor = TabColors.field
            scroll.borderType = .noBorder
            scroll.wantsLayer = true
            scroll.layer?.cornerRadius = 6
            scroll.translatesAutoresizingMaskIntoConstraints = false
            text.autoresizingMask = [.width]
            text.frame = NSRect(x: 0, y: 0, width: width, height: 10)
            text.sizeToFit()
            let height = min(140, max(44, (text.layoutManager?.usedRect(for: text.textContainer!).height ?? 40) + 24))
            NSLayoutConstraint.activate([
                scroll.widthAnchor.constraint(equalToConstant: width),
                scroll.heightAnchor.constraint(equalToConstant: height),
            ])
            stack.addArrangedSubview(scroll)
        }
        if !content.actions.isEmpty {
            let buttons = NSStackView()
            buttons.orientation = .horizontal
            buttons.spacing = 8
            for action in content.actions.reversed() {
                let button: NSButton
                switch action {
                case .update:
                    button = NSButton(title: "Update and Restart", target: self, action: #selector(update))
                    button.keyEquivalent = "\r"
                    button.bezelColor = TabColors.focus
                case .checkAgain:
                    button = NSButton(title: "Check Now", target: self, action: #selector(checkAgain))
                case .close:
                    button = NSButton(title: content.actions.count == 1 ? "OK" : "Later", target: self, action: #selector(close))
                }
                button.controlSize = .regular
                buttons.addArrangedSubview(button)
            }
            let row = NSStackView(views: [NSView(), buttons])
            row.orientation = .horizontal
            row.widthAnchor.constraint(equalToConstant: width).isActive = true
            stack.addArrangedSubview(row)
        }
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    @objc private func update() {
        onClose?()
        UpdateCenter.shared.startUpdate()
    }

    @objc private func checkAgain() { UpdateCenter.shared.checkNow() }

    @objc private func close() { onClose?() }

    func popoverWillClose(_ notification: Notification) { isClosing = true }

    func popoverDidClose(_ notification: Notification) { onClosed?() }

    #if DEBUG
    func press(_ name: String) {
        switch name {
        case "update": if content.actions.contains(.update) { update() } else { Trace.log("update button: no update action") }
        case "check": checkAgain()
        default: close()
        }
    }
    #endif
}
