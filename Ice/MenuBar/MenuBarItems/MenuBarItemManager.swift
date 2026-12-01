//
//  MenuBarItemManager.swift
//  Ice
//

import Cocoa
import Combine

/// Manager for menu bar items.
@MainActor
final class MenuBarItemManager: ObservableObject {
    /// Cache for menu bar items.
    struct ItemCache: Hashable {
        /// All cached menu bar items, keyed by section.
        private var items = [MenuBarSection.Name: [MenuBarItem]]()

        /// All cached menu bar items.
        var allItems: [MenuBarItem] {
            MenuBarSection.Name.allCases.reduce(into: []) { result, section in
                result.append(contentsOf: self[section])
            }
        }

        /// The cached menu bar items managed by Ice.
        var managedItems: [MenuBarItem] {
            MenuBarSection.Name.allCases.reduce(into: []) { result, section in
                result.append(contentsOf: managedItems(for: section))
            }
        }

        /// Clears the cache.
        mutating func clear() {
            items.removeAll()
        }

        /// Returns the cached menu bar items managed by Ice for the given section.
        func managedItems(for section: MenuBarSection.Name) -> [MenuBarItem] {
            self[section].filter { item in
                // Filter out items that can't be hidden.
                guard item.canBeHidden else {
                    return false
                }

                if item.owningApplication == .current {
                    // Ice icon is the only item owned by Ice that should be included.
                    guard item.title == ControlItem.Identifier.iceIcon.rawValue else {
                        return false
                    }
                }

                return true
            }
        }

        /// Returns the name of the section for the given menu bar item.
        func section(for item: MenuBarItem) -> MenuBarSection.Name? {
            for (section, items) in self.items where items.contains(where: { $0.info == item.info }) {
                return section
            }
            return nil
        }

        /// Accesses the items in the given section.
        subscript(section: MenuBarSection.Name) -> [MenuBarItem] {
            get { items[section, default: []] }
            set { items[section] = newValue }
        }
    }

    /// Context for a temporarily shown menu bar item.
    private struct TempShownItemContext {
        /// The information associated with the item.
        let info: MenuBarItemInfo

        /// The destination to return the item to.
        let returnDestination: MoveDestination

        /// The window of the item's shown interface.
        let shownInterfaceWindow: WindowInfo?

        /// A Boolean value that indicates whether the menu bar item's interface is showing.
        var isShowingInterface: Bool {
            guard let currentWindow = shownInterfaceWindow.flatMap({ WindowInfo(windowID: $0.windowID) }) else {
                return false
            }
            return if
                currentWindow.layer != CGWindowLevelForKey(.popUpMenuWindow),
                let owningApplication = currentWindow.owningApplication
            {
                owningApplication.isActive && currentWindow.isOnScreen
            } else {
                currentWindow.isOnScreen
            }
        }
    }

    /// The manager's menu bar item cache.
    @Published private(set) var itemCache = ItemCache()

    /// The shared app state.
    private(set) weak var appState: AppState?

    /// Storage for internal observers.
    private var cancellables = Set<AnyCancellable>()

    /// Cached window identifiers for the most recent items.
    private var cachedItemWindowIDs = [CGWindowID]()

    /// Context values for the current temporarily shown items.
    private var tempShownItemContexts = [TempShownItemContext]()

    /// A timer that determines when to rehide the temporarily shown items.
    private var tempShownItemsTimer: Timer?

    /// The items of each section the last time the section was laid out in the
    /// menu bar.
    ///
    /// This is only used on systems where menu bar items are hosted by the
    /// system. See ``HostedMenuBar`` for more information.
    private var hostedRememberedItems = [MenuBarSection.Name: [MenuBarItem]]()

    /// The minimum x coordinate of the leftmost visible item at the time the
    /// frames of each section's items were remembered.
    private var hostedRememberedAnchorX = [MenuBarSection.Name: CGFloat]()

    /// The frames of the items of each section, remembered while the menu bar
    /// was not changing, used to predict where the items appear when shown.
    private var hostedRememberedFrames = [MenuBarSection.Name: [MenuBarItemInfo: CGRect]]()

    /// The task that rehides the sections after an item was temporarily shown.
    private var hostedTempShowTask: Task<Void, Never>?

    /// Incremented each time an item is temporarily shown on systems where menu
    /// bar items are hosted by the system.
    private var hostedTempShowGeneration = 0

    /// A Boolean value that indicates whether the hosted control items are
    /// currently being arranged.
    private var isArrangingHostedControlItems = false

    /// The last time a menu bar item was moved.
    private var lastItemMoveStartDate: Date?

    /// The last time the mouse was moved.
    private var lastMouseMoveStartDate: Date?

    /// Counter to determine if a menu bar item, or group of menu bar
    /// items is being moved.
    private var itemMoveCount = 0

    /// A Boolean value that indicates whether a mouse button is down.
    private var isMouseButtonDown = false

    /// Event type mask for tracking mouse events.
    private let mouseTrackingMask: NSEvent.EventTypeMask = [
        .mouseMoved,
        .leftMouseDown,
        .rightMouseDown,
        .otherMouseDown,
        .leftMouseUp,
        .rightMouseUp,
        .otherMouseUp,
    ]

    /// A Boolean value that indicates whether a menu bar item, or
    /// group of menu bar items is being moved.
    var isMovingItem: Bool {
        itemMoveCount > 0
    }

    /// A Boolean value that indicates whether a menu bar item has
    /// recently moved.
    var itemHasRecentlyMoved: Bool {
        guard let lastItemMoveStartDate else {
            return false
        }
        return Date.now.timeIntervalSince(lastItemMoveStartDate) <= 1
    }

    /// A Boolean value that indicates whether the mouse has recently moved.
    var mouseHasRecentlyMoved: Bool {
        guard let lastMouseMoveStartDate else {
            return false
        }
        return Date.now.timeIntervalSince(lastMouseMoveStartDate) <= 1
    }

    /// Creates a manager with the given app state.
    init(appState: AppState) {
        self.appState = appState
    }

    /// Sets up the manager.
    func performSetup() {
        configureCancellables()
    }

    /// Configures the internal observers for the manager.
    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        Timer.publish(every: 5, on: .main, in: .default)
            .autoconnect()
            .merge(with: Just(.now))
            .sink { [weak self] _ in
                guard let self else {
                    return
                }
                Task {
                    await self.cacheItemsIfNeeded()
                }
            }
            .store(in: &c)

        NSWorkspace.shared.publisher(for: \.runningApplications)
            .delay(for: 0.25, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else {
                    return
                }
                Task {
                    await self.cacheItemsIfNeeded()
                }
            }
            .store(in: &c)

        Publishers.Merge(
            UniversalEventMonitor.publisher(for: mouseTrackingMask),
            RunLoopLocalEventMonitor.publisher(for: mouseTrackingMask, mode: .eventTracking)
        )
        .removeDuplicates()
        .sink { [weak self] event in
            guard let self else {
                return
            }
            switch event.type {
            case .mouseMoved:
                lastMouseMoveStartDate = .now
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                isMouseButtonDown = true
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                isMouseButtonDown = false
            default:
                break
            }
        }
        .store(in: &c)

        cancellables = c
    }
}

// MARK: - Cache Items

extension MenuBarItemManager {
    /// Logs a warning that the given menu bar item was not added to the cache.
    private func logNotCachedWarning(for item: MenuBarItem) {
        Logger.itemManager.warning("\(item.logString) was not cached")
    }

    /// Logs a reason for skipping the cache.
    private func logSkippingCache(reason: String) {
        Logger.itemManager.debug("Skipping menu bar item cache as \(reason)")
    }

    /// Caches the given menu bar items, without checking whether the control
    /// items are in the correct order.
    private func uncheckedCacheItems(
        hiddenControlItem: MenuBarItem,
        alwaysHiddenControlItem: MenuBarItem?,
        otherItems: [MenuBarItem]
    ) {
        Logger.itemManager.debug("Caching menu bar items")

        let predicates = Predicates.sectionPredicates(
            hiddenControlItem: hiddenControlItem,
            alwaysHiddenControlItem: alwaysHiddenControlItem
        )

        var cache = ItemCache()
        var tempShownItems = [(MenuBarItem, MoveDestination)]()

        for item in otherItems {
            if let context = tempShownItemContexts.first(where: { $0.info == item.info }) {
                // Keep track of temporarily shown items and their return destinations separately.
                // We want to cache them as if they were in their original locations. Once all other
                // items are cached, use the return destinations to insert the items into the cache
                // at the correct position.
                tempShownItems.append((item, context.returnDestination))
            } else if predicates.isInVisibleSection(item) {
                cache[.visible].append(item)
            } else if predicates.isInHiddenSection(item) {
                cache[.hidden].append(item)
            } else if predicates.isInAlwaysHiddenSection(item) {
                cache[.alwaysHidden].append(item)
            } else {
                logNotCachedWarning(for: item)
            }
        }

        for (item, destination) in tempShownItems {
            switch destination {
            case .leftOfItem(let targetItem):
                switch targetItem.info {
                case .hiddenControlItem:
                    cache[.hidden].append(item)
                case .alwaysHiddenControlItem:
                    cache[.alwaysHidden].append(item)
                default:
                    if
                        let section = cache.section(for: targetItem),
                        let index = cache[section].firstIndex(matching: targetItem.info)
                    {
                        let clampedIndex = index.clamped(to: cache[section].startIndex...cache[section].endIndex)
                        cache[section].insert(item, at: clampedIndex)
                    }
                }
            case .rightOfItem(let targetItem):
                switch targetItem.info {
                case .hiddenControlItem:
                    cache[.visible].insert(item, at: 0)
                case .alwaysHiddenControlItem:
                    cache[.hidden].insert(item, at: 0)
                default:
                    if
                        let section = cache.section(for: targetItem),
                        let index = cache[section].firstIndex(matching: targetItem.info)
                    {
                        let clampedIndex = (index - 1).clamped(to: cache[section].startIndex...cache[section].endIndex)
                        cache[section].insert(item, at: clampedIndex)
                    }
                }
            }
        }

        itemCache = cache
    }

    /// Caches the current menu bar items if needed, ensuring that the control
    /// items are in the correct order.
    func cacheItemsIfNeeded() async {
        do {
            try await waitForItemsToStopMoving(timeout: .seconds(1))
        } catch is TaskTimeoutError {
            logSkippingCache(reason: "an item is currently being moved")
            return
        } catch {
            guard !itemHasRecentlyMoved else {
                logSkippingCache(reason: "an item was recently moved")
                return
            }
        }

        if HostedMenuBar.isActive {
            await cacheHostedItems()
            return
        }

        let itemWindowIDs = Bridging.getWindowList(option: [.menuBarItems, .activeSpace])
        if cachedItemWindowIDs == itemWindowIDs {
            logSkippingCache(reason: "item windows have not changed")
            return
        } else {
            cachedItemWindowIDs = itemWindowIDs
        }

        var items = MenuBarItem.getMenuBarItems(onScreenOnly: false, activeSpaceOnly: true)

        let hiddenControlItem = items.firstIndex(matching: .hiddenControlItem).map { items.remove(at: $0) }
        let alwaysHiddenControlItem = items.firstIndex(matching: .alwaysHiddenControlItem).map { items.remove(at: $0) }

        guard let hiddenControlItem else {
            Logger.itemManager.warning("Missing control item for hidden section")
            Logger.itemManager.debug("Clearing menu bar item cache")
            itemCache.clear()
            return
        }

        do {
            if let alwaysHiddenControlItem {
                try await enforceControlItemOrder(
                    hiddenControlItem: hiddenControlItem,
                    alwaysHiddenControlItem: alwaysHiddenControlItem
                )
            }
            uncheckedCacheItems(
                hiddenControlItem: hiddenControlItem,
                alwaysHiddenControlItem: alwaysHiddenControlItem,
                otherItems: items
            )
        } catch {
            Logger.itemManager.error("Error enforcing control item order: \(error)")
            Logger.itemManager.debug("Clearing menu bar item cache")
            itemCache.clear()
        }
    }
}

// MARK: - Menu Bar Item Events -

extension MenuBarItemManager {
    /// An error that can occur during menu bar item event operations.
    struct EventError: Error, CustomStringConvertible, LocalizedError {
        /// Error codes within the domain of menu bar item event errors.
        enum ErrorCode: Int, CustomStringConvertible {
            /// An operation could not be completed.
            case couldNotComplete

            /// The creation of a menu bar item event failed.
            case eventCreationFailure

            /// The shared app state is invalid or could not be found.
            case invalidAppState

            /// An event source could not be created or is otherwise invalid.
            case invalidEventSource

            /// The location of the mouse cursor is invalid or could not be found.
            case invalidCursorLocation

            /// A menu bar item is invalid.
            case invalidItem

            /// A menu bar item cannot be moved.
            case notMovable

            /// A menu bar item event operation timed out.
            case eventOperationTimeout

            /// A menu bar item frame check timed out.
            case frameCheckTimeout

            /// An operation timed out.
            case otherTimeout

            /// Description of the code for debugging purposes.
            var description: String {
                switch self {
                case .couldNotComplete: "couldNotComplete"
                case .eventCreationFailure: "eventCreationFailure"
                case .invalidAppState: "invalidAppState"
                case .invalidEventSource: "invalidEventSource"
                case .invalidCursorLocation: "invalidCursorLocation"
                case .invalidItem: "invalidItem"
                case .notMovable: "notMovable"
                case .eventOperationTimeout: "eventOperationTimeout"
                case .frameCheckTimeout: "frameCheckTimeout"
                case .otherTimeout: "otherTimeout"
                }
            }

            /// A string to use for logging purposes.
            var logString: String {
                "\(self) (rawValue: \(rawValue))"
            }
        }

        /// The error code of this error.
        let code: ErrorCode

        /// The error's menu bar item.
        let item: MenuBarItem

        /// The message associated with this error.
        var message: String {
            switch code {
            case .couldNotComplete:
                "Could not complete event operation for \"\(item.displayName)\""
            case .eventCreationFailure:
                "Failed to create event for \"\(item.displayName)\""
            case .invalidAppState:
                "Invalid app state for \"\(item.displayName)\""
            case .invalidEventSource:
                "Invalid event source for \"\(item.displayName)\""
            case .invalidCursorLocation:
                "Invalid cursor location for \"\(item.displayName)\""
            case .invalidItem:
                "\"\(item.displayName)\" is invalid"
            case .notMovable:
                "\"\(item.displayName)\" is not movable"
            case .eventOperationTimeout:
                "Event operation timed out for \"\(item.displayName)\""
            case .frameCheckTimeout:
                "Frame check timed out for \"\(item.displayName)\""
            case .otherTimeout:
                "Operation timed out for \"\(item.displayName)\""
            }
        }

        /// Description of the error for debugging purposes.
        var description: String {
            var parameters = [String]()
            parameters.append("code: \(code.logString)")
            parameters.append("item: \(item.logString)")
            return "\(Self.self)(\(parameters.joined(separator: ", ")))"
        }

        /// Description of the error for display purposes.
        var errorDescription: String? {
            message
        }

        /// Suggestion for recovery from the error.
        var recoverySuggestion: String? {
            "Please try again. If the error persists, please file a bug report."
        }
    }
}

// MARK: - Async Waiters

extension MenuBarItemManager {
    /// Waits asynchronously for the given operation to complete.
    /// 
    /// - Parameters:
    ///   - timeout: Amount of time to wait before throwing an error.
    ///   - operation: The operation to perform.
    private func waitWithTask(timeout: Duration?, operation: @escaping @Sendable () async throws -> Void) async throws {
        let task = if let timeout {
            Task(timeout: timeout, operation: operation)
        } else {
            Task(operation: operation)
        }
        try await task.value
    }

    /// Waits asynchronously for all menu bar items to stop moving.
    ///
    /// - Parameter timeout: Amount of time to wait before throwing an error.
    func waitForItemsToStopMoving(timeout: Duration? = nil) async throws {
        try await waitWithTask(timeout: timeout) { [weak self] in
            guard let self else {
                return
            }
            while await isMovingItem {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Waits asynchronously for the mouse to stop moving.
    ///
    /// - Parameters:
    ///   - threshold: A threshold to use to determine whether the mouse has stopped moving.
    ///   - timeout: Amount of time to wait before throwing an error.
    func waitForMouseToStopMoving(threshold: TimeInterval = 0.1, timeout: Duration? = nil) async throws {
        try await waitWithTask(timeout: timeout) { [weak self] in
            guard let self else {
                return
            }
            while true {
                try Task.checkCancellation()
                guard let date = await lastMouseMoveStartDate else {
                    break
                }
                if Date.now.timeIntervalSince(date) > threshold {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Waits asynchronously until no modifier keys are pressed.
    ///
    /// - Parameter timeout: Amount of time to wait before throwing an error.
    func waitForNoModifiersPressed(timeout: Duration? = nil) async throws {
        try await waitWithTask(timeout: timeout) {
            // Return early if no flags are pressed.
            if NSEvent.modifierFlags.isEmpty {
                return
            }

            var cancellable: AnyCancellable?

            await withCheckedContinuation { continuation in
                cancellable = Publishers.Merge(
                    UniversalEventMonitor.publisher(for: .flagsChanged),
                    RunLoopLocalEventMonitor.publisher(for: .flagsChanged, mode: .eventTracking)
                )
                .removeDuplicates()
                .sink { _ in
                    if NSEvent.modifierFlags.isEmpty {
                        cancellable?.cancel()
                        continuation.resume()
                    }
                }
            }
        }
    }
}

// MARK: - Move Items

extension MenuBarItemManager {
    /// A destination that a menu bar item can be moved to.
    enum MoveDestination {
        /// The menu bar item will be moved to the left of the given menu bar item.
        case leftOfItem(MenuBarItem)

        /// The menu bar item will be moved to the right of the given menu bar item.
        case rightOfItem(MenuBarItem)

        /// A string to use for logging purposes.
        var logString: String {
            switch self {
            case .leftOfItem(let item): "left of \(item.logString)"
            case .rightOfItem(let item): "right of \(item.logString)"
            }
        }
    }

    /// Returns the current frame for the given item.
    ///
    /// - Parameter item: The item to return the current frame for.
    private func getCurrentFrame(for item: MenuBarItem) -> CGRect? {
        guard let frame = Bridging.getWindowFrame(for: item.window.windowID) else {
            Logger.itemManager.error("Couldn't get current frame for \(item.logString)")
            return nil
        }
        return frame
    }

    /// Returns the end point for moving an item to the given destination.
    ///
    /// - Parameter destination: The destination to return the end point for.
    private func getEndPoint(for destination: MoveDestination) throws -> CGPoint {
        switch destination {
        case .leftOfItem(let targetItem):
            guard let currentFrame = getCurrentFrame(for: targetItem) else {
                throw EventError(code: .invalidItem, item: targetItem)
            }
            return CGPoint(x: currentFrame.minX, y: currentFrame.midY)
        case .rightOfItem(let targetItem):
            guard let currentFrame = getCurrentFrame(for: targetItem) else {
                throw EventError(code: .invalidItem, item: targetItem)
            }
            return CGPoint(x: currentFrame.maxX, y: currentFrame.midY)
        }
    }

    /// Returns the fallback point for returning the given item to its original
    /// position if a move fails.
    ///
    /// - Parameter item: The item to return the fallback point for.
    private func getFallbackPoint(for item: MenuBarItem) throws -> CGPoint {
        guard let currentFrame = getCurrentFrame(for: item) else {
            throw EventError(code: .invalidItem, item: item)
        }
        return CGPoint(x: currentFrame.midX, y: currentFrame.midY)
    }

    /// Returns the target item for the given destination.
    ///
    /// - Parameter destination: The destination to get the target item from.
    private func getTargetItem(for destination: MoveDestination) -> MenuBarItem {
        switch destination {
        case .leftOfItem(let targetItem), .rightOfItem(let targetItem): targetItem
        }
    }

    /// Returns a Boolean value that indicates whether the given item is in the
    /// correct position for the given destination.
    ///
    /// - Parameters:
    ///   - item: The item to check the position of.
    ///   - destination: The destination to compare the item's position against.
    private func itemHasCorrectPosition(item: MenuBarItem, for destination: MoveDestination) throws -> Bool {
        guard let currentFrame = getCurrentFrame(for: item) else {
            throw EventError(code: .invalidItem, item: item)
        }
        switch destination {
        case .leftOfItem(let targetItem):
            guard let currentTargetFrame = getCurrentFrame(for: targetItem) else {
                throw EventError(code: .invalidItem, item: targetItem)
            }
            return currentFrame.maxX == currentTargetFrame.minX
        case .rightOfItem(let targetItem):
            guard let currentTargetFrame = getCurrentFrame(for: targetItem) else {
                throw EventError(code: .invalidItem, item: targetItem)
            }
            return currentFrame.minX == currentTargetFrame.maxX
        }
    }

    /// Returns a Boolean value that indicates whether the given events have the
    /// same values for each integer value field.
    ///
    /// - Parameters:
    ///   - events: The events to compare.
    ///   - integerFields: An array of integer value fields to compare on each event.
    private nonisolated func eventsMatch(_ events: [CGEvent], by integerFields: [CGEventField]) -> Bool {
        var fieldValues = Set<[Int64]>()
        for event in events {
            let values = integerFields.map(event.getIntegerValueField)
            fieldValues.insert(values)
            if fieldValues.count != 1 {
                return false
            }
        }
        return true
    }

    /// Posts an event to the given event tap location.
    ///
    /// - Parameters:
    ///   - event: The event to post.
    ///   - location: The event tap location to post the event to.
    private nonisolated func postEvent(_ event: CGEvent, to location: EventTap.Location) {
        Logger.itemManager.debug("Posting \(event.type.logString) to \(location.logString)")
        switch location {
        case .hidEventTap:
            event.post(tap: .cghidEventTap)
        case .sessionEventTap:
            event.post(tap: .cgSessionEventTap)
        case .annotatedSessionEventTap:
            event.post(tap: .cgAnnotatedSessionEventTap)
        case .pid(let pid):
            event.postToPid(pid)
        }
    }

    /// Posts an event to the given event tap location and waits until it is
    /// received before returning.
    ///
    /// - Parameters:
    ///   - event: The event to post.
    ///   - location: The event tap location to post the event to.
    ///   - item: The menu bar item that the event affects.
    private func postEventAndWaitToReceive(
        _ event: CGEvent,
        to location: EventTap.Location,
        item: MenuBarItem
    ) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            let eventTap = EventTap(
                options: .listenOnly,
                location: location,
                place: .tailAppendEventTap,
                types: [event.type]
            ) { [weak self] proxy, type, rEvent in
                guard let self else {
                    proxy.disable()
                    return nil
                }

                // Reenable the tap if disabled by the system.
                if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout {
                    proxy.enable()
                    return nil
                }

                // Verify that the received event was the sent event.
                guard eventsMatch([rEvent, event], by: CGEventField.menuBarItemEventFields) else {
                    return nil
                }

                // Ensure the tap is enabled, preventing multiple calls to resume().
                guard proxy.isEnabled else {
                    Logger.itemManager.debug("Event tap \"\(proxy.label)\" is disabled (item: \(item.logString))")
                    return nil
                }

                Logger.itemManager.debug("Received \(type.logString) at \(location.logString) (item: \(item.logString))")

                // Disable the tap and resume the continuation.
                proxy.disable()
                continuation.resume()

                return nil
            }

            eventTap.enable(timeout: .milliseconds(50)) {
                Logger.itemManager.error("Event tap \"\(eventTap.label)\" timed out (item: \(item.logString))")
                eventTap.disable()
                continuation.resume(throwing: EventError(code: .eventOperationTimeout, item: item))
            }

            // Post the event to the location.
            postEvent(event, to: location)
        }
    }

    /// Does a lot of weird magic to make a menu bar item receive an event.
    ///
    /// - Parameters:
    ///   - event: The event to send.
    ///   - firstLocation: The first location to send the event to.
    ///   - secondLocation: The second location to send the event to.
    ///   - item: The menu bar item that the event affects.
    private func scrombleEvent(
        _ event: CGEvent,
        from firstLocation: EventTap.Location,
        to secondLocation: EventTap.Location,
        item: MenuBarItem
    ) async throws {
        // Create a null event and assign it unique user data.
        guard let nullEvent = CGEvent(source: nil) else {
            throw EventError(code: .eventCreationFailure, item: item)
        }
        let nullUserData = Int64(truncatingIfNeeded: Int(bitPattern: ObjectIdentifier(nullEvent)))
        nullEvent.setIntegerValueField(.eventSourceUserData, value: nullUserData)

        return try await withCheckedThrowingContinuation { continuation in
            // Create an event tap for the null event at the first location.
            // This tap throws away all events it receives.
            let eventTap1 = EventTap(
                label: "EventTap 1",
                options: .defaultTap,
                location: firstLocation,
                place: .tailAppendEventTap,
                types: [nullEvent.type]
            ) { [weak self] proxy, type, rEvent in
                guard let self else {
                    proxy.disable()
                    return nil
                }

                // Reenable the tap if disabled by the system.
                if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout {
                    proxy.enable()
                    return nil
                }

                // Verify that this is the null event.
                guard rEvent.getIntegerValueField(.eventSourceUserData) == nullUserData else {
                    return nil
                }

                // Disable the tap and post the real event to the second location.
                proxy.disable()
                postEvent(event, to: secondLocation)

                return nil
            }

            // Create an event tap for the real event at the second location.
            // This tap can listen for events, but cannot alter or discard them.
            let eventTap2 = EventTap(
                label: "EventTap 2",
                options: .listenOnly,
                location: secondLocation,
                place: .tailAppendEventTap,
                types: [event.type]
            ) { [weak self] proxy, type, rEvent in
                guard let self else {
                    proxy.disable()
                    return nil
                }

                // Reenable the tap if disabled by the system.
                if type == .tapDisabledByUserInput || type == .tapDisabledByTimeout {
                    proxy.enable()
                    return nil
                }

                // Verify that the received event was the sent event.
                guard eventsMatch([rEvent, event], by: CGEventField.menuBarItemEventFields) else {
                    return nil
                }

                // Ensure the tap is enabled, preventing multiple calls to resume().
                guard proxy.isEnabled else {
                    Logger.itemManager.debug("Event tap \"\(proxy.label)\" is disabled (item: \(item.logString))")
                    return nil
                }

                // Disable the tap, post the event to the first location, and resume
                // the continuation.
                proxy.disable()
                postEvent(event, to: firstLocation)
                continuation.resume()

                return nil
            }

            // Enable both taps, with a timeout on the second tap.
            eventTap1.enable()
            eventTap2.enable(timeout: .milliseconds(50)) {
                Logger.itemManager.error("Event tap \"\(eventTap2.label)\" timed out (item: \(item.logString))")
                eventTap1.disable()
                eventTap2.disable()
                continuation.resume(throwing: EventError(code: .eventOperationTimeout, item: item))
            }

            // Post the null event to the first location.
            postEvent(nullEvent, to: firstLocation)
        }
    }

    /// Does a lot of weird magic to make a menu bar item receive an event, then
    /// waits for the frame of the given menu bar item to change before returning.
    ///
    /// - Parameters:
    ///   - event: The event to send.
    ///   - firstLocation: The first location to send the event to.
    ///   - secondLocation: The second location to send the event to.
    ///   - item: The item whose frame should be observed.
    private func scrombleEvent(
        _ event: CGEvent,
        from firstLocation: EventTap.Location,
        to secondLocation: EventTap.Location,
        waitingForFrameChangeOf item: MenuBarItem
    ) async throws {
        guard let currentFrame = getCurrentFrame(for: item) else {
            try await scrombleEvent(event, from: firstLocation, to: secondLocation, item: item)
            Logger.itemManager.warning("Couldn't get menu bar item frame for \(item.logString), so using fixed delay")
            // This will be slow, but subsequent events will have a better chance of succeeding.
            try await Task.sleep(for: .milliseconds(50))
            return
        }
        try await scrombleEvent(event, from: firstLocation, to: secondLocation, item: item)
        try await waitForFrameChange(of: item, initialFrame: currentFrame, timeout: .milliseconds(50))
    }

    /// Waits for a menu bar item's frame to change from an initial frame.
    ///
    /// - Parameters:
    ///   - item: The item whose frame should be observed.
    ///   - initialFrame: An initial frame to compare the item's frame against.
    ///   - timeout: The amount of time to wait before throwing a timeout error.
    private func waitForFrameChange(of item: MenuBarItem, initialFrame: CGRect, timeout: Duration) async throws {
        struct FrameCheckCancellationError: Error { }

        let frameCheckTask = Task(timeout: timeout) {
            while true {
                try Task.checkCancellation()
                guard let currentFrame = await self.getCurrentFrame(for: item) else {
                    throw FrameCheckCancellationError()
                }
                if currentFrame != initialFrame {
                    Logger.itemManager.debug("Menu bar item frame for \(item.logString) has changed to \(NSStringFromRect(currentFrame))")
                    return
                }
            }
        }
        do {
            try await frameCheckTask.value
        } catch is FrameCheckCancellationError {
            Logger.itemManager.warning("Menu bar item frame check for \(item.logString) was cancelled, so using fixed delay")
            // This will be slow, but subsequent events will have a better chance of succeeding.
            try await Task.sleep(for: .milliseconds(50))
        } catch is TaskTimeoutError {
            throw EventError(code: .frameCheckTimeout, item: item)
        }
    }

    /// Permits all events for an event source during the given suppression states,
    /// suppressing local events for the given interval.
    private func permitAllEvents(
        for stateID: CGEventSourceStateID,
        during states: [CGEventSuppressionState],
        suppressionInterval: TimeInterval,
        item: MenuBarItem
    ) throws {
        guard let source = CGEventSource(stateID: stateID) else {
            throw EventError(code: .invalidEventSource, item: item)
        }
        for state in states {
            source.setLocalEventsFilterDuringSuppressionState(.permitAllEvents, state: state)
        }
        source.localEventsSuppressionInterval = suppressionInterval
    }

    /// Tries to wake up the given item if it is not responding to events.
    private func wakeUpItem(_ item: MenuBarItem) async throws {
        Logger.itemManager.debug("Attempting to wake up \(item.logString)")

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw EventError(code: .invalidEventSource, item: item)
        }
        guard let currentFrame = getCurrentFrame(for: item) else {
            throw EventError(code: .invalidItem, item: item)
        }

        guard
            let mouseDownEvent = CGEvent.menuBarItemEvent(
                type: .move(.leftMouseDown),
                location: CGPoint(x: currentFrame.midX, y: currentFrame.midY),
                item: item,
                pid: item.ownerPID,
                source: source
            ),
            let mouseUpEvent = CGEvent.menuBarItemEvent(
                type: .move(.leftMouseUp),
                location: CGPoint(x: currentFrame.midX, y: currentFrame.midY),
                item: item,
                pid: item.ownerPID,
                source: source
            )
        else {
            throw EventError(code: .eventCreationFailure, item: item)
        }

        try await scrombleEvent(
            mouseDownEvent,
            from: .pid(item.ownerPID),
            to: .sessionEventTap,
            item: item
        )
        try await scrombleEvent(
            mouseUpEvent,
            from: .pid(item.ownerPID),
            to: .sessionEventTap,
            item: item
        )
    }

    /// Moves a menu bar item to the given destination, without restoring the mouse
    /// pointer to its initial location.
    ///
    /// - Parameters:
    ///   - item: A menu bar item to move.
    ///   - destination: A destination to move the menu bar item.
    private func moveItemWithoutRestoringMouseLocation(_ item: MenuBarItem, to destination: MoveDestination) async throws {
        itemMoveCount += 1
        defer {
            itemMoveCount -= 1
        }

        guard item.isMovable else {
            throw EventError(code: .notMovable, item: item)
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw EventError(code: .invalidEventSource, item: item)
        }

        let startPoint = CGPoint(x: 20_000, y: 20_000)
        let endPoint = try getEndPoint(for: destination)
        let fallbackPoint = try getFallbackPoint(for: item)
        let targetItem = getTargetItem(for: destination)

        guard
            let mouseDownEvent = CGEvent.menuBarItemEvent(
                type: .move(.leftMouseDown),
                location: startPoint,
                item: item,
                pid: item.ownerPID,
                source: source
            ),
            let mouseUpEvent = CGEvent.menuBarItemEvent(
                type: .move(.leftMouseUp),
                location: endPoint,
                item: targetItem,
                pid: item.ownerPID,
                source: source
            ),
            let fallbackEvent = CGEvent.menuBarItemEvent(
                type: .move(.leftMouseUp),
                location: fallbackPoint,
                item: item,
                pid: item.ownerPID,
                source: source
            )
        else {
            throw EventError(code: .eventCreationFailure, item: item)
        }

        try permitAllEvents(
            for: .combinedSessionState,
            during: [
                .eventSuppressionStateRemoteMouseDrag,
                .eventSuppressionStateSuppressionInterval,
            ],
            suppressionInterval: 0,
            item: item
        )

        lastItemMoveStartDate = .now

        do {
            try await scrombleEvent(
                mouseDownEvent,
                from: .pid(item.ownerPID),
                to: .sessionEventTap,
                waitingForFrameChangeOf: item
            )
            try await scrombleEvent(
                mouseUpEvent,
                from: .pid(item.ownerPID),
                to: .sessionEventTap,
                waitingForFrameChangeOf: item
            )
        } catch {
            do {
                Logger.itemManager.debug("Posting fallback event for moving \(item.logString)")
                // Catch this, as we still want to throw the existing error if the fallback fails.
                try await postEventAndWaitToReceive(
                    fallbackEvent,
                    to: .sessionEventTap,
                    item: item
                )
            } catch {
                Logger.itemManager.error("Failed to post fallback event for moving \(item.logString)")
            }
            throw error
        }
    }

    /// Moves a menu bar item to the given destination.
    ///
    /// - Parameters:
    ///   - item: A menu bar item to move.
    ///   - destination: A destination to move the menu bar item.
    func move(item: MenuBarItem, to destination: MoveDestination) async throws {
        if HostedMenuBar.isActive {
            try await hostedMove(item: item, to: destination)
            return
        }
        if try itemHasCorrectPosition(item: item, for: destination) {
            Logger.itemManager.debug("\(item.logString) is already in the correct position")
            return
        }

        do {
            // Order of these waiters matters, as the modifiers could be released
            // while the mouse is still moving.
            try await waitForNoModifiersPressed()
            try await waitForMouseToStopMoving()
        } catch {
            throw EventError(code: .couldNotComplete, item: item)
        }

        Logger.itemManager.info("Moving \(item.logString) to \(destination.logString)")

        guard let appState else {
            throw EventError(code: .invalidAppState, item: item)
        }
        guard let cursorLocation = MouseCursor.locationCoreGraphics else {
            throw EventError(code: .invalidCursorLocation, item: item)
        }
        guard let initialFrame = getCurrentFrame(for: item) else {
            throw EventError(code: .invalidItem, item: item)
        }

        appState.eventManager.stopAll()
        defer {
            appState.eventManager.startAll()
        }

        MouseCursor.hide()

        defer {
            MouseCursor.warp(to: cursorLocation)
            MouseCursor.show()
        }

        // Item movement can occasionally fail. Retry up to a total of 5 attempts,
        // throwing the last attempt's error if it fails.
        for n in 1...5 {
            do {
                try await moveItemWithoutRestoringMouseLocation(item, to: destination)
                guard let newFrame = getCurrentFrame(for: item) else {
                    throw EventError(code: .invalidItem, item: item)
                }
                if newFrame != initialFrame {
                    Logger.itemManager.info("Successfully moved \(item.logString)")
                    break
                } else {
                    throw EventError(code: .couldNotComplete, item: item)
                }
            } catch where n < 5 {
                Logger.itemManager.warning("Attempt \(n) to move \(item.logString) failed (error: \(error))")
                try await wakeUpItem(item)
                Logger.itemManager.info("Retrying move of \(item.logString)")
                continue
            }
        }
    }

    /// Moves a menu bar item to the given destination and waits until the move
    /// completes before returning.
    /// 
    /// - Parameters:
    ///   - item: A menu bar item to move.
    ///   - destination: A destination to move the menu bar item.
    ///   - timeout: Amount of time to wait before throwing an error.
    func slowMove(item: MenuBarItem, to destination: MoveDestination, timeout: Duration = .seconds(1)) async throws {
        if HostedMenuBar.isActive {
            // Hosted moves are verified before returning.
            try await hostedMove(item: item, to: destination)
            return
        }
        itemMoveCount += 1
        defer {
            itemMoveCount -= 1
        }
        try await move(item: item, to: destination)
        let waitTask = Task(timeout: timeout) {
            while true {
                try Task.checkCancellation()
                if try await self.itemHasCorrectPosition(item: item, for: destination) {
                    return
                }
            }
        }
        do {
            try await waitTask.value
        } catch is TaskTimeoutError {
            throw EventError(code: .otherTimeout, item: item)
        }
    }
}

// MARK: - Click Items

extension MenuBarItemManager {
    /// Clicks the given menu bar item with the given mouse button.
    func click(item: MenuBarItem, with mouseButton: CGMouseButton) async throws {
        if HostedMenuBar.isActive {
            try await hostedClick(item: item, with: mouseButton)
            return
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw EventError(code: .invalidEventSource, item: item)
        }
        guard let cursorLocation = MouseCursor.locationCoreGraphics else {
            throw EventError(code: .invalidCursorLocation, item: item)
        }
        guard let currentFrame = getCurrentFrame(for: item) else {
            throw EventError(code: .invalidItem, item: item)
        }

        let buttonStates = mouseButton.buttonStates
        let clickPoint = CGPoint(x: currentFrame.midX, y: currentFrame.midY)

        guard
            let mouseDownEvent = CGEvent.menuBarItemEvent(
                type: .click(buttonStates.down),
                location: clickPoint,
                item: item,
                pid: item.ownerPID,
                source: source
            ),
            let mouseUpEvent = CGEvent.menuBarItemEvent(
                type: .click(buttonStates.up),
                location: clickPoint,
                item: item,
                pid: item.ownerPID,
                source: source
            ),
            let fallbackEvent = CGEvent.menuBarItemEvent(
                type: .click(buttonStates.up),
                location: clickPoint,
                item: item,
                pid: item.ownerPID,
                source: source
            )
        else {
            throw EventError(code: .eventCreationFailure, item: item)
        }

        try permitAllEvents(
            for: .combinedSessionState,
            during: [
                .eventSuppressionStateRemoteMouseDrag,
                .eventSuppressionStateSuppressionInterval,
            ],
            suppressionInterval: 0,
            item: item
        )

        MouseCursor.hide()

        defer {
            MouseCursor.warp(to: cursorLocation)
            MouseCursor.show()
        }

        do {
            Logger.itemManager.info("Clicking \(item.logString) with \(mouseButton.logString)")
            try await postEventAndWaitToReceive(
                mouseDownEvent,
                to: .sessionEventTap,
                item: item
            )
            try await postEventAndWaitToReceive(
                mouseUpEvent,
                to: .sessionEventTap,
                item: item
            )
        } catch {
            do {
                Logger.itemManager.debug("Posting fallback event for clicking \(item.logString)")
                // Catch this, as we still want to throw the existing error if the fallback fails.
                try await postEventAndWaitToReceive(
                    fallbackEvent,
                    to: .sessionEventTap,
                    item: item
                )
            } catch {
                Logger.itemManager.error("Failed to post fallback event for clicking \(item.logString)")
            }
            throw error
        }
    }
}

// MARK: - Temporarily Show Items

extension MenuBarItemManager {
    /// Gets the destination to return the given item to after it is temporarily shown.
    private func getReturnDestination(for item: MenuBarItem, in items: [MenuBarItem]) -> MoveDestination? {
        let info = item.info
        if let index = items.firstIndex(where: { $0.info == info }) {
            if items.indices.contains(index + 1) {
                return .leftOfItem(items[index + 1])
            } else if items.indices.contains(index - 1) {
                return .rightOfItem(items[index - 1])
            }
        }
        return nil
    }

    /// Schedules a timer for the given interval, attempting to rehide the current
    /// temporarily shown items when the timer fires.
    private func runTempShownItemTimer(for interval: TimeInterval) {
        Logger.itemManager.debug("Running rehide timer for temporarily shown items with interval: \(interval)")
        tempShownItemsTimer?.invalidate()
        tempShownItemsTimer = .scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            Logger.itemManager.debug("Rehide timer fired")
            Task {
                await self.rehideTempShownItems()
            }
        }
    }

    /// Temporarily shows the given item.
    ///
    /// The item is cached alongside a destination that it will be automatically returned
    /// to. If `true` is passed to the `clickWhenFinished` parameter, the item is clicked
    /// once movement is finished.
    ///
    /// - Parameters:
    ///   - item: An item to show.
    ///   - clickWhenFinished: A Boolean value that indicates whether the item should be
    ///     clicked once movement is finished.
    ///   - mouseButton: The mouse button of the click.
    func tempShowItem(_ item: MenuBarItem, clickWhenFinished: Bool, mouseButton: CGMouseButton) {
        if HostedMenuBar.isActive {
            hostedTempShowItem(item, clickWhenFinished: clickWhenFinished, mouseButton: mouseButton)
            return
        }
        if
            let latest = MenuBarItem(windowID: item.windowID),
            latest.isOnScreen
        {
            if clickWhenFinished {
                Task {
                    do {
                        try await click(item: latest, with: mouseButton)
                    } catch {
                        Logger.itemManager.error("ERROR: \(error)")
                    }
                }
            }
            return
        }

        guard
            let appState,
            let screen = NSScreen.main,
            let applicationMenuFrame = appState.menuBarManager.getApplicationMenuFrame(for: screen.displayID)
        else {
            Logger.itemManager.warning("No application menu frame, so not showing \(item.logString)")
            return
        }

        Logger.itemManager.info("Temporarily showing \(item.logString)")

        var items = MenuBarItem.getMenuBarItems(onScreenOnly: false, activeSpaceOnly: true)

        guard let destination = getReturnDestination(for: item, in: items) else {
            Logger.itemManager.warning("No return destination for \(item.logString)")
            return
        }

        // Remove all items up to the hidden control item.
        items.trimPrefix { $0.info != .hiddenControlItem }
        // Remove the hidden control item.
        items.removeFirst()
        // Remove all offscreen items.
        items.trimPrefix { !$0.isOnScreen }

        let maxX = if let rightArea = screen.auxiliaryTopRightArea {
            max(rightArea.minX + 20, applicationMenuFrame.maxX)
        } else {
            applicationMenuFrame.maxX
        }

        // Remove items until we have enough room to show this item.
        items.trimPrefix { $0.frame.minX - item.frame.width <= maxX }

        guard let targetItem = items.first else {
            let alert = NSAlert()
            alert.messageText = "Not enough room to show \"\(item.displayName)\""
            alert.runModal()
            return
        }

        let initialWindows = WindowInfo.getOnScreenWindows()

        Task {
            if clickWhenFinished {
                do {
                    try await slowMove(item: item, to: .leftOfItem(targetItem))
                    try await click(item: item, with: mouseButton)
                } catch {
                    Logger.itemManager.error("ERROR: \(error)")
                }
            } else {
                do {
                    try await move(item: item, to: .leftOfItem(targetItem))
                } catch {
                    Logger.itemManager.error("ERROR: \(error)")
                }
            }

            try? await Task.sleep(for: .milliseconds(100))

            let currentWindows = WindowInfo.getOnScreenWindows()

            let shownInterfaceWindow = currentWindows.first { currentWindow in
                currentWindow.ownerPID == item.ownerPID &&
                !initialWindows.contains { initialWindow in
                    currentWindow.windowID == initialWindow.windowID
                }
            }

            let context = TempShownItemContext(
                info: item.info,
                returnDestination: destination,
                shownInterfaceWindow: shownInterfaceWindow
            )
            tempShownItemContexts.append(context)
            runTempShownItemTimer(for: appState.settingsManager.advancedSettingsManager.tempShowInterval)
        }
    }

    /// Rehides all temporarily shown items.
    ///
    /// If an item is currently showing its interface, this method waits for the
    /// interface to close before hiding the items.
    func rehideTempShownItems() async {
        itemMoveCount += 1
        defer {
            itemMoveCount -= 1
        }

        guard !tempShownItemContexts.isEmpty else {
            return
        }

        guard !isMouseButtonDown else {
            Logger.itemManager.debug("Mouse button is down, so waiting to rehide")
            runTempShownItemTimer(for: 3)
            return
        }
        guard !tempShownItemContexts.contains(where: { $0.isShowingInterface }) else {
            Logger.itemManager.debug("Menu bar item interface is shown, so waiting to rehide")
            runTempShownItemTimer(for: 3)
            return
        }

        Logger.itemManager.info("Rehiding temporarily shown items")

        var failedContexts = [TempShownItemContext]()

        let items = MenuBarItem.getMenuBarItems(onScreenOnly: false, activeSpaceOnly: true)

        MouseCursor.hide()

        defer {
            MouseCursor.show()
        }

        while let context = tempShownItemContexts.popLast() {
            guard let item = items.first(where: { $0.info == context.info }) else {
                continue
            }
            do {
                try await move(item: item, to: context.returnDestination)
            } catch {
                Logger.itemManager.error("Failed to rehide \(item.logString) (error: \(error))")
                failedContexts.append(context)
            }
        }

        if failedContexts.isEmpty {
            tempShownItemsTimer?.invalidate()
            tempShownItemsTimer = nil
        } else {
            tempShownItemContexts = failedContexts
            Logger.itemManager.warning("Some items failed to rehide")
            runTempShownItemTimer(for: 3)
        }
    }

    /// Removes a temporarily shown item from the cache.
    ///
    /// This ensures that the item will _not_ be returned to its previous location.
    func removeTempShownItemFromCache(with info: MenuBarItemInfo) {
        tempShownItemContexts.removeAll { $0.info == info }
    }
}

// MARK: - Arrange Items

extension MenuBarItemManager {
    /// Enforces the order of the given control items, ensuring that the always-hidden
    /// control item stays to the left of the hidden control item.
    ///
    /// - Parameters:
    ///   - hiddenControlItem: A menu bar item that represents the control item for the
    ///     hidden section.
    ///   - alwaysHiddenControlItem: A menu bar item that represents the control item
    ///     for the always-hidden section.
    func enforceControlItemOrder(hiddenControlItem: MenuBarItem, alwaysHiddenControlItem: MenuBarItem) async throws {
        if HostedMenuBar.isActive {
            await arrangeHostedControlItems()
            return
        }
        guard !isMouseButtonDown else {
            Logger.itemManager.debug("Mouse button is down, so will not enforce control item order")
            return
        }
        guard !mouseHasRecentlyMoved else {
            Logger.itemManager.debug("Mouse has recently moved, so will not enforce control item order")
            return
        }
        if hiddenControlItem.frame.maxX <= alwaysHiddenControlItem.frame.minX {
            Logger.itemManager.info("Arranging menu bar items")
            try await slowMove(item: alwaysHiddenControlItem, to: .leftOfItem(hiddenControlItem))
        }
    }
}

// MARK: - Hosted Menu Bar Support

extension MenuBarItemManager {
    /// Caches the current menu bar items on systems where menu bar items are
    /// hosted by the system.
    ///
    /// Only the items that are currently laid out in the menu bar can be
    /// discovered, so the items of sections that are currently hidden are
    /// taken from the last time those sections were shown.
    private func cacheHostedItems() async {
        guard let appState else {
            return
        }

        let menuBarManager = appState.menuBarManager
        await HostedMenuBarRegistry.shared.refreshInBackground()

        let items = MenuBarItem.getMenuBarItems(onScreenOnly: false, activeSpaceOnly: true)

        // A control item that hides its section is either expanded, or dropped
        // from the menu bar by the system if it doesn't fit. A section is only
        // laid out if its control item is in the menu bar and not expanded.
        let hiddenControlItem = items.first { $0.info == .hiddenControlItem }
        let isAlwaysHiddenSectionEnabled = menuBarManager.section(withName: .alwaysHidden)?.isEnabled == true
        let alwaysHiddenControlItem: MenuBarItem? = if isAlwaysHiddenSectionEnabled {
            items.first { $0.info == .alwaysHiddenControlItem }
        } else {
            nil
        }

        let collapsedThreshold: CGFloat = 100
        let isHiddenSectionLaidOut = hiddenControlItem.map { $0.frame.width < collapsedThreshold } ?? false
        let isAlwaysHiddenSectionLaidOut = alwaysHiddenControlItem.map { $0.frame.width < collapsedThreshold } ?? false

        var cache = ItemCache()
        var seenInfos = Set<MenuBarItemInfo>()

        // Compare midpoints, as items with a length of zero are reported with a
        // small width that overlaps their neighbors.
        for item in items where item.info != .hiddenControlItem && item.info != .alwaysHiddenControlItem {
            seenInfos.insert(item.info)
            guard let hiddenControlItem else {
                // Only the visible section is laid out.
                cache[.visible].append(item)
                continue
            }
            if item.frame.midX > hiddenControlItem.frame.midX {
                cache[.visible].append(item)
            } else if
                let alwaysHiddenControlItem,
                item.frame.midX < alwaysHiddenControlItem.frame.midX
            {
                cache[.alwaysHidden].append(item)
            } else {
                cache[.hidden].append(item)
            }
        }

        let runningPIDs = Set(NSWorkspace.shared.runningApplications.map { $0.processIdentifier })

        func rememberedItems(for section: MenuBarSection.Name) -> [MenuBarItem] {
            hostedRememberedItems[section, default: []].filter { item in
                !seenInfos.contains(item.info) && runningPIDs.contains(item.ownerPID)
            }
        }

        let anchorX = cache[.visible].map { $0.frame.minX }.min()

        // Only remember frames while the menu bar is settled, as the items are
        // still moving right after a section is shown.
        let isSettled = !menuBarManager.hostedCurtain.isCovering &&
            (hiddenControlItem?.frame.width ?? 0) < 40

        func rememberFrames(for section: MenuBarSection.Name) {
            guard isSettled else {
                return
            }
            hostedRememberedAnchorX[section] = anchorX
            hostedRememberedFrames[section] = Dictionary(
                cache[section].map { ($0.info, $0.frame) },
                uniquingKeysWith: { first, _ in first }
            )
        }

        if isHiddenSectionLaidOut {
            hostedRememberedItems[.hidden] = cache[.hidden]
            rememberFrames(for: .hidden)
        } else {
            let remembered = rememberedItems(for: .hidden)
            seenInfos.formUnion(remembered.map { $0.info })
            cache[.hidden] = remembered + cache[.hidden]
        }

        if isAlwaysHiddenSectionEnabled {
            if isAlwaysHiddenSectionLaidOut {
                hostedRememberedItems[.alwaysHidden] = cache[.alwaysHidden]
                rememberFrames(for: .alwaysHidden)
            } else {
                cache[.alwaysHidden] = rememberedItems(for: .alwaysHidden) + cache[.alwaysHidden]
            }
        }

        hostedRememberedItems[.visible] = cache[.visible]

        if itemCache != cache {
            Logger.itemManager.debug("Caching hosted menu bar items")
            itemCache = cache
        }
    }

    /// Shows all sections, refreshes the item cache and image cache, ensures that
    /// the control items are correctly arranged, and restores the sections.
    func surveyHostedItems() async {
        guard
            HostedMenuBar.isActive,
            let appState
        else {
            return
        }
        Logger.itemManager.info("Surveying hosted menu bar items")
        let menuBarManager = appState.menuBarManager
        await menuBarManager.forceSectionsShownAndWait(reason: .survey, discoverHiddenItems: true)
        await arrangeHostedControlItems()
        await cacheHostedItems()
        if ScreenCapture.cachedCheckPermissions() {
            await appState.imageCache.updateCacheWithoutChecks(sections: MenuBarSection.Name.allCases)
        }
        menuBarManager.setSectionsForcedShown(false, reason: .survey)
    }

    /// Returns the current frames of the laid out items, including the spacers
    /// that are owned by Ice, sorted from left to right.
    private func hostedLaidOutRecords() async -> [HostedMenuBarRegistry.Record] {
        let registry = HostedMenuBarRegistry.shared
        await registry.refreshInBackground()
        return registry.laidOutWindowIDs(includeSpacers: true).compactMap(registry.record)
    }

    /// Performs the given operation while the mouse cursor is hidden and Ice's
    /// event monitors are stopped, restoring the cursor location afterwards.
    private func withHiddenCursor<T>(_ operation: () async throws -> T) async rethrows -> T {
        let cursorLocation = MouseCursor.locationCoreGraphics
        appState?.eventManager.stopAll()
        MouseCursor.hide()
        defer {
            if let cursorLocation {
                MouseCursor.warp(to: cursorLocation)
            }
            MouseCursor.show()
            appState?.eventManager.startAll()
        }
        return try await operation()
    }

    /// Drags the item with the given info so that it is directly to the left or
    /// right of the item with the given target info.
    ///
    /// - Returns: A Boolean value that indicates whether the item ended up in the
    ///   correct position.
    private func hostedDrag(
        _ info: MenuBarItemInfo,
        toLeftOf isLeft: Bool,
        of targetInfo: MenuBarItemInfo,
        attempts: Int = 3
    ) async -> Bool {
        func isInCorrectPosition(_ records: [HostedMenuBarRegistry.Record]) -> Bool {
            guard
                let index = records.firstIndex(where: { $0.info == info }),
                let targetIndex = records.firstIndex(where: { $0.info == targetInfo })
            else {
                return false
            }
            return isLeft ? index + 1 == targetIndex : index - 1 == targetIndex
        }

        for attempt in 1...attempts {
            let records = await hostedLaidOutRecords()
            if isInCorrectPosition(records) {
                return true
            }
            guard
                let record = records.first(where: { $0.info == info }),
                let target = records.first(where: { $0.info == targetInfo })
            else {
                Logger.itemManager.warning("Couldn't find \(info) or \(targetInfo) in the menu bar")
                return false
            }
            Logger.itemManager.info("Moving \(info) to the \(isLeft ? "left" : "right") of \(targetInfo) (attempt \(attempt))")
            let startPoint = CGPoint(x: record.frame.midX, y: record.frame.midY)
            let endPoint = CGPoint(
                x: Self.hostedDropLocation(for: record, toLeftOf: isLeft, of: target, in: records),
                y: target.frame.midY
            )
            lastItemMoveStartDate = .now
            await HostedMenuBar.commandDrag(from: startPoint, to: endPoint)
            try? await Task.sleep(for: .milliseconds(250))
        }

        return await isInCorrectPosition(hostedLaidOutRecords())
    }

    /// Returns the horizontal location to drop a dragged item at, in order to
    /// place it directly to the left or right of a target item.
    ///
    /// The system inserts a dragged item according to the location of its center
    /// relative to the midpoints of the other items, as they were laid out before
    /// the drag began. The location is computed as the point halfway between the
    /// midpoints of the two items that the dragged item should end up between.
    private static func hostedDropLocation(
        for record: HostedMenuBarRegistry.Record,
        toLeftOf isLeft: Bool,
        of target: HostedMenuBarRegistry.Record,
        in records: [HostedMenuBarRegistry.Record]
    ) -> CGFloat {
        let others = records.filter { $0.windowID != record.windowID }.map { $0.frame }
        let targetFrame = target.frame
        guard let targetIndex = others.firstIndex(of: targetFrame) else {
            return isLeft ? targetFrame.minX + 1 : targetFrame.maxX - 1
        }
        if isLeft {
            if others.indices.contains(targetIndex - 1) {
                return (others[targetIndex - 1].midX + targetFrame.midX) / 2
            }
            return targetFrame.minX - 2
        } else {
            if others.indices.contains(targetIndex + 1) {
                return (targetFrame.midX + others[targetIndex + 1].midX) / 2
            }
            return targetFrame.maxX + 2
        }
    }

    /// Ensures that each section divider has its spacers lined up directly to its
    /// left, and that the always-hidden section divider and its spacers are to the
    /// left of the hidden section divider and its spacers.
    func arrangeHostedControlItems() async {
        guard
            HostedMenuBar.isActive,
            !isArrangingHostedControlItems,
            let appState,
            let hiddenSection = appState.menuBarManager.section(withName: .hidden)
        else {
            return
        }

        let alwaysHiddenSection = appState.menuBarManager.section(withName: .alwaysHidden)
        let isAlwaysHiddenSectionEnabled = alwaysHiddenSection?.isEnabled == true

        /// A section divider followed by its spacers, from right to left.
        func chain(for section: MenuBarSection) -> [MenuBarItemInfo] {
            let divider = MenuBarItemInfo(namespace: .ice, title: Self.controlItemTitle(for: section.name))
            let spacers = section.controlItem.activeSpacerAutosaveNames.map {
                MenuBarItemInfo(namespace: .ice, title: $0)
            }
            return [divider] + spacers
        }

        var chains = [chain(for: hiddenSection)]
        if isAlwaysHiddenSectionEnabled, let alwaysHiddenSection {
            chains.append(chain(for: alwaysHiddenSection))
        }

        /// Returns the first item of a chain that is not directly to the left of
        /// the item before it, along with that item.
        func firstMisplacedLink(in records: [HostedMenuBarRegistry.Record]) -> (item: MenuBarItemInfo, target: MenuBarItemInfo)? {
            let infos = records.map { $0.info }
            // The always-hidden divider must be to the left of the hidden
            // section's leftmost spacer.
            if chains.count == 2, let leftmostHidden = chains[0].last {
                let alwaysHiddenDivider = chains[1][0]
                if
                    let alwaysHiddenIndex = infos.firstIndex(of: alwaysHiddenDivider),
                    let leftmostHiddenIndex = infos.firstIndex(of: leftmostHidden),
                    alwaysHiddenIndex > leftmostHiddenIndex
                {
                    return (alwaysHiddenDivider, leftmostHidden)
                }
            }
            for chain in chains {
                for (target, item) in zip(chain, chain.dropFirst()) {
                    guard
                        let index = infos.firstIndex(of: item),
                        let targetIndex = infos.firstIndex(of: target),
                        index + 1 == targetIndex
                    else {
                        return (item, target)
                    }
                }
            }
            return nil
        }

        guard await firstMisplacedLink(in: hostedLaidOutRecords()) != nil else {
            return
        }

        guard !isMouseButtonDown else {
            Logger.itemManager.debug("Mouse button is down, so will not arrange control items")
            return
        }

        isArrangingHostedControlItems = true
        itemMoveCount += 1
        defer {
            isArrangingHostedControlItems = false
            itemMoveCount -= 1
        }

        Logger.itemManager.info("Arranging hosted control items")

        let menuBarManager = appState.menuBarManager
        await menuBarManager.forceSectionsShownAndWait(reason: .arrangingItems)
        defer {
            menuBarManager.setSectionsForcedShown(false, reason: .arrangingItems)
        }

        // Give the spacers a width that can be dragged.
        let controlItems = menuBarManager.sections.map { $0.controlItem }
        for controlItem in controlItems {
            controlItem.setSpacerGrabbable(true)
        }
        defer {
            for controlItem in controlItems {
                controlItem.setSpacerGrabbable(false)
            }
        }
        try? await Task.sleep(for: .milliseconds(300))

        let maximumMoves = chains.reduce(0) { $0 + $1.count } * 2
        await withHiddenCursor {
            for _ in 0..<maximumMoves {
                guard let link = await firstMisplacedLink(in: hostedLaidOutRecords()) else {
                    break
                }
                guard await hostedDrag(link.item, toLeftOf: true, of: link.target) else {
                    Logger.itemManager.warning("Couldn't move \(link.item) to the left of \(link.target)")
                    break
                }
            }
        }

        reapplyControlItemLengths()

        if await firstMisplacedLink(in: hostedLaidOutRecords()) == nil {
            Logger.itemManager.info("Hosted control items are arranged")
        } else {
            Logger.itemManager.error("Failed to arrange hosted control items")
        }
    }

    /// Moves a menu bar item to the given destination on systems where menu bar
    /// items are hosted by the system.
    private func hostedMove(item: MenuBarItem, to destination: MoveDestination) async throws {
        guard item.isMovable else {
            throw EventError(code: .notMovable, item: item)
        }
        guard let appState else {
            throw EventError(code: .invalidAppState, item: item)
        }

        do {
            try await waitForNoModifiersPressed()
            try await waitForMouseToStopMoving()
        } catch {
            throw EventError(code: .couldNotComplete, item: item)
        }

        itemMoveCount += 1
        defer {
            itemMoveCount -= 1
        }

        let menuBarManager = appState.menuBarManager
        await menuBarManager.forceSectionsShownAndWait(reason: .arrangingItems)
        defer {
            menuBarManager.setSectionsForcedShown(false, reason: .arrangingItems)
        }

        var isLeft: Bool
        var targetInfo: MenuBarItemInfo
        switch destination {
        case .leftOfItem(let target):
            isLeft = true
            targetInfo = target.info
        case .rightOfItem(let target):
            isLeft = false
            targetInfo = target.info
        }

        // Items that are placed directly to the left of a section divider need
        // to go to the left of the divider's leftmost spacer instead.
        if isLeft {
            for section in menuBarManager.sections {
                let controlItem = section.controlItem
                guard
                    controlItem.isSectionDivider,
                    let leftmostSpacer = controlItem.activeSpacerAutosaveNames.last,
                    targetInfo == MenuBarItemInfo(namespace: .ice, title: Self.controlItemTitle(for: section.name))
                else {
                    continue
                }
                targetInfo = MenuBarItemInfo(namespace: .ice, title: leftmostSpacer)
            }
        } else if
            targetInfo == .hiddenControlItem || targetInfo == .alwaysHiddenControlItem
        {
            // Section dividers can have a length of zero, which makes it impossible
            // to drop an item on their right half. Target the next item instead.
            let records = await hostedLaidOutRecords()
            if
                let index = records.firstIndex(where: { $0.info == targetInfo }),
                let next = records[(index + 1)...].first(where: { $0.info != item.info })
            {
                isLeft = true
                targetInfo = next.info
            }
        }

        Logger.itemManager.info("Moving \(item.logString) to \(destination.logString)")

        let success = await withHiddenCursor {
            await hostedDrag(item.info, toLeftOf: isLeft, of: targetInfo)
        }

        // The system resets the length of items with a length of zero when the
        // items in the menu bar are rearranged.
        reapplyControlItemLengths()

        // Dropping an item next to a divider can separate the divider from its
        // spacer, so make sure the control items are still arranged.
        await arrangeHostedControlItems()
        await cacheHostedItems()

        guard success else {
            throw EventError(code: .couldNotComplete, item: item)
        }
        Logger.itemManager.info("Successfully moved \(item.logString)")
    }

    /// Reapplies the lengths of the control items and their spacers.
    private func reapplyControlItemLengths() {
        for section in appState?.menuBarManager.sections ?? [] {
            section.controlItem.reapplyLengths(force: true)
        }
    }

    /// Returns the title of the control item for the given section.
    private static func controlItemTitle(for section: MenuBarSection.Name) -> String {
        switch section {
        case .visible: ControlItem.Identifier.iceIcon.rawValue
        case .hidden: ControlItem.Identifier.hidden.rawValue
        case .alwaysHidden: ControlItem.Identifier.alwaysHidden.rawValue
        }
    }

    /// Clicks a menu bar item on systems where menu bar items are hosted by
    /// the system.
    private func hostedClick(item: MenuBarItem, with mouseButton: CGMouseButton) async throws {
        let registry = HostedMenuBarRegistry.shared
        await registry.refreshInBackground()

        guard
            let record = registry.record(for: item.info),
            record.isLaidOut
        else {
            throw EventError(code: .invalidItem, item: item)
        }

        Logger.itemManager.info("Clicking \(item.logString) with \(mouseButton.logString)")

        if let element = record.element {
            switch mouseButton {
            case .left:
                if HostedMenuBar.performAction(kAXPressAction, on: element) {
                    return
                }
            case .right:
                if HostedMenuBar.performAction(kAXShowMenuAction, on: element) {
                    return
                }
            default:
                break
            }
        }

        let point = CGPoint(x: record.frame.midX, y: record.frame.midY)
        await withHiddenCursor {
            await HostedMenuBar.click(at: point, with: mouseButton)
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Covers the menu bar while the given sections are shown or hidden, so that
    /// their items simply appear or disappear. See ``HostedMenuBarCurtain``.
    func coverHostedTransition(
        revealing revealedSections: [MenuBarSection.Name],
        hiding hiddenSections: [MenuBarSection.Name],
        isSectionHiddenAfterwards: Bool,
        with curtain: HostedMenuBarCurtain
    ) {
        guard
            let appState,
            !revealedSections.isEmpty || !hiddenSections.isEmpty
        else {
            return
        }

        let registry = HostedMenuBarRegistry.shared
        let menuEndX: CGFloat? = nil

        // The leftmost visible item doesn't move when other sections are shown
        // or hidden, so the expected locations are computed relative to it.
        guard
            let anchorInfo = itemCache[.visible].min(by: { $0.frame.minX < $1.frame.minX })?.info,
            let anchorX = registry.record(for: anchorInfo).flatMap({ $0.isLaidOut ? $0.frame.minX : nil })
        else {
            return
        }

        if !revealedSections.isEmpty {
            var items = [HostedMenuBarCurtain.Item]()
            for section in revealedSections {
                guard let rememberedAnchorX = hostedRememberedAnchorX[section] else {
                    continue
                }
                let offset = anchorX - rememberedAnchorX
                let frames = hostedRememberedFrames[section, default: [:]]
                for item in hostedRememberedItems[section, default: []] {
                    guard
                        let image = appState.imageCache.images[item.info],
                        let frame = frames[item.info]
                    else {
                        continue
                    }
                    items.append(HostedMenuBarCurtain.Item(
                        info: item.info,
                        frame: frame.offsetBy(dx: offset, dy: 0),
                        image: image
                    ))
                }
            }
            guard !items.isEmpty else {
                return
            }
            curtain.cover(
                .show(items),
                anchorX: anchorX,
                menuEndX: menuEndX,
                isSectionHiddenAfterwards: isSectionHiddenAfterwards
            )
        } else {
            let infos = Set(hiddenSections.flatMap { itemCache[$0] }.map { $0.info })
            let frames = infos.compactMap { info in
                registry.record(for: info).flatMap { $0.isLaidOut ? $0.frame : nil }
            }
            guard !frames.isEmpty else {
                return
            }
            curtain.cover(
                .hide(frames),
                anchorX: anchorX,
                menuEndX: menuEndX,
                isSectionHiddenAfterwards: true
            )
        }
    }

    /// Ends a temporary show of an item on systems where menu bar items are hosted
    /// by the system, so that an explicit request to show or hide a section takes
    /// effect immediately.
    func endHostedTempShow() {
        guard
            HostedMenuBar.isActive,
            let menuBarManager = appState?.menuBarManager,
            menuBarManager.isForcingSectionsShown(for: .temporarilyShownItem)
        else {
            return
        }
        hostedTempShowTask?.cancel()
        hostedTempShowTask = nil
        menuBarManager.setSectionsForcedShown(false, reason: .temporarilyShownItem)
    }

    /// Temporarily shows an item on systems where menu bar items are hosted by
    /// the system.
    ///
    /// Items can't be moved while they are hidden, so all sections are shown
    /// until the item's interface is closed.
    private func hostedTempShowItem(_ item: MenuBarItem, clickWhenFinished: Bool, mouseButton: CGMouseButton) {
        guard let appState else {
            return
        }

        hostedTempShowTask?.cancel()
        hostedTempShowGeneration += 1
        let generation = hostedTempShowGeneration
        hostedTempShowTask = Task { [weak self] in
            guard let self else {
                return
            }

            let menuBarManager = appState.menuBarManager
            defer {
                // A task that is cancelled while it shows the sections must not
                // leave them shown, unless a newer temporary show has taken over.
                if Task.isCancelled && hostedTempShowGeneration == generation {
                    menuBarManager.setSectionsForcedShown(false, reason: .temporarilyShownItem)
                }
            }

            let registry = HostedMenuBarRegistry.shared
            await registry.refreshInBackground()

            guard !Task.isCancelled else {
                return
            }

            let isLaidOut = registry.record(for: item.info)?.isLaidOut == true
            if !isLaidOut {
                Logger.itemManager.info("Temporarily showing \(item.logString)")
                await menuBarManager.forceSectionsShownAndWait(reason: .temporarilyShownItem)
                guard !Task.isCancelled else {
                    return
                }
            }

            let initialWindowIDs = Set(WindowInfo.getOnScreenWindows().map { $0.windowID })

            if clickWhenFinished {
                do {
                    try await click(item: item, with: mouseButton)
                } catch {
                    Logger.itemManager.error("ERROR: \(error)")
                }
            }

            guard menuBarManager.isForcingSectionsShown(for: .temporarilyShownItem) else {
                return
            }

            // Wait for the item's interface to appear.
            try? await Task.sleep(for: .milliseconds(300))

            let interfaceWindowIDs = Set(
                WindowInfo.getOnScreenWindows()
                    .filter { !initialWindowIDs.contains($0.windowID) }
                    .map { $0.windowID }
            )

            let interval = appState.settingsManager.advancedSettingsManager.tempShowInterval
            let startDate = Date.now

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled {
                    return
                }
                let isShowingInterface = WindowInfo.getOnScreenWindows().contains { interfaceWindowIDs.contains($0.windowID) }
                if isShowingInterface || isMouseButtonDown {
                    continue
                }
                if Date.now.timeIntervalSince(startDate) >= interval || !interfaceWindowIDs.isEmpty {
                    break
                }
            }

            guard !Task.isCancelled else {
                return
            }

            Logger.itemManager.info("Rehiding temporarily shown items")
            menuBarManager.setSectionsForcedShown(false, reason: .temporarilyShownItem)
        }
    }
}

// MARK: - Menu Bar Item Event Helper Types

/// Button states for menu bar item events.
private enum MenuBarItemEventButtonState {
    case leftMouseDown
    case leftMouseUp
    case rightMouseDown
    case rightMouseUp
    case otherMouseDown
    case otherMouseUp
}

/// Event types for menu bar item events.
private enum MenuBarItemEventType {
    /// The event type for moving a menu bar item.
    case move(MenuBarItemEventButtonState)

    /// The event type for clicking a menu bar item.
    case click(MenuBarItemEventButtonState)

    /// The button state of this event type.
    var buttonState: MenuBarItemEventButtonState {
        switch self {
        case .move(let state), .click(let state): state
        }
    }

    /// This event type's equivalent CGEventType.
    var cgEventType: CGEventType {
        switch buttonState {
        case .leftMouseDown: .leftMouseDown
        case .leftMouseUp: .leftMouseUp
        case .rightMouseDown: .rightMouseDown
        case .rightMouseUp: .rightMouseUp
        case .otherMouseDown: .otherMouseDown
        case .otherMouseUp: .otherMouseUp
        }
    }

    /// The event flags for this event type.
    var cgEventFlags: CGEventFlags {
        switch self {
        case .move(.leftMouseDown): .maskCommand
        case .move, .click: []
        }
    }

    /// The mouse button for this event type.
    var mouseButton: CGMouseButton {
        switch buttonState {
        case .leftMouseDown, .leftMouseUp: .left
        case .rightMouseDown, .rightMouseUp: .right
        case .otherMouseDown, .otherMouseUp: .center
        }
    }
}

// MARK: - CGEventField Helpers

private extension CGEventField {
    /// Key to access a field that contains the event's window identifier.
    static let windowID = CGEventField(rawValue: 0x33)! // swiftlint:disable:this force_unwrapping

    /// An array of integer event fields that can be used to compare menu bar item events.
    static let menuBarItemEventFields: [CGEventField] = [
        .eventSourceUserData,
        .mouseEventWindowUnderMousePointer,
        .mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
        .windowID,
    ]
}

// MARK: - CGEventFilterMask Helpers

private extension CGEventFilterMask {
    /// Specifies that all events should be permitted during event suppression states.
    static let permitAllEvents: CGEventFilterMask = [
        .permitLocalMouseEvents,
        .permitLocalKeyboardEvents,
        .permitSystemDefinedEvents,
    ]
}

// MARK: - CGEventType Helpers

private extension CGEventType {
    /// A string to use for logging purposes.
    var logString: String {
        switch self {
        case .null: "null event"
        case .leftMouseDown: "leftMouseDown event"
        case .leftMouseUp: "leftMouseUp event"
        case .rightMouseDown: "rightMouseDown event"
        case .rightMouseUp: "rightMouseUp event"
        case .mouseMoved: "mouseMoved event"
        case .leftMouseDragged: "leftMouseDragged event"
        case .rightMouseDragged: "rightMouseDragged event"
        case .keyDown: "keyDown event"
        case .keyUp: "keyUp event"
        case .flagsChanged: "flagsChanged event"
        case .scrollWheel: "scrollWheel event"
        case .tabletPointer: "tabletPointer event"
        case .tabletProximity: "tabletProximity event"
        case .otherMouseDown: "otherMouseDown event"
        case .otherMouseUp: "otherMouseUp event"
        case .otherMouseDragged: "otherMouseDragged event"
        case .tapDisabledByTimeout: "tapDisabledByTimeout event"
        case .tapDisabledByUserInput: "tapDisabledByUserInput event"
        @unknown default: "unknown event"
        }
    }
}

// MARK: - CGMouseButton Helpers

private extension CGMouseButton {
    /// A string to use for logging purposes.
    var logString: String {
        switch self {
        case .left: "left mouse button"
        case .right: "right mouse button"
        case .center: "center mouse button"
        @unknown default: "unknown mouse button"
        }
    }

    /// The equivalent down and up button states for menu bar item click events.
    var buttonStates: (down: MenuBarItemEventButtonState, up: MenuBarItemEventButtonState) {
        switch self {
        case .left: (.leftMouseDown, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseUp)
        default: (.otherMouseDown, .otherMouseUp)
        }
    }
}

// MARK: - CGEvent Constructor

private extension CGEvent {
    /// Returns an event that can be sent to the given menu bar item.
    ///
    /// - Parameters:
    ///   - type: The type of the event.
    ///   - location: The location of the event. Does not need to be within the bounds of the item.
    ///   - item: The target item of the event.
    ///   - pid: The target process identifier of the event. Does not need to be the item's `ownerPID`.
    ///   - source: The source of the event.
    class func menuBarItemEvent(type: MenuBarItemEventType, location: CGPoint, item: MenuBarItem, pid: pid_t, source: CGEventSource) -> CGEvent? {
        let mouseType = type.cgEventType
        let mouseButton = type.mouseButton

        guard let event = CGEvent(mouseEventSource: source, mouseType: mouseType, mouseCursorPosition: location, mouseButton: mouseButton) else {
            return nil
        }

        event.flags = type.cgEventFlags

        let targetPID = Int64(pid)
        let userData = Int64(truncatingIfNeeded: Int(bitPattern: ObjectIdentifier(event)))
        let windowID = Int64(item.windowID)

        event.setIntegerValueField(.eventTargetUnixProcessID, value: targetPID)
        event.setIntegerValueField(.eventSourceUserData, value: userData)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: windowID)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: windowID)
        event.setIntegerValueField(.windowID, value: windowID)

        if case .click = type {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
        }

        return event
    }
}

// MARK: - Logger

private extension Logger {
    /// The logger to use for the menu bar item manager.
    static let itemManager = Logger(category: "MenuBarItemManager")
}
