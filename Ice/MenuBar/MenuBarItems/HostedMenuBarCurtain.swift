//
//  HostedMenuBarCurtain.swift
//  Ice
//

import Cocoa
import QuartzCore

/// Covers parts of the menu bar on systems where menu bar items are hosted by
/// the system. See ``HostedMenuBar`` for more information.
///
/// **Transitions.** Every layout change in the hosted menu bar is animated, and
/// the system applies the changes to Ice's control items one at a time, in an
/// unpredictable order. Depending on the length of the application menus, hidden
/// items would either fade in at their final location or slide across the menu
/// bar. Ice can't control this, so while a section is shown or hidden, it covers
/// the part of the menu bar between the application menus and the visible items
/// with an image of the expected result, and removes the cover once the menu bar
/// matches it. As a result, hidden items simply appear and disappear in place.
///
/// **Displays.** Each display has its own menu bar, which the system lays out
/// separately: the displays differ in width, a display can have a notch, each
/// display shows the menus of its own application, and an item that fits on one
/// display can be dropped from another. The curtain therefore keeps its state
/// per display, using the layout that the system reports for each display, and
/// an image of the items of each display, remembered while they were shown.
///
/// **Overflow indicator.** The items that Ice hides are pushed into the system's
/// overflow, and the system may show its own button for revealing them, which
/// doesn't know about Ice's sections. While a section is hidden, Ice covers that
/// button with the background of the menu bar, and treats a click on it as a
/// request to show the hidden section.
@MainActor
final class HostedMenuBarCurtain {
    /// An item that the system has laid out in the menu bar of a display.
    struct LaidOutItem: Sendable {
        /// The frame of the item, in Core Graphics screen coordinates.
        let frame: CGRect
        /// The process identifier of the item's owner.
        let ownerPID: pid_t
    }

    /// The layout of the menu bar of a display, as reported by the system.
    struct DisplayLayout: Sendable {
        /// The identifier of the display.
        let displayID: CGDirectDisplayID
        /// The maximum x coordinate of the application menus on the display.
        let menuEndX: CGFloat?
        /// The items that are laid out on the display, sorted from left to right.
        let items: [LaidOutItem]

        /// The index of the hidden section's divider, if it is laid out.
        ///
        /// - Parameter trailingOwnItemCount: The number of Ice's items to the right
        ///   of the divider (the Ice icon, if it is shown).
        func dividerIndex(trailingOwnItemCount: Int) -> Int? {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownIndices = items.indices.filter { items[$0].ownerPID == ownPID }
            let index = ownIndices.count - 1 - trailingOwnItemCount
            return ownIndices.indices.contains(index) ? ownIndices[index] : nil
        }

        /// The minimum x coordinate of the leftmost item that stays visible when
        /// the hidden section is shown or hidden.
        func anchorX(trailingOwnItemCount: Int) -> CGFloat? {
            guard let dividerIndex = dividerIndex(trailingOwnItemCount: trailingOwnItemCount) else {
                // When the divider doesn't fit on the display, neither does any
                // item to its left, so all of the laid out items are visible.
                return items.first?.frame.minX
            }
            let next = dividerIndex + 1
            return items.indices.contains(next) ? items[next].frame.minX : items[dividerIndex].frame.maxX
        }

        /// The minimum x coordinate of the leftmost item of the shown sections, if
        /// the divider is collapsed and any of the items are laid out.
        func shownItemsMinX(trailingOwnItemCount: Int) -> CGFloat? {
            guard
                let dividerIndex = dividerIndex(trailingOwnItemCount: trailingOwnItemCount),
                items[dividerIndex].frame.width < 40
            else {
                return nil
            }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            var minX: CGFloat?
            for item in items[..<dividerIndex].reversed() {
                if item.ownerPID == ownPID {
                    // An expanded divider of another section hides the items to
                    // its left.
                    if item.frame.width >= 40 {
                        break
                    }
                    continue
                }
                minX = item.frame.minX
            }
            return minX
        }
    }

    /// An image of the items of a display while they were shown.
    private struct Strip {
        /// The image, which ends at the anchor of the display.
        let image: CGImage
        /// The width of the image, in points.
        let width: CGFloat
        /// The frames of the items on the display when the image was captured.
        let itemFrames: [CGRect]
        /// The time when the image was captured.
        let date: Date
    }

    /// Identifies a remembered strip.
    private struct StripKey: Hashable {
        let displayID: CGDirectDisplayID
        let includesAlwaysHiddenSection: Bool
    }

    // MARK: Panel

    /// A panel that shows an image above the menu bar.
    private final class Panel: NSPanel {
        private final class ContentView: NSView {
            var onClick: (() -> Void)?

            override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
                true
            }

            override func mouseDown(with event: NSEvent) {
                onClick?()
            }
        }

        private let contentLayer = CALayer()

        /// The image that the panel currently shows, or will show once its fade
        /// animation completes.
        private(set) var displayedImage: CGImage?

        init(frame: CGRect, onClick: (() -> Void)?) {
            super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            ignoresMouseEvents = onClick == nil
            isReleasedWhenClosed = false
            // Above the layer of the menu bar that contains the items.
            level = .statusBar
            collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            let view = ContentView(frame: CGRect(origin: .zero, size: frame.size))
            view.onClick = onClick
            view.wantsLayer = true
            contentLayer.frame = view.bounds
            contentLayer.contentsGravity = .resize
            contentLayer.actions = ["contents": NSNull()]
            view.layer?.addSublayer(contentLayer)
            contentView = view
        }

        override var canBecomeKey: Bool {
            false
        }

        /// Shows the given image, optionally fading from the current image.
        func show(_ image: CGImage, fadeDuration: TimeInterval) {
            displayedImage = image
            if fadeDuration > 0 {
                let transition = CATransition()
                transition.type = .fade
                transition.duration = fadeDuration
                contentLayer.add(transition, forKey: "contents")
            }
            contentLayer.contents = image
        }
    }

    /// The menu bar of a display, captured at a point in time.
    private struct MenuBarCapture {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let image: CGImage

        /// The menu bar window, which only contains the background of the menu
        /// bar, without the items.
        private let backgroundWindowID: CGWindowID

        var scale: CGFloat {
            CGFloat(image.width) / max(frame.width, 1)
        }

        init?(displayID: CGDirectDisplayID) {
            // The menu bar window only contains the background of the menu bar.
            // The items are drawn by the system's agent in a separate window for
            // each display, as they look on that display (for example, dimmed on
            // inactive displays), so the two are captured together.
            guard let window = WindowInfo.getMenuBarWindow(for: displayID) else {
                return nil
            }
            var windowIDs = [window.windowID]
            if let itemsWindow = HostedMenuBar.menuBarAgentLayerWindow(for: displayID) {
                windowIDs.insert(itemsWindow.windowID, at: 0)
            }
            guard let image = ScreenCapture.captureWindows(
                windowIDs,
                screenBounds: window.frame,
                option: [.boundsIgnoreFraming, .bestResolution]
            ) else {
                return nil
            }
            self.displayID = displayID
            self.frame = window.frame
            self.image = image
            self.backgroundWindowID = window.windowID
        }

        /// Returns an image of the background of the menu bar within the given
        /// frame, without the items, matching the captured image.
        func background(in rect: CGRect) -> CGImage? {
            guard
                let background = ScreenCapture.captureWindows(
                    [backgroundWindowID],
                    screenBounds: frame,
                    option: [.boundsIgnoreFraming, .bestResolution]
                ),
                background.width == image.width,
                background.height == image.height
            else {
                return nil
            }
            return background.cropping(to: pixelRect(for: rect))
        }

        /// Returns the given frame, in Core Graphics screen coordinates, converted
        /// to the pixel coordinates of the captured image.
        func pixelRect(for rect: CGRect) -> CGRect {
            CGRect(
                x: (rect.minX - frame.minX) * scale,
                y: 0,
                width: rect.width * scale,
                height: CGFloat(image.height)
            ).integral
        }

        /// Returns the part of the image within the given frame, with the given
        /// frames erased.
        func image(in rect: CGRect, erasing erasedRects: [CGRect]) -> CGImage? {
            let pixelRect = pixelRect(for: rect)
            let erased = erasedRects.compactMap { erasedRect -> CGRect? in
                let pixels = self.pixelRect(for: erasedRect).intersection(pixelRect)
                return pixels.isNull ? nil : pixels.offsetBy(dx: -pixelRect.minX, dy: 0)
            }
            guard let cropped = image.cropping(to: pixelRect) else {
                return nil
            }
            guard !erased.isEmpty else {
                return cropped
            }
            return HostedMenuBarCurtain.erasing(erased, in: cropped, background: background(in: rect))
        }
    }

    // MARK: Properties

    /// Called when the user clicks the cover of the system's overflow indicator.
    var onOverflowIndicatorClick: (() -> Void)?

    /// The panels that cover the menu bar during a transition, keyed by display.
    private var panels = [CGDirectDisplayID: Panel]()

    /// The panels that cover the system's overflow indicators.
    private var indicatorPanels = [Panel]()

    /// The frames that the current transition panels cover, keyed by display.
    private var coveredRegions = [CGDirectDisplayID: CGRect]()

    /// The most recent layout of the menu bar of each display.
    private var layouts = [CGDirectDisplayID: DisplayLayout]()

    /// A Boolean value that indicates whether the layouts are being refreshed.
    private var isRefreshingLayouts = false

    /// Images of the items of each display, remembered while they were shown.
    private var strips = [StripKey: Strip]()

    /// The task that removes the transition panels once the menu bar has settled.
    private var removalTask: Task<Void, Never>?

    /// A Boolean value that indicates whether a section is hidden once the current
    /// transition completes.
    private var isSectionHiddenAfterTransition = true

    /// The duration of the fade when items appear or disappear.
    private let itemFadeDuration: TimeInterval = 0.12

    /// A Boolean value that indicates whether a transition is being covered.
    var isCovering: Bool {
        !panels.isEmpty
    }

    // MARK: Layouts

    /// Refreshes the layouts of the menu bars of the displays in the background.
    func refreshLayouts() async {
        guard !isRefreshingLayouts else {
            return
        }
        isRefreshingLayouts = true
        defer {
            isRefreshingLayouts = false
        }
        let layouts = await Task.detached(priority: .userInitiated) {
            Self.queryDisplayLayouts()
        }.value
        self.layouts = Dictionary(layouts.map { ($0.displayID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Returns the layout of the menu bar of each display, as reported by the
    /// system.
    ///
    /// The system's agent has a window for each display, with an element for each
    /// item that is laid out on that display. This must not be called from the
    /// main thread, as the elements of Ice's own items are queried from Ice.
    private nonisolated static func queryDisplayLayouts() -> [DisplayLayout] {
        guard let agent = NSRunningApplication.runningApplications(
            withBundleIdentifier: HostedMenuBar.menuBarAgentBundleIdentifier
        ).first else {
            return []
        }
        let agentPID = agent.processIdentifier
        let application = AXUIElementCreateApplication(agentPID)
        AXUIElementSetMessagingTimeout(application, 0.25)

        func children(of element: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
            return value as? [AXUIElement] ?? []
        }

        var layouts = [DisplayLayout]()
        for window in children(of: application) {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role)
            guard
                (role as? String) == kAXWindowRole,
                let windowFrame = axFrame(of: window)
            else {
                continue
            }
            var displayID = CGDirectDisplayID(0)
            var count: UInt32 = 0
            let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
            guard
                CGGetDisplaysWithPoint(center, 1, &displayID, &count) == .success,
                count > 0
            else {
                continue
            }
            var items = [LaidOutItem]()
            for element in children(of: window) {
                var identifier: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &identifier)
                guard
                    (identifier as? String) != "menu-bar-overflow-indicator",
                    let frame = axFrame(of: element),
                    frame.width > 0
                else {
                    continue
                }
                // The element contains the item's own element, which belongs to
                // the item's owner, or one of the agent's own elements.
                var ownerPID = agentPID
                if let child = children(of: element).first {
                    AXUIElementGetPid(child, &ownerPID)
                }
                items.append(LaidOutItem(frame: frame, ownerPID: ownerPID))
            }
            items.sort { $0.frame.minX < $1.frame.minX }
            let bounds = CGDisplayBounds(displayID)
            layouts.append(DisplayLayout(
                displayID: displayID,
                menuEndX: applicationMenuMaxX(for: bounds),
                items: items
            ))
        }
        return layouts
    }

    /// Returns the minimum x coordinate where items can be laid out on the given
    /// screen, to the right of the application menus and the notch.
    private func itemAreaMinX(on screen: NSScreen, layout: DisplayLayout) -> CGFloat {
        let bounds = CGDisplayBounds(screen.displayID)
        var minX = layout.menuEndX ?? bounds.minX
        if screen.auxiliaryTopLeftArea != nil, let rightArea = screen.auxiliaryTopRightArea {
            minX = max(minX, rightArea.minX)
        }
        return max(minX, bounds.minX) + 4
    }

    /// Remembers how the items of each display look while the hidden section is
    /// shown, so that they can be shown in place the next time.
    ///
    /// - Parameters:
    ///   - trailingOwnItemCount: The number of Ice's items to the right of the
    ///     hidden section's divider.
    ///   - includesAlwaysHiddenSection: A Boolean value that indicates whether
    ///     the always-hidden section is also shown.
    ///   - showsSectionDividers: A Boolean value that indicates whether the
    ///     section dividers are drawn in the menu bar. If they aren't, Ice's own
    ///     items are left out of the image, as they only take up space.
    func rememberShownItems(
        trailingOwnItemCount: Int,
        includesAlwaysHiddenSection: Bool,
        showsSectionDividers: Bool
    ) async {
        // The items keep moving for a while after they are shown, so wait for
        // the layouts to stop changing.
        var previousFrames: [CGDirectDisplayID: [CGRect]]?
        var isStable = false
        for _ in 0..<8 {
            guard !isCovering else {
                return
            }
            let layouts = await Task.detached(priority: .userInitiated) {
                Self.queryDisplayLayouts()
            }.value
            self.layouts = Dictionary(layouts.map { ($0.displayID, $0) }, uniquingKeysWith: { first, _ in first })
            let frames = self.layouts.mapValues { $0.items.map { $0.frame } }
            if frames == previousFrames {
                isStable = true
                break
            }
            previousFrames = frames
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard isStable, !isCovering else {
            return
        }
        let indicatorFrames = Self.overflowIndicatorFrames()
        for screen in NSScreen.screens {
            let displayID = screen.displayID
            let key = StripKey(displayID: displayID, includesAlwaysHiddenSection: includesAlwaysHiddenSection)
            guard
                let layout = layouts[displayID],
                let anchorX = layout.anchorX(trailingOwnItemCount: trailingOwnItemCount),
                let itemsMinX = layout.shownItemsMinX(trailingOwnItemCount: trailingOwnItemCount)
            else {
                continue
            }
            let minX = max(itemsMinX - 4, itemAreaMinX(on: screen, layout: layout))
            let itemFrames = layout.items.map { $0.frame }
            guard anchorX - minX > 4 else {
                continue
            }
            var erasedFrames = indicatorFrames
            if !showsSectionDividers {
                let ownPID = ProcessInfo.processInfo.processIdentifier
                erasedFrames += layout.items.lazy
                    .filter { $0.ownerPID == ownPID && $0.frame.maxX <= anchorX }
                    .map { $0.frame }
            }
            // Items can change how they look without moving, so the image is
            // captured again after a while even if nothing has moved.
            if
                let strip = strips[key],
                strip.itemFrames == itemFrames,
                Date.now.timeIntervalSince(strip.date) < 30
            {
                continue
            }
            // The system reports the final frames of the items right away, while
            // it is still animating them, so wait for the image to stop changing.
            var previousImage: CGImage?
            for _ in 0..<10 {
                guard
                    !isCovering,
                    let capture = MenuBarCapture(displayID: displayID)
                else {
                    return
                }
                let rect = CGRect(x: minX, y: capture.frame.minY, width: anchorX - minX, height: capture.frame.height)
                guard let image = capture.image(in: rect, erasing: erasedFrames) else {
                    break
                }
                if let previousImage, Self.maximumColumnDifference(previousImage, image) < 0.01 {
                    strips[key] = Strip(image: image, width: rect.width, itemFrames: itemFrames, date: .now)
                    break
                }
                previousImage = image
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    // MARK: Transitions

    /// Covers the menu bar of each display while the hidden items are shown or
    /// hidden.
    ///
    /// - Parameters:
    ///   - isShowing: A Boolean value that indicates whether the items are shown.
    ///   - trailingOwnItemCount: The number of Ice's items to the right of the
    ///     hidden section's divider.
    ///   - includesAlwaysHiddenSection: A Boolean value that indicates whether
    ///     the always-hidden section is shown along with the hidden section.
    ///   - isSectionHiddenAfterwards: A Boolean value that indicates whether a
    ///     section is hidden once the transition completes.
    func cover(
        isShowing: Bool,
        trailingOwnItemCount: Int,
        includesAlwaysHiddenSection: Bool,
        isSectionHiddenAfterwards: Bool
    ) {
        isSectionHiddenAfterTransition = isSectionHiddenAfterwards
        let indicatorFrames = Self.overflowIndicatorFrames()
        var isCoveringAnyDisplay = false

        for screen in NSScreen.screens {
            let displayID = screen.displayID
            let key = StripKey(displayID: displayID, includesAlwaysHiddenSection: includesAlwaysHiddenSection)
            guard
                let layout = layouts[displayID],
                let capture = MenuBarCapture(displayID: displayID)
            else {
                continue
            }

            // The visible items don't move, so a transition that interrupts
            // another one keeps its anchor.
            let existingRegion = coveredRegions[displayID]
            guard let anchorX = existingRegion?.maxX ?? layout.anchorX(trailingOwnItemCount: trailingOwnItemCount) else {
                continue
            }

            // Items slide across the whole space between the application menus
            // (or the notch) and the visible items while the system animates, so
            // cover all of it.
            let minX = itemAreaMinX(on: screen, layout: layout)
            let region = CGRect(x: minX, y: capture.frame.minY, width: anchorX - minX, height: capture.frame.height)
            guard region.width > 8 else {
                continue
            }
            let strip = strips[key]

            // What the user currently sees: the image on the existing curtain, if
            // it covers the same region, or the menu bar itself.
            let existingPanel = panels[displayID]
            let startImage: CGImage
            if
                let existingPanel,
                existingRegion == region,
                let displayedImage = existingPanel.displayedImage
            {
                startImage = displayedImage
            } else if isShowing && strip == nil {
                // Nothing is known about how the items look on this display.
                continue
            } else if let image = capture.image(in: region, erasing: indicatorFrames) {
                startImage = image
            } else {
                continue
            }

            // The covered part of the menu bar without any items.
            let background = capture.background(in: region).flatMap { background in
                background.width == startImage.width && background.height == startImage.height ? background : nil
            }

            let targetImage: CGImage?
            if isShowing {
                guard let strip else {
                    continue
                }
                // The items are drawn over the background, ending at the anchor.
                targetImage = Self.drawing(
                    strip.image,
                    onto: background ?? startImage,
                    atX: (anchorX - strip.width - region.minX) * capture.scale
                )
            } else {
                // Once the items are hidden, nothing is left in the covered part
                // of the menu bar but its background.
                if let background {
                    targetImage = background
                } else {
                    targetImage = Self.approximatelyErasingItems(
                        in: startImage,
                        region: region,
                        anchorX: anchorX,
                        itemsMinX: layout.shownItemsMinX(trailingOwnItemCount: trailingOwnItemCount),
                        stripWidth: strip?.width,
                        scale: capture.scale
                    )
                }
            }

            let panel: Panel
            if let existingPanel, existingRegion == region {
                panel = existingPanel
            } else {
                existingPanel?.orderOut(nil)
                panel = Panel(frame: Self.appKitFrame(for: region), onClick: nil)
                panel.show(startImage, fadeDuration: 0)
                panel.orderFrontRegardless()
                panels[displayID] = panel
                coveredRegions[displayID] = region
            }
            if let targetImage {
                panel.show(targetImage, fadeDuration: itemFadeDuration)
            }
            isCoveringAnyDisplay = true
        }

        guard isCoveringAnyDisplay else {
            return
        }
        // The transition panels also cover the overflow indicators.
        removeIndicatorPanels()
        scheduleRemoval()
    }

    /// Removes the transition panels immediately.
    func uncover() {
        removalTask?.cancel()
        removalTask = nil
        for panel in panels.values {
            panel.orderOut(nil)
        }
        panels.removeAll()
        coveredRegions.removeAll()
    }

    /// Removes the transition panels once the menu bar matches them.
    private func scheduleRemoval() {
        removalTask?.cancel()
        removalTask = Task { [weak self] in
            // The system needs at least this long to animate a layout change.
            try? await Task.sleep(for: .milliseconds(500))
            let deadline = Date.now.addingTimeInterval(2)
            while !Task.isCancelled, Date.now < deadline {
                guard let self else {
                    return
                }
                if menuBarMatchesPanels() {
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, let self else {
                return
            }
            await revealMenuBar()
        }
    }

    /// Returns a Boolean value that indicates whether the menu bar currently looks
    /// like the transition panels.
    private func menuBarMatchesPanels() -> Bool {
        let indicatorFrames = Self.overflowIndicatorFrames()
        for (displayID, panel) in panels {
            guard
                let region = coveredRegions[displayID],
                let expected = panel.displayedImage,
                let capture = MenuBarCapture(displayID: displayID),
                let actual = capture.image(in: region, erasing: indicatorFrames)
            else {
                continue
            }
            if Self.maximumColumnDifference(expected, actual) > 0.06 {
                return false
            }
        }
        return true
    }

    /// Replaces the transition panels with the actual menu bar, then removes them.
    private func revealMenuBar() async {
        // Cover the overflow indicators before the transition panels go away.
        updateOverflowIndicatorCovers(isSectionHidden: isSectionHiddenAfterTransition, force: true)
        let indicatorFrames = Self.overflowIndicatorFrames()
        for (displayID, panel) in panels {
            guard
                let region = coveredRegions[displayID],
                let capture = MenuBarCapture(displayID: displayID),
                let image = capture.image(in: region, erasing: indicatorFrames)
            else {
                continue
            }
            panel.show(image, fadeDuration: 0.1)
        }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else {
            return
        }
        uncover()
        await refreshLayouts()
    }

    /// Returns the given image of the covered part of a menu bar with the items
    /// to the left of the anchor erased, approximating the background.
    private static func approximatelyErasingItems(
        in image: CGImage,
        region: CGRect,
        anchorX: CGFloat,
        itemsMinX: CGFloat?,
        stripWidth: CGFloat?,
        scale: CGFloat
    ) -> CGImage? {
        var minX = itemsMinX.map { $0 - 4 } ?? anchorX
        if let stripWidth {
            minX = min(minX, anchorX - stripWidth)
        }
        minX = max(minX, region.minX + 1)
        let erased = CGRect(
            x: (minX - region.minX) * scale,
            y: 0,
            width: (anchorX - minX) * scale,
            height: CGFloat(image.height)
        ).integral
        return erasing([erased], in: image, background: nil)
    }

    // MARK: Overflow Indicator

    /// Covers the system's overflow indicators while a section is hidden, and
    /// removes the covers otherwise.
    ///
    /// - Parameters:
    ///   - isSectionHidden: A Boolean value that indicates whether a section of
    ///     Ice is currently hidden.
    ///   - force: A Boolean value that indicates whether to update the covers even
    ///     while a transition is being covered.
    func updateOverflowIndicatorCovers(isSectionHidden: Bool, force: Bool = false) {
        guard isSectionHidden else {
            removeIndicatorPanels()
            return
        }
        // The transition panels already cover the indicators.
        guard force || !isCovering else {
            return
        }
        // The system can report the same indicator more than once.
        var seenFrames = Set<String>()
        let coverFrames = Self.overflowIndicatorFrames().compactMap { frame in
            coverFrame(for: CGRect(x: frame.minX - 2, y: frame.minY, width: frame.width + 4, height: frame.height))
        }.filter { seenFrames.insert(NSStringFromRect($0)).inserted }
        let existingFrames = indicatorPanels.map { Self.coreGraphicsFrame(for: $0.frame) }
        guard Set(existingFrames.map(NSStringFromRect)) != Set(coverFrames.map(NSStringFromRect)) else {
            return
        }
        removeIndicatorPanels()
        for coverFrame in coverFrames {
            guard
                let screen = NSScreen.screens.first(where: { CGDisplayBounds($0.displayID).intersects(coverFrame) }),
                let capture = MenuBarCapture(displayID: screen.displayID)
            else {
                continue
            }
            // Erase the indicator from a slightly larger part of the menu bar, so
            // that the edges blend with the surrounding background.
            let sampleFrame = coverFrame.insetBy(dx: -3, dy: 0)
            guard
                let sample = capture.image(in: sampleFrame, erasing: [coverFrame]),
                let image = sample.cropping(to: CGRect(
                    x: (coverFrame.minX - sampleFrame.minX) * capture.scale,
                    y: 0,
                    width: coverFrame.width * capture.scale,
                    height: CGFloat(sample.height)
                ).integral)
            else {
                continue
            }
            let panel = Panel(frame: Self.appKitFrame(for: coverFrame)) { [weak self] in
                self?.onOverflowIndicatorClick?()
            }
            panel.show(image, fadeDuration: 0)
            panel.orderFrontRegardless()
            indicatorPanels.append(panel)
        }
    }

    /// Returns the frame that covers the overflow indicator at the given frame,
    /// spanning the full height of its menu bar.
    private func coverFrame(for frame: CGRect) -> CGRect? {
        guard
            let screen = NSScreen.screens.first(where: { CGDisplayBounds($0.displayID).intersects(frame) }),
            let window = WindowInfo.getMenuBarWindow(for: screen.displayID)
        else {
            return nil
        }
        return CGRect(x: frame.minX, y: window.frame.minY, width: frame.width, height: window.frame.height)
    }

    private func removeIndicatorPanels() {
        for panel in indicatorPanels {
            panel.orderOut(nil)
        }
        indicatorPanels.removeAll()
    }

    /// Returns the frames of the system's overflow indicators that reveal hidden
    /// items, in Core Graphics screen coordinates.
    static func overflowIndicatorFrames() -> [CGRect] {
        guard let agent = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == HostedMenuBar.menuBarAgentBundleIdentifier
        }) else {
            return []
        }
        let application = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.1)

        func children(of element: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
            return value as? [AXUIElement] ?? []
        }

        var frames = [CGRect]()
        for window in children(of: application) {
            for element in children(of: window) {
                var identifier: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &identifier)
                guard
                    (identifier as? String) == "menu-bar-overflow-indicator",
                    let frame = axFrame(of: element)
                else {
                    continue
                }
                frames.append(frame)
            }
        }
        return frames
    }

    private nonisolated static func axFrame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
            AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
            let positionValue,
            let sizeValue,
            CFGetTypeID(positionValue) == AXValueGetTypeID(),
            CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        // swiftlint:disable force_cast
        AXValueGetValue(positionValue as! AXValue, .cgPoint, &position)
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        // swiftlint:enable force_cast
        return CGRect(origin: position, size: size)
    }

    /// Returns the maximum x coordinate of the application menus in the menu bar
    /// of the display with the given bounds.
    private nonisolated static func applicationMenuMaxX(for displayBounds: CGRect) -> CGFloat? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.1)
        var menuBar: AXUIElement?
        guard
            AXUIElementCopyElementAtPosition(systemWide, Float(displayBounds.minX + 5), Float(displayBounds.minY + 5), &menuBar) == .success,
            let menuBar
        else {
            return nil
        }
        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &children)
        let maxX = (children as? [AXUIElement] ?? [])
            .compactMap { axFrame(of: $0) }
            .filter { $0.minY < displayBounds.minY + 40 && $0.width > 0 }
            .map { $0.maxX }
            .max()
        return maxX
    }

    // MARK: Image Helpers

    /// The RGBA pixels of an image, in memory that the bitmap owns.
    private struct Bitmap {
        let width: Int
        let height: Int
        var pixels: [UInt8]

        private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        private static let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        init?(_ image: CGImage) {
            let width = image.width
            let height = image.height
            guard width > 0, height > 0 else {
                return nil
            }
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let isDrawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: Self.colorSpace,
                    bitmapInfo: Self.bitmapInfo
                ) else {
                    return false
                }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard isDrawn else {
                return nil
            }
            self.width = width
            self.height = height
            self.pixels = pixels
        }

        func makeImage() -> CGImage? {
            guard let provider = CGDataProvider(data: Data(pixels) as CFData) else {
                return nil
            }
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: Self.colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        }
    }

    /// Returns a copy of the given image with the given rectangles, in pixel
    /// coordinates, replaced by the background of the menu bar.
    ///
    /// - Parameters:
    ///   - rects: The rectangles to erase, spanning the full height of the image.
    ///   - image: The image to erase the rectangles from.
    ///   - background: An image of the background of the menu bar, without the
    ///     items, of the same size as `image`. If it is `nil`, the rectangles are
    ///     filled with an approximation of the background.
    nonisolated static func erasing(_ rects: [CGRect], in image: CGImage, background: CGImage?) -> CGImage? {
        guard
            let background,
            background.width == image.width,
            background.height == image.height,
            let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else {
            return approximatelyErasing(rects, in: image)
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: bounds)
        context.clip(to: rects.map { CGRect(x: $0.minX, y: 0, width: $0.width, height: bounds.height) })
        context.setBlendMode(.copy)
        context.draw(background, in: bounds)
        return context.makeImage()
    }

    /// Returns a copy of the given image with the given rectangles, in pixel
    /// coordinates, replaced by an approximation of the background around them.
    ///
    /// The background of the menu bar is a heavily blurred wallpaper, so each row
    /// of a rectangle is filled with a gradient between the pixels on its left and
    /// right edges.
    private nonisolated static func approximatelyErasing(_ rects: [CGRect], in image: CGImage) -> CGImage? {
        guard var bitmap = Bitmap(image) else {
            return nil
        }
        let width = bitmap.width
        let height = bitmap.height
        for rect in rects {
            let minX = max(Int(rect.minX), 0)
            let maxX = min(Int(rect.maxX), width)
            guard minX < maxX else {
                continue
            }
            let leftX = minX > 0 ? minX - 1 : maxX
            let rightX = maxX < width ? maxX : minX - 1
            guard leftX >= 0, leftX < width, rightX >= 0, rightX < width else {
                continue
            }
            for y in 0..<height {
                let row = y * width * 4
                for x in minX..<maxX {
                    let t = Double(x - minX + 1) / Double(maxX - minX + 1)
                    for c in 0..<4 {
                        let left = Double(bitmap.pixels[row + leftX * 4 + c])
                        let right = Double(bitmap.pixels[row + rightX * 4 + c])
                        bitmap.pixels[row + x * 4 + c] = UInt8((left + (right - left) * t).rounded())
                    }
                }
            }
        }
        return bitmap.makeImage()
    }

    /// Returns the largest average difference between the corresponding columns of
    /// the given images, from 0 to 1, computed over narrow vertical strips.
    nonisolated static func maximumColumnDifference(_ a: CGImage, _ b: CGImage) -> Double {
        guard
            a.width == b.width,
            a.height == b.height,
            let bitmapA = Bitmap(a),
            let bitmapB = Bitmap(b)
        else {
            return 1
        }
        let width = bitmapA.width
        let height = bitmapA.height
        let stripWidth = 6
        var maximum = 0.0
        bitmapA.pixels.withUnsafeBufferPointer { pixelsA in
            bitmapB.pixels.withUnsafeBufferPointer { pixelsB in
                var x = 0
                while x < width {
                    let end = min(x + stripWidth, width)
                    var total = 0
                    for y in 0..<height {
                        let row = y * width * 4
                        for column in x..<end {
                            let index = row + column * 4
                            for c in 0..<3 {
                                total += abs(Int(pixelsA[index + c]) - Int(pixelsB[index + c]))
                            }
                        }
                    }
                    let average = Double(total) / Double((end - x) * height * 3 * 255)
                    maximum = max(maximum, average)
                    x = end
                }
            }
        }
        return maximum
    }

    /// Returns an image of the given image drawn onto another image, at the given
    /// x coordinate, in pixels.
    private nonisolated static func drawing(_ strip: CGImage, onto image: CGImage, atX x: CGFloat) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(strip, in: CGRect(x: x.rounded(), y: 0, width: CGFloat(strip.width), height: CGFloat(image.height)))
        return context.makeImage()
    }

    /// Converts a frame in Core Graphics screen coordinates to AppKit coordinates.
    private static func appKitFrame(for frame: CGRect) -> CGRect {
        guard let primaryScreen = NSScreen.screens.first else {
            return frame
        }
        var result = frame
        result.origin.y = primaryScreen.frame.maxY - frame.maxY
        return result
    }

    /// Converts a frame in AppKit screen coordinates to Core Graphics coordinates.
    private static func coreGraphicsFrame(for frame: CGRect) -> CGRect {
        appKitFrame(for: frame)
    }
}
