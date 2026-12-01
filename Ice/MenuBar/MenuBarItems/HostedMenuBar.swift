//
//  HostedMenuBar.swift
//  Ice
//

import Cocoa

// MARK: - HostedMenuBar

/// Support for the menu bar architecture introduced in macOS 27.
///
/// Starting with macOS 27, menu bar items are no longer backed by individual
/// windows. They are hosted and composited by the `MenuBarAgent` process, and
/// the window identifiers of status items are no longer valid. As a result, the
/// window based APIs that Ice previously relied on to discover, capture, and move
/// menu bar items no longer work. This type provides the replacements:
///
/// - Items are discovered through the Accessibility API. Only the items that are
///   currently laid out in the menu bar are exposed, so items that are hidden
///   must be remembered from a time when they were visible.
/// - Each discovered item is assigned a stable, synthetic window identifier, so
///   that the rest of the app can keep referring to items by window identifier.
/// - Item images are captured from the transparent layer window that belongs to
///   the `MenuBarAgent` process.
/// - Items are moved by posting Command-drag events at their on-screen location.
/// - The system drops any status item whose length exceeds half of the screen's
///   width, so expanded control items are capped, and an additional "spacer" item
///   is used to push hidden items past the edge of the screen.
enum HostedMenuBar {
    /// A Boolean value that indicates whether the current system hosts menu bar
    /// items in the `MenuBarAgent` process.
    static let isActive = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27

    /// The bundle identifier of the process that hosts menu bar items.
    static let menuBarAgentBundleIdentifier = "com.apple.MenuBarAgent"

    /// The bundle identifier of Control Center.
    static let controlCenterBundleIdentifier = "com.apple.controlcenter"

    /// The first synthetic window identifier.
    static let syntheticWindowIDBase: CGWindowID = 0xF000_0000

    /// Returns a Boolean value that indicates whether the given window identifier
    /// is a synthetic identifier that was assigned to a hosted menu bar item.
    static func isSyntheticWindowID(_ windowID: CGWindowID) -> Bool {
        isActive && windowID >= syntheticWindowIDBase
    }

    /// The maximum number of spacers that each section divider can use.
    static let maximumSpacerCount = 4

    /// The maximum length that a status item can have without being dropped from
    /// the menu bar of any screen.
    ///
    /// Each screen has its own menu bar, and the system drops any item whose
    /// window is wider than half of the screen from that screen's menu bar.
    @MainActor
    static var maximumItemLength: CGFloat {
        let width = NSScreen.screens.map { $0.frame.width }.min() ?? 1440
        // The window includes 16 points of padding, so leave a small margin.
        return max((width / 2).rounded(.down) - 20, 100)
    }

    /// The number of spacers that each section divider needs, so that, together
    /// with the divider, they can push the hidden items off the widest screen.
    @MainActor
    static var requiredSpacerCount: Int {
        let width = NSScreen.screens.map { $0.frame.width }.max() ?? 1440
        let count = Int((width / maximumItemLength).rounded(.up)) - 1
        return min(max(count, 1), maximumSpacerCount)
    }

    /// Converts a frame in AppKit screen coordinates to Core Graphics screen
    /// coordinates, where the origin is at the top left of the main display.
    @MainActor
    static func coreGraphicsFrame(fromAppKitFrame frame: CGRect) -> CGRect {
        guard let primaryScreen = NSScreen.screens.first else {
            return frame
        }
        var result = frame
        result.origin.y = primaryScreen.frame.maxY - frame.maxY
        return result
    }

    /// Returns a Boolean value that indicates whether there is a menu bar item
    /// that is owned by another process at the given location.
    ///
    /// - Parameter point: A location in Core Graphics screen coordinates.
    static func isMenuBarItem(at point: CGPoint) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.1)
        var element: AXUIElement?
        guard
            AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element) == .success,
            let element
        else {
            return false
        }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        return (subrole as? String) == "AXMenuExtra"
    }
}

// MARK: - HostedMenuBarRegistry

/// A registry of the menu bar items that are hosted by the system.
final class HostedMenuBarRegistry: @unchecked Sendable {
    /// A record for a hosted menu bar item.
    struct Record {
        /// The synthetic window identifier assigned to the item.
        let windowID: CGWindowID
        /// The namespace of the item.
        let namespace: MenuBarItemInfo.Namespace
        /// The title used to identify the item.
        let title: String
        /// The process identifier of the item's owner.
        let ownerPID: pid_t
        /// The name of the item's owner.
        let ownerName: String?
        /// The frame of the item, in Core Graphics screen coordinates.
        var frame: CGRect
        /// A Boolean value that indicates whether the item is currently laid out
        /// in the menu bar.
        var isLaidOut: Bool
        /// The accessibility element of the item, if it has one.
        var element: AXUIElement?

        /// A Boolean value that indicates whether the item is owned by Ice.
        var isOwnItem: Bool {
            ownerPID == ProcessInfo.processInfo.processIdentifier
        }

        /// The menu bar item info of the item.
        var info: MenuBarItemInfo {
            MenuBarItemInfo(namespace: namespace, title: title)
        }

        /// A window info value that represents the item.
        var windowInfo: WindowInfo {
            WindowInfo(
                hostedWindowID: windowID,
                frame: frame,
                title: title,
                ownerPID: ownerPID,
                ownerName: ownerName,
                isOnScreen: isLaidOut
            )
        }
    }

    /// The shared registry.
    static let shared = HostedMenuBarRegistry()

    /// Suffix for the titles of the spacer items that are owned by Ice.
    static let spacerTitleSuffix = "-Spacer"

    private let lock = NSRecursiveLock()
    private var windowIDsByKey = [String: CGWindowID]()
    private var nextWindowID = HostedMenuBar.syntheticWindowIDBase
    private var records = [CGWindowID: Record]()
    private var lastRefreshDate = Date.distantPast
    private var negativeCache = [pid_t: Date]()
    private var isBackgroundRefreshScheduled = false

    /// A queue for refreshing the registry in the background.
    private let refreshQueue = DispatchQueue(label: "Ice.HostedMenuBarRegistry", qos: .userInitiated)

    private init() { }

    // MARK: Accessors

    /// Returns the record for the given synthetic window identifier.
    func record(for windowID: CGWindowID) -> Record? {
        lock.lock()
        defer { lock.unlock() }
        return records[windowID]
    }

    /// Returns the record for the given item info.
    func record(for info: MenuBarItemInfo) -> Record? {
        lock.lock()
        defer { lock.unlock() }
        return records.values.first { $0.info == info }
    }

    /// Returns the synthetic window identifiers of the items that are currently
    /// laid out in the menu bar, sorted from left to right.
    ///
    /// - Parameter includeSpacers: A Boolean value that indicates whether to
    ///   include the spacer items that are owned by Ice.
    func laidOutWindowIDs(includeSpacers: Bool = false) -> [CGWindowID] {
        lock.lock()
        defer { lock.unlock() }
        return records.values
            .filter { record in
                guard record.isLaidOut else {
                    return false
                }
                if !includeSpacers && record.isOwnItem && record.title.contains(Self.spacerTitleSuffix) {
                    return false
                }
                return true
            }
            .sorted { $0.frame.minX < $1.frame.minX }
            .map { $0.windowID }
    }

    /// Returns the frame of the item with the given synthetic window identifier.
    func frame(for windowID: CGWindowID) -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        return records[windowID]?.frame
    }

    // MARK: Refresh

    /// Returns the window identifier for the given key, assigning a new one if needed.
    ///
    /// - Important: The lock must be held when calling this method.
    private func windowID(forKey key: String) -> CGWindowID {
        if let windowID = windowIDsByKey[key] {
            return windowID
        }
        let windowID = nextWindowID
        nextWindowID += 1
        windowIDsByKey[key] = windowID
        return windowID
    }

    /// Refreshes the registry on a background queue, including the items that
    /// are owned by Ice.
    ///
    /// The items that are owned by Ice can only be discovered through the
    /// Accessibility API while the main thread is free to answer the request,
    /// so callers on the main actor should prefer this method.
    ///
    /// - Parameter full: A Boolean value that indicates whether to also query the
    ///   apps that recently reported no items. Apps report no items while all of
    ///   their items are hidden, so a full refresh should be performed whenever
    ///   hidden sections become laid out.
    func refreshInBackground(full: Bool = false) async {
        await withCheckedContinuation { continuation in
            refreshQueue.async {
                self.refresh(force: true, full: full)
                continuation.resume()
            }
        }
    }

    /// Refreshes the registry in a way that is appropriate for the current thread.
    ///
    /// On the main thread, this schedules a refresh in the background if the
    /// registry is outdated, without waiting for it, so that the main thread is
    /// never blocked by unresponsive apps. On other threads, the registry is
    /// refreshed synchronously.
    func refreshIfNeeded() {
        guard Thread.isMainThread else {
            refresh()
            return
        }
        lock.lock()
        defer { lock.unlock() }
        guard
            !isBackgroundRefreshScheduled,
            Date.now.timeIntervalSince(lastRefreshDate) > 0.5
        else {
            return
        }
        isBackgroundRefreshScheduled = true
        refreshQueue.async {
            self.refresh(force: true)
            self.lock.lock()
            self.isBackgroundRefreshScheduled = false
            self.lock.unlock()
        }
    }

    /// Refreshes the registry using the Accessibility API.
    ///
    /// When called on the main thread, the items that are owned by Ice keep their
    /// previously discovered state. See ``refreshInBackground()``.
    ///
    /// - Parameters:
    ///   - force: A Boolean value that indicates whether to refresh even if the
    ///     registry was refreshed very recently.
    ///   - full: A Boolean value that indicates whether to also query the apps
    ///     that recently reported no items.
    func refresh(force: Bool = false, full: Bool = false) {
        let now = Date.now
        let negativeCache: [pid_t: Date]
        do {
            lock.lock()
            defer { lock.unlock() }
            if !force && now.timeIntervalSince(lastRefreshDate) < 0.2 {
                return
            }
            lastRefreshDate = now
            negativeCache = self.negativeCache
        }

        // Accessibility requests to Ice's own process are answered on the main
        // thread, so they can only be made from other threads.
        let includeOwnItems = !Thread.isMainThread
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = NSWorkspace.shared.runningApplications
        let controlCenterPID = runningApps.first { $0.bundleIdentifier == HostedMenuBar.controlCenterBundleIdentifier }?.processIdentifier

        struct AppEntries {
            let app: NSRunningApplication
            let entries: [Entry]
        }

        // Determine which apps to query.
        let appsToQuery = runningApps.filter { app in
            let pid = app.processIdentifier
            guard !app.isTerminated else {
                return false
            }
            if pid == ownPID {
                return includeOwnItems
            }
            let isMenuBarAgent = app.bundleIdentifier == HostedMenuBar.menuBarAgentBundleIdentifier
            if !isMenuBarAgent && app.activationPolicy == .prohibited {
                return false
            }
            if !full, let date = negativeCache[pid] {
                // Recently launched apps might not have created their items yet,
                // so check them more often.
                let isRecentlyLaunched = app.launchDate.map { now.timeIntervalSince($0) < 60 } ?? false
                let ttl: TimeInterval = isRecentlyLaunched ? 2 : 30
                if now.timeIntervalSince(date) < ttl {
                    return false
                }
            }
            return true
        }

        // Query the apps concurrently, without holding the lock, as unresponsive
        // apps can take a while to time out.
        var entriesByIndex = [[Entry]](repeating: [], count: appsToQuery.count)
        let resultsLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: appsToQuery.count) { index in
            let entries = Self.copyMenuBarItemEntries(pid: appsToQuery[index].processIdentifier)
            resultsLock.lock()
            entriesByIndex[index] = entries
            resultsLock.unlock()
        }

        var results = [AppEntries]()
        var emptyPIDs = [pid_t]()
        for (app, entries) in zip(appsToQuery, entriesByIndex) {
            if entries.isEmpty {
                if app.processIdentifier != ownPID {
                    emptyPIDs.append(app.processIdentifier)
                }
            } else {
                results.append(AppEntries(app: app, entries: entries))
            }
        }

        lock.lock()
        defer { lock.unlock() }

        // Apps with items that are currently hidden also report no items, so
        // only skip apps that have never had any items.
        let pidsWithKnownItems = Set(records.values.map { $0.ownerPID })
        for pid in emptyPIDs where !pidsWithKnownItems.contains(pid) {
            self.negativeCache[pid] = now
        }

        let menuBarHeight = results
            .first { $0.app.bundleIdentifier == HostedMenuBar.menuBarAgentBundleIdentifier }?
            .entries.map { $0.frame.height }.max() ?? NSStatusBar.system.thickness
        let displayBounds = CGDisplayBounds(CGMainDisplayID())

        var seenWindowIDs = Set<CGWindowID>()

        for result in results {
            let app = result.app
            let pid = app.processIdentifier
            let bundleIdentifier = app.bundleIdentifier
            let isMenuBarAgent = bundleIdentifier == HostedMenuBar.menuBarAgentBundleIdentifier
            let isOwnApp = pid == ownPID
            self.negativeCache[pid] = nil

            var indexForUnidentifiedItems = 0
            for entry in result.entries {
                let namespace: MenuBarItemInfo.Namespace
                let title: String
                let ownerPID: pid_t

                if isMenuBarAgent {
                    let systemInfo = Self.systemItemInfo(for: entry.identifier)
                    namespace = systemInfo.namespace
                    title = systemInfo.title
                    ownerPID = controlCenterPID ?? pid
                } else if isOwnApp {
                    // Ice's own items are identified by their autosave names.
                    guard let identifier = entry.identifier, !identifier.isEmpty else {
                        continue
                    }
                    namespace = .ice
                    title = identifier
                    ownerPID = pid
                } else {
                    namespace = MenuBarItemInfo.Namespace(bundleIdentifier)
                    if let identifier = entry.identifier, !identifier.isEmpty {
                        title = identifier
                    } else {
                        title = "Item-\(indexForUnidentifiedItems)"
                        indexForUnidentifiedItems += 1
                    }
                    ownerPID = pid
                }

                // Items that the system drops from the menu bar are still reported,
                // but with a frame that extends past the edge of the screen.
                guard
                    entry.frame.minX >= displayBounds.minX - 1,
                    entry.frame.maxX <= displayBounds.maxX + 1
                else {
                    continue
                }

                let key = "\(namespace.rawValue):\(title)"
                let windowID = windowID(forKey: key)
                seenWindowIDs.insert(windowID)

                // Normalize the frame so that it spans the full height of the
                // menu bar, matching the frames of the items' former windows.
                var frame = entry.frame
                frame.origin.y = displayBounds.minY
                frame.size.height = menuBarHeight
                if isMenuBarAgent {
                    // The frames of items that are hosted by the system don't
                    // include the padding that other items include.
                    frame = frame.insetBy(dx: -8, dy: 0)
                }

                records[windowID] = Record(
                    windowID: windowID,
                    namespace: namespace,
                    title: title,
                    ownerPID: ownerPID,
                    ownerName: isOwnApp ? Constants.displayName : app.localizedName,
                    frame: frame,
                    isLaidOut: true,
                    element: entry.element
                )
            }
        }

        // Mark items that were not seen as no longer being laid out.
        for (windowID, record) in records where !seenWindowIDs.contains(windowID) {
            if record.isOwnItem && !includeOwnItems {
                continue
            }
            records[windowID]?.isLaidOut = false
            records[windowID]?.element = nil
        }
    }

    // MARK: Accessibility Helpers

    /// An item discovered through the Accessibility API.
    private struct Entry {
        let element: AXUIElement
        let identifier: String?
        let frame: CGRect
    }

    /// Returns the menu bar items that the given process currently has laid out.
    private static func copyMenuBarItemEntries(pid: pid_t) -> [Entry] {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.15)
        guard
            let menuBar: AXUIElement = copyAttribute(appElement, "AXExtrasMenuBar"),
            let children: [AXUIElement] = copyAttribute(menuBar, kAXChildrenAttribute)
        else {
            return []
        }
        var entries = [Entry]()
        for child in children {
            guard let frame = copyFrame(child), frame.width > 0 else {
                continue
            }
            var identifier: String? = copyAttribute(child, kAXIdentifierAttribute)
            var element = child
            // Items hosted by the system are wrapped in a group.
            if
                identifier == nil,
                let role: String = copyAttribute(child, kAXRoleAttribute),
                role == kAXGroupRole,
                let grandchildren: [AXUIElement] = copyAttribute(child, kAXChildrenAttribute),
                let item = grandchildren.first
            {
                identifier = copyAttribute(item, kAXIdentifierAttribute)
                element = item
            }
            entries.append(Entry(element: element, identifier: identifier, frame: frame))
        }
        return entries
    }

    private static func copyAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? T
    }

    private static func copyFrame(_ element: AXUIElement) -> CGRect? {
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

    /// Returns the namespace and title to use for a system item with the given
    /// accessibility identifier.
    private static func systemItemInfo(for identifier: String?) -> (namespace: MenuBarItemInfo.Namespace, title: String) {
        let prefix = "com.apple.menuextra."
        guard let identifier, identifier.hasPrefix(prefix) else {
            return (.controlCenter, identifier ?? "Unknown")
        }
        let name = String(identifier.dropFirst(prefix.count))
        let knownTitles: [String: String] = [
            "clock": "Clock",
            "controlcenter": "BentoBox",
            "wifi": "WiFi",
            "battery": "Battery",
            "sound": "Sound",
            "bluetooth": "Bluetooth",
            "airdrop": "AirDrop",
            "display": "Display",
            "focusmode": "FocusModes",
            "focusmodes": "FocusModes",
            "nowplaying": "NowPlaying",
            "screenmirroring": "ScreenMirroring",
            "keyboardbrightness": "KeyboardBrightness",
            "accessibility": "AccessibilityShortcuts",
            "userswitcher": "UserSwitcher",
            "stagemanager": "StageManager",
            "musicrecognition": "MusicRecognition",
            "audiovideomodule": "AudioVideoModule",
            "facetime": "FaceTime",
            "hearing": "Hearing",
        ]
        if name == "siri" {
            return (.systemUIServer, "Siri")
        }
        if let title = knownTitles[name.lowercased()] {
            return (.controlCenter, title)
        }
        return (.controlCenter, name.prefix(1).uppercased() + name.dropFirst())
    }
}

// MARK: - Image Capture

extension HostedMenuBar {
    /// Returns the window of the `MenuBarAgent` process that contains the
    /// composited menu bar content for the given display.
    static func menuBarAgentLayerWindow(for display: CGDirectDisplayID) -> WindowInfo? {
        let displayBounds = CGDisplayBounds(display)
        return WindowInfo.getAllWindows().first { window in
            window.layer == kCGMainMenuWindowLevel &&
            window.owningApplication?.bundleIdentifier == menuBarAgentBundleIdentifier &&
            displayBounds.intersects(window.frame) &&
            window.frame.minY == displayBounds.minY
        }
    }

    /// Captures images of the laid out items with the given frames.
    ///
    /// - Parameters:
    ///   - frames: The frames of the items to capture, keyed by item info.
    ///   - display: The display that the items are on.
    static func captureImages(
        for frames: [MenuBarItemInfo: CGRect],
        on display: CGDirectDisplayID
    ) -> [MenuBarItemInfo: CGImage] {
        guard
            !frames.isEmpty,
            let layerWindow = menuBarAgentLayerWindow(for: display),
            let layerImage = ScreenCapture.captureWindow(
                layerWindow.windowID,
                option: [.boundsIgnoreFraming, .bestResolution]
            )
        else {
            return [:]
        }

        let windowFrame = layerWindow.frame
        let scale = CGFloat(layerImage.width) / max(windowFrame.width, 1)

        var images = [MenuBarItemInfo: CGImage]()
        for (info, frame) in frames {
            let cropRect = CGRect(
                x: (frame.minX - windowFrame.minX) * scale,
                y: (frame.minY - windowFrame.minY) * scale,
                width: frame.width * scale,
                height: frame.height * scale
            ).integral
            guard
                cropRect.minX >= 0,
                cropRect.maxX <= CGFloat(layerImage.width),
                let image = layerImage.cropping(to: cropRect)
            else {
                continue
            }
            images[info] = image
        }
        return images
    }
}

// MARK: - Events

extension HostedMenuBar {
    /// Performs a Command-drag in the menu bar from the given start point to the
    /// given end point, using events posted to the HID event tap.
    ///
    /// The caller is responsible for hiding the mouse cursor and restoring its
    /// location afterwards.
    static func commandDrag(from startPoint: CGPoint, to endPoint: CGPoint) async {
        let source = CGEventSource(stateID: .hidSystemState)

        func post(_ type: CGEventType, at point: CGPoint, flags: CGEventFlags) {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
                return
            }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }

        func postCommandKey(down: Bool) {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: down) else {
                return
            }
            event.flags = down ? .maskCommand : []
            event.post(tap: .cghidEventTap)
        }

        post(.mouseMoved, at: startPoint, flags: [])
        try? await Task.sleep(for: .milliseconds(30))
        postCommandKey(down: true)
        try? await Task.sleep(for: .milliseconds(40))
        post(.leftMouseDown, at: startPoint, flags: .maskCommand)
        try? await Task.sleep(for: .milliseconds(60))

        let steps = 16
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(
                x: startPoint.x + (endPoint.x - startPoint.x) * t,
                y: startPoint.y + (endPoint.y - startPoint.y) * t
            )
            post(.leftMouseDragged, at: point, flags: .maskCommand)
            try? await Task.sleep(for: .milliseconds(16))
        }

        try? await Task.sleep(for: .milliseconds(120))
        post(.leftMouseUp, at: endPoint, flags: .maskCommand)
        try? await Task.sleep(for: .milliseconds(30))
        postCommandKey(down: false)
        try? await Task.sleep(for: .milliseconds(30))
    }

    /// Posts a click with the given mouse button at the given point.
    ///
    /// The caller is responsible for hiding the mouse cursor and restoring its
    /// location afterwards.
    static func click(at point: CGPoint, with mouseButton: CGMouseButton) async {
        let source = CGEventSource(stateID: .hidSystemState)
        let (downType, upType): (CGEventType, CGEventType) = switch mouseButton {
        case .left: (.leftMouseDown, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseUp)
        default: (.otherMouseDown, .otherMouseUp)
        }
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(for: .milliseconds(30))
        if let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: mouseButton) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(for: .milliseconds(40))
        if let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: mouseButton) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.post(tap: .cghidEventTap)
        }
    }

    /// Performs the given accessibility action on the given element.
    @discardableResult
    static func performAction(_ action: String, on element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }
}
