//
//  ControlItem.swift
//  Ice
//

import Cocoa
import Combine

/// A status item that controls a section in the menu bar.
@MainActor
final class ControlItem {
    /// Possible identifiers for control items.
    enum Identifier: String, CaseIterable {
        case iceIcon = "SItem"
        case hidden = "HItem"
        case alwaysHidden = "AHItem"
    }

    /// Possible hiding states for control items.
    enum HidingState {
        case hideItems, showItems
    }

    /// Possible lengths for control items.
    enum Lengths {
        static let standard: CGFloat = NSStatusItem.variableLength

        /// The length of a control item that is hiding its section.
        @MainActor
        static var expanded: CGFloat {
            if HostedMenuBar.isActive {
                // The system drops items that are too long, instead of pushing
                // the items to their left off the screen.
                HostedMenuBar.maximumItemLength
            } else {
                10_000
            }
        }

        /// The length of a spacer that is not needed, on systems where menu bar
        /// items are hosted by the system. It is longer than half of any screen,
        /// so the system doesn't lay it out.
        static let removed: CGFloat = 10_000
    }

    /// The control item's hiding state (`@Published`).
    @Published var state = HidingState.hideItems

    /// A Boolean value that indicates whether the control item is visible (`@Published`).
    @Published var isVisible = true

    /// The frame of the control item's window (`@Published`).
    @Published private(set) var windowFrame: CGRect?

    /// A Boolean value that indicates whether the control item's section is
    /// temporarily shown, regardless of its hiding state (`@Published`).
    ///
    /// This is only used on systems where menu bar items are hosted by the
    /// system. See ``HostedMenuBar`` for more information.
    @Published var isForcedShown = false

    /// The hiding state that is currently applied to the status item.
    var effectiveState: HidingState {
        isForcedShown ? .showItems : state
    }

    /// The shared app state.
    private weak var appState: AppState?

    /// The control item's underlying status item.
    private let statusItem: NSStatusItem

    /// A horizontal constraint for the control item's content view.
    private let constraint: NSLayoutConstraint?

    /// Additional status items that sit directly to the left of a section
    /// divider, and are expanded alongside it to push the items in its section
    /// off the screen. The first spacer is the closest to the divider.
    ///
    /// Only the first ``HostedMenuBar/requiredSpacerCount`` spacers are added
    /// to the menu bar. This is only used on systems where menu bar items are
    /// hosted by the system. See ``HostedMenuBar`` for more information.
    private let spacers: [NSStatusItem]

    /// The horizontal constraints for the spacers' content views.
    private let spacerConstraints: [NSLayoutConstraint?]

    /// The hiding state that the lengths were last applied for.
    private(set) var appliedLengthState: HidingState?

    /// The second half of a transition between hiding states that is waiting
    /// to be applied.
    private var lengthTransitionWork: DispatchWorkItem?

    /// A Boolean value that indicates whether the lengths are scheduled to be
    /// applied on the next pass of the run loop.
    private var isApplyLengthsScheduled = false

    /// The control item's identifier.
    private let identifier: Identifier

    /// Storage for internal observers.
    private var cancellables = Set<AnyCancellable>()

    /// The menu bar section associated with the control item.
    private weak var section: MenuBarSection? {
        appState?.menuBarManager.sections.first { $0.controlItem === self }
    }

    /// The control item's window.
    var window: NSWindow? {
        statusItem.button?.window
    }

    /// The identifier of the control item's window.
    var windowID: CGWindowID? {
        if HostedMenuBar.isActive {
            let info = MenuBarItemInfo(namespace: .ice, title: identifier.rawValue)
            return HostedMenuBarRegistry.shared.record(for: info)?.windowID
        }
        guard let window else {
            return nil
        }
        return CGWindowID(exactly: window.windowNumber)
    }

    /// The autosave names of the control item's spacers that are in the menu
    /// bar, starting with the one closest to the control item.
    var activeSpacerAutosaveNames: [String] {
        activeSpacers.map { $0.autosaveName as String }
    }

    /// The control item's spacers that are in the menu bar, starting with the
    /// one closest to the control item.
    private var activeSpacers: [NSStatusItem] {
        spacers.filter { $0.isVisible }
    }

    /// Returns the autosave name of the spacer at the given index.
    private static func spacerAutosaveName(for identifier: Identifier, index: Int) -> String {
        let name = identifier.rawValue + HostedMenuBarRegistry.spacerTitleSuffix
        return index == 0 ? name : "\(name)-\(index + 1)"
    }

    /// A Boolean value that indicates whether the control item serves as
    /// a divider between sections.
    var isSectionDivider: Bool {
        identifier != .iceIcon
    }

    /// A Boolean value that indicates whether the control item performs its
    /// action when it is clicked.
    ///
    /// Expanded section dividers disable their cells.
    var respondsToClicks: Bool {
        statusItem.button?.cell?.isEnabled ?? false
    }

    /// A Boolean value that indicates whether the control item is currently
    /// displayed in the menu bar.
    var isAddedToMenuBar: Bool {
        statusItem.isVisible
    }

    /// Creates a control item with the given identifier and app state.
    init(identifier: Identifier, appState: AppState) {
        let autosaveName = identifier.rawValue

        // If the status item doesn't have a preferred position, set it
        // according to the identifier.
        if StatusItemDefaults[.preferredPosition, autosaveName] == nil {
            switch identifier {
            case .iceIcon:
                StatusItemDefaults[.preferredPosition, autosaveName] = 0
            case .hidden:
                StatusItemDefaults[.preferredPosition, autosaveName] = 1
            case .alwaysHidden:
                break
            }
        }

        self.statusItem = NSStatusBar.system.statusItem(withLength: 0)
        self.statusItem.autosaveName = autosaveName
        // Used to identify the item through the Accessibility API on systems
        // where menu bar items are hosted by the system.
        self.statusItem.button?.setAccessibilityIdentifier(autosaveName)
        self.identifier = identifier
        self.appState = appState

        // This could break in a new macOS release, but we need this constraint in order to be
        // able to hide the control item when the `ShowSectionDividers` setting is disabled. A
        // previous implementation used the status item's `isVisible` property, which was more
        // robust, but would completely remove the control item. With the current set of
        // features, we need to be able to accurately retrieve the items for each section, so
        // we need the control item to always be present to act as a delimiter. The new solution
        // is to remove the constraint that prevents status items from having a length of zero,
        // then resize the content view. FIXME: Find a replacement for this.
        self.constraint = Self.findWidthConstraint(for: statusItem)

        // Create the spacers immediately after the control item, in order. New
        // items are added to the left of the existing ones, so new installations
        // start out with the spacers lined up directly to the control item's left.
        if HostedMenuBar.isActive && identifier != .iceIcon {
            let spacers = (0..<HostedMenuBar.maximumSpacerCount).map { index in
                let spacer = NSStatusBar.system.statusItem(withLength: 0)
                spacer.autosaveName = Self.spacerAutosaveName(for: identifier, index: index)
                spacer.button?.setAccessibilityIdentifier(spacer.autosaveName as String)
                spacer.button?.cell?.isEnabled = false
                return spacer
            }
            self.spacers = spacers
            self.spacerConstraints = spacers.map { Self.findWidthConstraint(for: $0) }
        } else {
            self.spacers = []
            self.spacerConstraints = []
        }

        configureStatusItem()
    }

    /// Returns the constraint that prevents the given status item from having a
    /// length of zero.
    private static func findWidthConstraint(for statusItem: NSStatusItem) -> NSLayoutConstraint? {
        guard
            let button = statusItem.button,
            let constraints = button.window?.contentView?.constraintsAffectingLayout(for: .horizontal),
            let constraint = constraints.first(where: Predicates.controlItemConstraint(button: button))
        else {
            return nil
        }
        assert(constraints.filter(Predicates.controlItemConstraint(button: button)).count == 1)
        return constraint
    }

    /// Removes the status item without clearing its stored position.
    deinit {
        // Removing the status item has the unwanted side effect of deleting
        // the preferredPosition. Cache and restore it.
        let autosaveName = statusItem.autosaveName as String
        let cached = StatusItemDefaults[.preferredPosition, autosaveName]
        NSStatusBar.system.removeStatusItem(statusItem)
        StatusItemDefaults[.preferredPosition, autosaveName] = cached
        for spacer in spacers {
            NSStatusBar.system.removeStatusItem(spacer)
        }
    }

    /// Configures the internal observers for the control item.
    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        Publishers.CombineLatest($state, $isForcedShown)
            .sink { [weak self] (state, isForcedShown) in
                self?.updateStatusItem(with: isForcedShown ? .showItems : state)
            }
            .store(in: &c)

        Publishers.CombineLatest3($isVisible, $state, $isForcedShown)
            .sink { [weak self] _ in
                guard let self else {
                    return
                }
                if HostedMenuBar.isActive {
                    // The published values change in several steps when the state
                    // changes, so apply them together once they have settled.
                    scheduleApplyLengths()
                } else {
                    applyLengths()
                }
            }
            .store(in: &c)

        constraint?.publisher(for: \.isActive)
            .removeDuplicates()
            .sink { [weak self] isActive in
                self?.isVisible = isActive
            }
            .store(in: &c)

        statusItem.publisher(for: \.isVisible)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isVisible in
                guard let self else {
                    return
                }

                // The spacers are only needed while the control item is in the menu bar.
                updateSpacerVisibility()

                guard
                    let appState,
                    let section
                else {
                    return
                }

                let manager = appState.settingsManager.hotkeySettingsManager

                let hotkey: Hotkey? = switch section.name {
                case .visible: nil
                case .hidden: manager.hotkey(withAction: .toggleHiddenSection)
                case .alwaysHidden: manager.hotkey(withAction: .toggleAlwaysHiddenSection)
                }

                guard let hotkey else {
                    return
                }

                if isVisible {
                    hotkey.enable()
                } else {
                    hotkey.disable()
                }
            }
            .store(in: &c)

        window?.publisher(for: \.frame)
            .sink { [weak self] frame in
                guard
                    let self,
                    let screen = window?.screen,
                    screen.frame.intersects(frame)
                else {
                    return
                }
                windowFrame = frame
            }
            .store(in: &c)

        if HostedMenuBar.isActive {
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else {
                        return
                    }
                    // The maximum length of the expanded items, and the number of
                    // spacers, depend on the widths of the screens.
                    let addedSpacer = updateSpacerVisibility()
                    reapplyLengths()
                    if addedSpacer, let appState {
                        // A spacer that is added to the menu bar needs to be moved
                        // next to the other spacers.
                        Task {
                            try? await Task.sleep(for: .seconds(1))
                            await appState.itemManager.arrangeHostedControlItems()
                        }
                    }
                }
                .store(in: &c)
        }

        if let appState {
            appState.settingsManager.generalSettingsManager.$showIceIcon
                .receive(on: DispatchQueue.main)
                .sink { [weak self] showIceIcon in
                    guard
                        let self,
                        !isSectionDivider
                    else {
                        return
                    }
                    if showIceIcon {
                        addToMenuBar()
                    } else {
                        removeFromMenuBar()
                    }
                }
                .store(in: &c)

            appState.settingsManager.generalSettingsManager.$iceIcon
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else {
                        return
                    }
                    updateStatusItem(with: state)
                }
                .store(in: &c)

            appState.settingsManager.generalSettingsManager.$customIceIconIsTemplate
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else {
                        return
                    }
                    updateStatusItem(with: state)
                }
                .store(in: &c)

            appState.settingsManager.generalSettingsManager.$useIceBar
                .receive(on: DispatchQueue.main)
                .sink { [weak self] useIceBar in
                    guard
                        let self,
                        let button = statusItem.button
                    else {
                        return
                    }
                    if useIceBar {
                        button.sendAction(on: [.leftMouseDown, .rightMouseUp])
                    } else {
                        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                    }
                }
                .store(in: &c)

            appState.settingsManager.advancedSettingsManager.$showSectionDividers
                .receive(on: DispatchQueue.main)
                .sink { [weak self] shouldShow in
                    guard
                        let self,
                        isSectionDivider,
                        state == .showItems
                    else {
                        return
                    }
                    isVisible = shouldShow
                }
                .store(in: &c)

            appState.settingsManager.advancedSettingsManager.$enableAlwaysHiddenSection
                .receive(on: DispatchQueue.main)
                .sink { [weak self] enable in
                    guard
                        let self,
                        identifier == .alwaysHidden
                    else {
                        return
                    }
                    if enable {
                        addToMenuBar()
                    } else {
                        removeFromMenuBar()
                    }
                }
                .store(in: &c)
        }

        cancellables = c
    }

    /// Sets the initial configuration for the status item.
    private func configureStatusItem() {
        defer {
            configureCancellables()
            updateStatusItem(with: state)
        }
        guard let button = statusItem.button else {
            return
        }
        button.target = self
        button.action = #selector(performAction)
    }

    /// Updates the appearance of the status item using the given hiding state.
    private func updateStatusItem(with state: HidingState) {
        guard
            let appState,
            let section,
            let button = statusItem.button
        else {
            return
        }

        switch section.name {
        case .visible:
            isVisible = true
            // Enable the cell, as it may have been previously disabled.
            button.cell?.isEnabled = true
            let icon = appState.settingsManager.generalSettingsManager.iceIcon
            // We can usually just set the image directly from the icon.
            button.image = switch state {
            case .hideItems: icon.hidden.nsImage(for: appState)
            case .showItems: icon.visible.nsImage(for: appState)
            }
            if
                case .custom = icon.name,
                let originalImage = button.image
            {
                // Custom icons need to be resized to fit inside the button.
                let originalWidth = originalImage.size.width
                let originalHeight = originalImage.size.height
                let ratio = max(originalWidth / 25, originalHeight / 17)
                let newSize = CGSize(width: originalWidth / ratio, height: originalHeight / ratio)
                button.image = originalImage.resized(to: newSize)
            }
        case .hidden, .alwaysHidden:
            switch state {
            case .hideItems:
                isVisible = true
                // Prevent the cell from highlighting while expanded.
                button.cell?.isEnabled = false
                // Cell still sometimes briefly flashes on expansion unless manually unhighlighted.
                button.isHighlighted = false
                button.image = nil
            case .showItems:
                isVisible = appState.settingsManager.advancedSettingsManager.showSectionDividers
                // Enable the cell, as it may have been previously disabled.
                button.cell?.isEnabled = true
                if HostedMenuBar.isActive {
                    // The length of the divider is applied after a delay, so the
                    // image would be drawn inside the expanded divider. Set it when
                    // the divider has collapsed.
                    button.image = nil
                    return
                }
                button.image = dividerImage(for: section.name, appState: appState)
            }
        }
    }

    /// Returns the image of a section divider that is shown.
    private func dividerImage(for name: MenuBarSection.Name, appState: AppState) -> NSImage? {
        switch name {
        case .hidden: ControlItemImage.builtin(.chevronLarge).nsImage(for: appState)
        case .alwaysHidden: ControlItemImage.builtin(.chevronSmall).nsImage(for: appState)
        case .visible: nil
        }
    }

    /// Performs the control item's action.
    @objc private func performAction() {
        guard
            let appState,
            let event = NSApp.currentEvent
        else {
            return
        }
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            if NSEvent.modifierFlags == .control {
                statusItem.showMenu(createMenu(with: appState))
            } else if
                NSEvent.modifierFlags == .option,
                appState.settingsManager.advancedSettingsManager.canToggleAlwaysHiddenSection
            {
                if let alwaysHiddenSection = appState.menuBarManager.section(withName: .alwaysHidden) {
                    alwaysHiddenSection.toggle()
                }
            } else if appState.menuBarManager.claimControlItemClickToggle() {
                section?.toggle()
            }
        case .rightMouseUp:
            statusItem.showMenu(createMenu(with: appState))
        default:
            break
        }
    }

    /// Creates a menu to show under the control item.
    private func createMenu(with appState: AppState) -> NSMenu {
        func hotkey(withAction action: HotkeyAction) -> Hotkey? {
            let hotkeySettingsManager = appState.settingsManager.hotkeySettingsManager
            return hotkeySettingsManager.hotkey(withAction: action)
        }

        let menu = NSMenu(title: "Ice")

        let settingsItem = NSMenuItem(
            title: "Ice Settings…",
            action: #selector(AppDelegate.openSettingsWindow),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = .command
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let searchItem = NSMenuItem(
            title: "Search Menu Bar Items",
            action: #selector(showSearchPanel),
            keyEquivalent: ""
        )
        searchItem.target = self
        if
            let hotkey = hotkey(withAction: .searchMenuBarItems),
            let keyCombination = hotkey.keyCombination
        {
            searchItem.keyEquivalent = keyCombination.key.keyEquivalent
            searchItem.keyEquivalentModifierMask = keyCombination.modifiers.nsEventFlags
        }
        menu.addItem(searchItem)

        menu.addItem(.separator())

        // Add menu items to toggle the hidden and always-hidden sections.
        let sectionNames: [MenuBarSection.Name] = [.hidden, .alwaysHidden]
        for name in sectionNames {
            guard
                let section = appState.menuBarManager.section(withName: name),
                section.controlItem.isAddedToMenuBar
            else {
                // Section doesn't exist, or is disabled.
                continue
            }
            let item = NSMenuItem(
                title: "\(section.isHidden ? "Show" : "Hide") the \(name.displayString) Section",
                action: #selector(toggleMenuBarSection),
                keyEquivalent: ""
            )
            item.target = self
            Self.sectionStorage.weakSet(section, for: item)
            switch name {
            case .visible:
                break
            case .hidden:
                if
                    let hotkey = hotkey(withAction: .toggleHiddenSection),
                    let keyCombination = hotkey.keyCombination
                {
                    item.keyEquivalent = keyCombination.key.keyEquivalent
                    item.keyEquivalentModifierMask = keyCombination.modifiers.nsEventFlags
                }
            case .alwaysHidden:
                if
                    let hotkey = hotkey(withAction: .toggleAlwaysHiddenSection),
                    let keyCombination = hotkey.keyCombination
                {
                    item.keyEquivalent = keyCombination.key.keyEquivalent
                    item.keyEquivalentModifierMask = keyCombination.modifiers.nsEventFlags
                }
            }
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let checkForUpdatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        checkForUpdatesItem.target = self
        menu.addItem(checkForUpdatesItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Ice",
            action: #selector(NSApp.terminate),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = .command
        menu.addItem(quitItem)

        return menu
    }

    /// Toggles the menu bar section associated with the given menu item.
    @objc private func toggleMenuBarSection(for menuItem: NSMenuItem) {
        Self.sectionStorage.value(for: menuItem)?.toggle()
    }

    /// Opens the menu bar search panel.
    @objc private func showSearchPanel() {
        guard
            let appState,
            let screen = MenuBarSearchPanel.defaultScreen
        else {
            return
        }
        Task {
            await appState.menuBarManager.searchPanel.show(on: screen)
        }
    }

    /// Opens the settings window and checks for app updates.
    @objc private func checkForUpdates() {
        guard let appState else {
            return
        }
        appState.updatesManager.checkForUpdates()
    }

    /// Adds the control item to the menu bar.
    func addToMenuBar() {
        guard !isAddedToMenuBar else {
            return
        }
        statusItem.isVisible = true
        updateSpacerVisibility()
    }

    /// Removes the control item from the menu bar.
    func removeFromMenuBar() {
        guard isAddedToMenuBar else {
            return
        }
        // Setting `statusItem.isVisible` to `false` has the unwanted side
        // effect of deleting the preferredPosition. Cache and restore it.
        let autosaveName = statusItem.autosaveName as String
        let cached = StatusItemDefaults[.preferredPosition, autosaveName]
        statusItem.isVisible = false
        StatusItemDefaults[.preferredPosition, autosaveName] = cached
        updateSpacerVisibility()
    }
}

// MARK: - Hosted Menu Bar Support

extension ControlItem {
    /// A Boolean value that indicates whether the control item has a spacer
    /// that is currently in the menu bar.
    var hasActiveSpacer: Bool {
        !activeSpacers.isEmpty
    }

    /// The windows of the control item's spacers that are in the menu bar.
    var activeSpacerWindows: [NSWindow] {
        activeSpacers.compactMap { $0.button?.window }
    }

    /// Adds the number of spacers that the current screens require to the menu
    /// bar, and removes the others.
    ///
    /// - Returns: A Boolean value that indicates whether a spacer was added.
    @discardableResult
    func updateSpacerVisibility() -> Bool {
        guard !spacers.isEmpty else {
            return false
        }
        let count = isAddedToMenuBar ? HostedMenuBar.requiredSpacerCount : 0
        var addedSpacer = false
        for (index, spacer) in spacers.enumerated() {
            let shouldBeVisible = index < count
            if spacer.isVisible != shouldBeVisible {
                spacer.isVisible = shouldBeVisible
                addedSpacer = addedSpacer || shouldBeVisible
            }
        }
        updateSpacer(for: effectiveState)
        return addedSpacer
    }

    /// Schedules the lengths of the control item and its spacer to be applied
    /// on the next pass of the run loop.
    private func scheduleApplyLengths() {
        guard !isApplyLengthsScheduled else {
            return
        }
        isApplyLengthsScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            isApplyLengthsScheduled = false
            applyLengths()
        }
    }

    /// Applies the lengths of the control item and its spacer for the current
    /// hiding state.
    ///
    /// On systems where menu bar items are hosted by the system, every change of
    /// an item's length is animated, and the system applies the changes to the
    /// control item and its spacer separately, in an unpredictable order. Items
    /// that are hidden appear as soon as they fit in the menu bar, so depending
    /// on the length of the application menus, they would either fade in at their
    /// final location or slide in along with the shrinking control item. Apply
    /// the changes in a fixed order with a delay, so that showing the items always
    /// slides them in from the left, and hiding them always slides them out to
    /// the left before they disappear.
    private func applyLengths() {
        let state = effectiveState
        let previousState = appliedLengthState
        if isSectionDivider, previousState != nil, previousState != state {
            appState?.menuBarManager.hostedSectionDividerWillApplyLengths()
        }
        appliedLengthState = state

        guard
            HostedMenuBar.isActive,
            hasActiveSpacer,
            let previousState,
            previousState != state || lengthTransitionWork != nil
        else {
            reapplyLengths()
            return
        }

        lengthTransitionWork?.cancel()

        let work: DispatchWorkItem
        let delay: TimeInterval
        switch state {
        case .showItems:
            // Collapse the spacer first, so that the hidden items are laid out
            // against the expanded control item, then collapse the control item.
            updateSpacer(for: .showItems)
            work = DispatchWorkItem { [weak self] in
                self?.lengthTransitionWork = nil
                self?.applyControlItemLength()
            }
            delay = 0.06
        case .hideItems:
            // Expand the control item first, pushing the items to the left, then
            // expand the spacer once the animation has finished, so that the items
            // that are still visible are dropped from the menu bar.
            applyControlItemLength()
            work = DispatchWorkItem { [weak self] in
                guard let self else {
                    return
                }
                lengthTransitionWork = nil
                updateSpacer(for: effectiveState)
            }
            delay = 0.5
        }
        lengthTransitionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Applies the length of the control item for the current hiding state.
    private func applyControlItemLength() {
        guard let section else {
            return
        }
        if isVisible {
            statusItem.length = switch section.name {
            case .visible: Lengths.standard
            case .hidden, .alwaysHidden:
                switch effectiveState {
                case .hideItems: Lengths.expanded
                case .showItems: Lengths.standard
                }
            }
            constraint?.isActive = true
            if
                isSectionDivider,
                effectiveState == .showItems,
                let appState,
                let button = statusItem.button
            {
                button.image = dividerImage(for: section.name, appState: appState)
            }
        } else {
            statusItem.length = 0
            constraint?.isActive = false
            if let window {
                var size = window.frame.size
                size.width = 1
                window.setContentSize(size)
            }
        }
    }

    /// A Boolean value that indicates whether the spacers stay laid out while
    /// the section is shown.
    ///
    /// Spacers are normally removed from the layout while their section is shown,
    /// but Ice needs them while it is surveying or arranging the items, in order
    /// to make sure that they are lined up next to their divider.
    private var isSpacerLaidOutWhileShown: Bool {
        appState?.menuBarManager.isLayingOutSpacers ?? false
    }

    /// Updates the lengths of the spacers for the given hiding state.
    private func updateSpacer(for state: HidingState) {
        let length = HostedMenuBar.maximumItemLength
        for (spacer, constraint) in zip(spacers, spacerConstraints) where spacer.isVisible {
            if state == .hideItems && isAddedToMenuBar {
                constraint?.isActive = true
                spacer.length = length
            } else if isSpacerLaidOutWhileShown {
                // Collapse the spacer, so that its position can be verified.
                spacer.length = 0
                constraint?.isActive = false
                if let window = spacer.button?.window {
                    var size = window.frame.size
                    size.width = 1
                    window.setContentSize(size)
                }
            } else {
                // The system doesn't lay out an item that is wider than half of
                // the screen, without affecting the other items. A collapsed item
                // would still take up space on displays other than the active one,
                // where the system adds its usual padding around each item.
                constraint?.isActive = true
                spacer.length = Self.Lengths.removed
            }
        }
    }

    /// Reapplies the lengths of the control item and its spacer.
    ///
    /// - Parameter force: A Boolean value that indicates whether to send the
    ///   lengths to the system even if they haven't changed. The system resets
    ///   the lengths of items with a length of zero when the items in the menu
    ///   bar are rearranged, without the status items being aware of it.
    func reapplyLengths(force: Bool = false) {
        lengthTransitionWork?.cancel()
        lengthTransitionWork = nil
        if force {
            constraint?.isActive = true
            statusItem.length = 1
            for (spacer, constraint) in zip(spacers, spacerConstraints) where spacer.isVisible {
                constraint?.isActive = true
                spacer.length = 1
            }
            // Apply the actual lengths on the next pass, so that the change is
            // sent to the system.
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                updateSpacer(for: effectiveState)
                applyControlItemLength()
            }
            return
        }
        updateSpacer(for: effectiveState)
        applyControlItemLength()
    }

    /// Temporarily gives the spacers, and a hidden divider, a width that can be
    /// dragged with the mouse.
    ///
    /// - Parameter isGrabbable: A Boolean value that indicates whether the items
    ///   should be given a grabbable width. Passing `false` restores the lengths
    ///   for the current hiding state.
    func setSpacerGrabbable(_ isGrabbable: Bool) {
        guard isGrabbable else {
            reapplyLengths()
            return
        }
        for (spacer, constraint) in zip(spacers, spacerConstraints) where spacer.isVisible {
            constraint?.isActive = true
            spacer.length = 24
        }
        if isSectionDivider && !isVisible {
            // Hidden dividers have a length of zero, so they can't be dragged either.
            constraint?.isActive = true
            statusItem.length = 24
        }
    }
}

private extension ControlItem {
    /// Storage for menu items that toggle a menu bar section.
    ///
    /// When one of these menu items is created, its section is stored here.
    /// When its action is invoked, the section is retrieved from storage.
    static let sectionStorage = ObjectStorage<MenuBarSection>()
}

// MARK: - Logger
private extension Logger {
    /// The logger to use for control items.
    static let controlItem = Logger(category: "ControlItem")
}
