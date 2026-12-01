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
/// **Overflow indicator.** The items that Ice hides are pushed into the system's
/// overflow, and the system may show its own button for revealing them, which
/// doesn't know about Ice's sections. While a section is hidden, Ice covers that
/// button with the background of the menu bar, and treats a click on it as a
/// request to show the hidden section.
@MainActor
final class HostedMenuBarCurtain {
    /// An item to draw on the curtain.
    struct Item {
        /// The info of the item.
        let info: MenuBarItemInfo
        /// The expected frame of the item on the main display, in Core Graphics
        /// screen coordinates.
        let frame: CGRect
        /// The image of the item.
        let image: CGImage
    }

    /// A transition that the curtain covers.
    enum Transition {
        /// The given items will appear at the given frames.
        case show([Item])
        /// The items with the given frames will disappear.
        case hide([CGRect])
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

        var scale: CGFloat {
            CGFloat(image.width) / max(frame.width, 1)
        }

        init?(displayID: CGDirectDisplayID) {
            guard
                let window = WindowInfo.getMenuBarWindow(for: displayID),
                let image = ScreenCapture.captureWindow(window.windowID, option: [.boundsIgnoreFraming, .bestResolution])
            else {
                return nil
            }
            self.displayID = displayID
            self.frame = window.frame
            self.image = image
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
            return erased.isEmpty ? cropped : HostedMenuBarCurtain.erasing(erased, in: cropped)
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

    /// The frames of the items that change in the current transition, on the
    /// main display.
    private var changedFrames = [CGRect]()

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

    // MARK: Transitions

    /// Covers the menu bar for the given transition.
    ///
    /// - Parameters:
    ///   - transition: The transition to cover.
    ///   - anchorX: The minimum x coordinate of the leftmost item that is not
    ///     affected by the transition, on the main display.
    ///   - menuEndX: The maximum x coordinate of the application menus, on the
    ///     main display, if known.
    func cover(_ transition: Transition, anchorX: CGFloat, menuEndX: CGFloat?, isSectionHiddenAfterwards: Bool) {
        isSectionHiddenAfterTransition = isSectionHiddenAfterwards
        guard let mainDisplayBounds = NSScreen.screens.first.map({ CGDisplayBounds($0.displayID) }) else {
            return
        }

        let frames: [CGRect] = switch transition {
        case .show(let items): items.map { $0.frame }
        case .hide(let frames): frames
        }
        guard let minItemX = frames.map({ $0.minX }).min(), minItemX < anchorX else {
            return
        }
        changedFrames = frames

        // Items slide across the whole space between the application menus and
        // the visible items while the system animates, so cover all of it. Each
        // display shows the same items in the same order, at the same distances
        // from the right edge of the screen, and the same application menus.
        let menuEnd = menuEndX ?? Self.applicationMenuMaxX(for: mainDisplayBounds) ?? mainDisplayBounds.minX
        let leftInset = min(menuEnd - mainDisplayBounds.minX, minItemX - mainDisplayBounds.minX - 12) + 4
        let rightInset = mainDisplayBounds.maxX - anchorX
        let indicatorFrames = Self.overflowIndicatorFrames()

        for screen in NSScreen.screens {
            let displayID = screen.displayID
            guard let capture = MenuBarCapture(displayID: displayID) else {
                continue
            }
            let barFrame = capture.frame
            let xOffset = barFrame.maxX - mainDisplayBounds.maxX
            let region = CGRect(
                x: barFrame.minX + max(leftInset, 0),
                y: barFrame.minY,
                width: (barFrame.maxX - rightInset) - (barFrame.minX + max(leftInset, 0)),
                height: barFrame.height
            )
            guard region.width > 0 else {
                continue
            }

            // What the user currently sees: the image on the existing curtain, if
            // it covers the same region, or the menu bar itself.
            let existingPanel = panels[displayID]
            let startImage: CGImage
            if
                let existingPanel,
                coveredRegions[displayID] == region,
                let displayedImage = existingPanel.displayedImage
            {
                startImage = displayedImage
            } else if let image = capture.image(in: region, erasing: indicatorFrames) {
                startImage = image
            } else {
                continue
            }

            let targetImage: CGImage?
            switch transition {
            case .show(let items):
                targetImage = Self.drawing(
                    items.map { Item(info: $0.info, frame: $0.frame.offsetBy(dx: xOffset, dy: 0), image: $0.image) },
                    onto: startImage,
                    region: region,
                    scale: capture.scale,
                    isActiveDisplay: screen == NSScreen.main
                )
            case .hide(let frames):
                // The items disappear from a blank part of the menu bar.
                let erased = frames.map { frame in
                    CGRect(
                        x: (frame.minX + xOffset - region.minX - 2) * capture.scale,
                        y: 0,
                        width: (frame.width + 4) * capture.scale,
                        height: CGFloat(startImage.height)
                    ).integral
                }
                targetImage = Self.erasing(erased, in: startImage)
            }

            let panel: Panel
            if let existingPanel, coveredRegions[displayID] == region {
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
        let coverFrames = Self.overflowIndicatorFrames().compactMap { frame in
            coverFrame(for: CGRect(x: frame.minX - 2, y: frame.minY, width: frame.width + 4, height: frame.height))
        }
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
    private static func applicationMenuMaxX(for displayBounds: CGRect) -> CGFloat? {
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

    /// Returns an RGBA bitmap of the given image.
    private nonisolated static func bitmap(of image: CGImage) -> (context: CGContext, data: UnsafeMutablePointer<UInt8>)? {
        guard
            let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let data = context.data?.assumingMemoryBound(to: UInt8.self)
        else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (context, data)
    }

    /// Returns a copy of the given image with the given rectangles, in pixel
    /// coordinates, replaced by the background around them.
    ///
    /// The background of the menu bar is a heavily blurred wallpaper, so each row
    /// of a rectangle is filled with a gradient between the pixels on its left and
    /// right edges.
    nonisolated static func erasing(_ rects: [CGRect], in image: CGImage) -> CGImage? {
        guard let (context, data) = bitmap(of: image) else {
            return nil
        }
        let width = image.width
        let height = image.height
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
                        let left = Double(data[row + leftX * 4 + c])
                        let right = Double(data[row + rightX * 4 + c])
                        data[row + x * 4 + c] = UInt8((left + (right - left) * t).rounded())
                    }
                }
            }
        }
        return context.makeImage()
    }

    /// Returns the largest average difference between the corresponding columns of
    /// the given images, from 0 to 1, computed over narrow vertical strips.
    nonisolated static func maximumColumnDifference(_ a: CGImage, _ b: CGImage) -> Double {
        guard
            a.width == b.width,
            a.height == b.height,
            let (contextA, dataA) = bitmap(of: a),
            let (contextB, dataB) = bitmap(of: b)
        else {
            return 1
        }
        // The contexts own the memory that the data points to.
        defer {
            withExtendedLifetime(contextA) { }
            withExtendedLifetime(contextB) { }
        }
        let width = a.width
        let height = a.height
        let stripWidth = 6
        var maximum = 0.0
        var x = 0
        while x < width {
            let end = min(x + stripWidth, width)
            var total = 0.0
            for y in 0..<height {
                let row = y * width * 4
                for column in x..<end {
                    for c in 0..<3 {
                        total += abs(Double(dataA[row + column * 4 + c]) - Double(dataB[row + column * 4 + c]))
                    }
                }
            }
            let average = total / Double((end - x) * height * 3 * 255)
            maximum = max(maximum, average)
            x = end
        }
        return maximum
    }

    /// Returns an image of the given items drawn onto the given image.
    private nonisolated static func drawing(
        _ items: [Item],
        onto image: CGImage,
        region: CGRect,
        scale: CGFloat,
        isActiveDisplay: Bool
    ) -> CGImage? {
        guard let (context, _) = bitmap(of: image) else {
            return nil
        }
        let height = CGFloat(image.height)
        // Menu bars of inactive displays draw their items dimmed.
        context.setAlpha(isActiveDisplay ? 1 : 0.5)
        for item in items {
            let x = (item.frame.minX - region.minX) * scale
            let width = item.frame.width * scale
            let itemHeight = min(CGFloat(item.image.height), height)
            let rect = CGRect(x: x, y: (height - itemHeight) / 2, width: width, height: itemHeight)
            context.draw(item.image, in: rect)
        }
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
