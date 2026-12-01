//
//  MenuBarManager.swift
//  Ice
//

import AXSwift
import Combine
import SwiftUI

/// Manager for the state of the menu bar.
@MainActor
final class MenuBarManager: ObservableObject {
    /// Information for the menu bar's average color.
    @Published private(set) var averageColorInfo: MenuBarAverageColorInfo?

    /// A Boolean value that indicates whether the menu bar is either always hidden
    /// by the system, or automatically hidden and shown by the system based on the
    /// location of the mouse.
    @Published private(set) var isMenuBarHiddenBySystem = false

    /// A Boolean value that indicates whether the menu bar is hidden by the system
    /// according to a value stored in UserDefaults.
    @Published private(set) var isMenuBarHiddenBySystemUserDefaults = false

    /// The shared app state.
    private weak var appState: AppState?

    /// Storage for internal observers.
    private var cancellables = Set<AnyCancellable>()

    /// A Boolean value that indicates whether the application menus are hidden.
    private var isHidingApplicationMenus = false

    /// The managed sections in the menu bar.
    private(set) var sections = [MenuBarSection]()

    /// The reasons that all sections are currently forced to be shown.
    ///
    /// This is only used on systems where menu bar items are hosted by the
    /// system. See ``HostedMenuBar`` for more information.
    private var forcedShowReasons = Set<HostedForcedShowReason>()

    /// The last time that the forced shown state of the sections changed.
    private var lastForcedShowChangeDate = Date.distantPast

    /// The curtain that covers the menu bar while sections are shown or hidden.
    ///
    /// This is only used on systems where menu bar items are hosted by the
    /// system. See ``HostedMenuBarCurtain`` for more information.
    let hostedCurtain = HostedMenuBarCurtain()

    /// A Boolean value that indicates whether the curtain has already been
    /// prepared for the current pass of the run loop.
    private var isPreparingHostedCurtain = false

    /// The time of the last left mouse down event that the app has observed,
    /// in seconds since system startup.
    var lastLeftMouseDownTime: TimeInterval?

    /// The time of the last click on a control item that toggled a section,
    /// in seconds since system startup.
    private var lastControlItemToggleTime: TimeInterval?

    /// The time of the last click in an empty area of the menu bar that toggled
    /// a section, in seconds since system startup.
    private var lastShowOnClickToggleTime: TimeInterval?

    /// The time of the mouse down event of the last click in an empty area of
    /// the menu bar that toggled a section, in seconds since system startup.
    private var lastShowOnClickMouseDownTime: TimeInterval?

    /// The panel that contains the Ice Bar interface.
    let iceBarPanel: IceBarPanel

    /// The panel that contains the menu bar search interface.
    let searchPanel: MenuBarSearchPanel

    /// A Boolean value that indicates whether the manager can update its stored
    /// information for the menu bar's average color.
    private var canUpdateAverageColorInfo: Bool {
        appState?.settingsWindow?.isVisible == true
    }

    /// Initializes a new menu bar manager instance.
    init(appState: AppState) {
        self.iceBarPanel = IceBarPanel(appState: appState)
        self.searchPanel = MenuBarSearchPanel(appState: appState)
        self.appState = appState
    }

    /// Performs the initial setup of the menu bar manager.
    func performSetup() {
        initializeSections()
        configureCancellables()
        configureHostedCurtain()
        iceBarPanel.performSetup()
    }

    /// Performs the initial setup of the menu bar manager's sections.
    private func initializeSections() {
        // Make sure initialization can only happen once.
        guard sections.isEmpty else {
            Logger.menuBarManager.warning("Sections already initialized")
            return
        }

        guard let appState else {
            Logger.menuBarManager.error("Error initializing menu bar sections: Missing app state")
            return
        }

        sections = [
            MenuBarSection(name: .visible, appState: appState),
            MenuBarSection(name: .hidden, appState: appState),
            MenuBarSection(name: .alwaysHidden, appState: appState),
        ]
    }

    /// Configures the internal observers for the manager.
    private func configureCancellables() {
        var c = Set<AnyCancellable>()

        NSApp.publisher(for: \.currentSystemPresentationOptions)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] options in
                guard let self else {
                    return
                }
                let hidden = options.contains(.hideMenuBar) || options.contains(.autoHideMenuBar)
                isMenuBarHiddenBySystem = hidden
            }
            .store(in: &c)

        if
            let hiddenSection = section(withName: .alwaysHidden),
            let window = hiddenSection.controlItem.window
        {
            window.publisher(for: \.frame)
                .map { $0.origin.y }
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard
                        let self,
                        let isMenuBarHidden = Defaults.globalDomain["_HIHideMenuBar"] as? Bool
                    else {
                        return
                    }
                    isMenuBarHiddenBySystemUserDefaults = isMenuBarHidden
                }
                .store(in: &c)
        }

        // Handle the `focusedApp` rehide strategy.
        NSWorkspace.shared.publisher(for: \.frontmostApplication)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if
                    let self,
                    let appState,
                    case .focusedApp = appState.settingsManager.generalSettingsManager.rehideStrategy,
                    let hiddenSection = section(withName: .hidden),
                    !appState.eventManager.isMouseInsideMenuBar
                {
                    Task {
                        try await Task.sleep(for: .seconds(0.1))
                        hiddenSection.hide()
                    }
                }
            }
            .store(in: &c)

        appState?.settingsWindow?.publisher(for: \.isVisible)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateAverageColorInfo()
            }
            .store(in: &c)

        Timer.publish(every: 5, on: .main, in: .default)
            .autoconnect()
            .sink { [weak self] _ in
                self?.updateAverageColorInfo()
            }
            .store(in: &c)

        // On systems where menu bar items are hosted by the system, apps whose
        // items are all hidden can't be told apart from apps without items, so
        // look for new items whenever a section is shown.
        if HostedMenuBar.isActive {
            Publishers.MergeMany(sections.map { $0.controlItem.$state })
                .filter { $0 == .showItems }
                .debounce(for: 0.6, scheduler: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let appState = self?.appState else {
                        return
                    }
                    Task {
                        await HostedMenuBarRegistry.shared.refreshInBackground(full: true)
                        await appState.itemManager.cacheItemsIfNeeded()
                    }
                }
                .store(in: &c)
        }

        // Hide application menus when a section is shown (if applicable).
        Publishers.MergeMany(sections.map { $0.controlItem.$state })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard
                    let self,
                    let appState
                else {
                    return
                }

                // Don't continue if:
                //   * The "HideApplicationMenus" setting isn't enabled.
                //   * The menu bar is hidden by the system.
                //   * The active space is fullscreen.
                //   * The settings window is visible.
                guard
                    appState.settingsManager.advancedSettingsManager.hideApplicationMenus,
                    !isMenuBarHiddenBySystem,
                    !appState.isActiveSpaceFullscreen,
                    appState.settingsWindow?.isVisible == false
                else {
                    return
                }

                if sections.contains(where: { $0.controlItem.state == .showItems }) {
                    guard let screen = NSScreen.main else {
                        return
                    }

                    let displayID = screen.displayID

                    // Get the application menu frame for the display.
                    guard let applicationMenuFrame = getApplicationMenuFrame(for: displayID) else {
                        return
                    }

                    // Get all items.
                    var items = MenuBarItem.getMenuBarItems(on: displayID, onScreenOnly: false, activeSpaceOnly: true)

                    // Filter the items down according to the currently enabled/shown sections.
                    if
                        let alwaysHiddenSection = section(withName: .alwaysHidden),
                        alwaysHiddenSection.isEnabled
                    {
                        if alwaysHiddenSection.controlItem.state == .hideItems {
                            if let alwaysHiddenControlItem = items.firstIndex(matching: .alwaysHiddenControlItem).map({ items.remove(at: $0) }) {
                                items.trimPrefix { $0.frame.maxX <= alwaysHiddenControlItem.frame.minX }
                            }
                        }
                    } else {
                        if let hiddenControlItem = items.firstIndex(matching: .hiddenControlItem).map({ items.remove(at: $0) }) {
                            items.trimPrefix { $0.frame.maxX <= hiddenControlItem.frame.minX }
                        }
                    }

                    // Get the leftmost item on the screen.
                    guard let leftmostItem = items.min(by: { $0.frame.minX < $1.frame.minX }) else {
                        return
                    }

                    // If the minX of the item is less than or equal to the maxX of the
                    // application menu frame, activate the app to hide the menu.
                    if leftmostItem.frame.minX <= applicationMenuFrame.maxX {
                        hideApplicationMenus()
                    }
                } else if isHidingApplicationMenus {
                    showApplicationMenus()
                }
            }
            .store(in: &c)

        cancellables = c
    }

    /// Updates the ``averageColorInfo`` property with the current average color
    /// of the menu bar.
    func updateAverageColorInfo() {
        guard
            canUpdateAverageColorInfo,
            let screen = appState?.settingsWindow?.screen
        else {
            return
        }

        let image: CGImage?
        let source: MenuBarAverageColorInfo.Source

        let windows = WindowInfo.getOnScreenWindows(excludeDesktopWindows: false)
        let displayID = screen.displayID

        if let window = WindowInfo.getMenuBarWindow(from: windows, for: displayID) {
            var bounds = window.frame
            bounds.size.height = 1
            bounds.origin.x = bounds.maxX - (bounds.width / 4)
            bounds.size.width /= 4

            image = ScreenCapture.captureWindow(window.windowID, screenBounds: bounds, option: .nominalResolution)
            source = .menuBarWindow
        } else if let window = WindowInfo.getWallpaperWindow(from: windows, for: displayID) {
            var bounds = window.frame
            bounds.size.height = 1
            bounds.origin.x = bounds.midX
            bounds.size.width /= 2

            image = ScreenCapture.captureWindow(window.windowID, screenBounds: bounds, option: .nominalResolution)
            source = .desktopWallpaper
        } else {
            return
        }

        guard
            let image,
            let color = image.averageColor(makeOpaque: true)
        else {
            return
        }

        let info = MenuBarAverageColorInfo(color: color, source: source)

        if averageColorInfo != info {
            averageColorInfo = info
        }
    }

    /// Returns a Boolean value that indicates whether the given display
    /// has a valid menu bar.
    func hasValidMenuBar(in windows: [WindowInfo], for display: CGDirectDisplayID) -> Bool {
        guard let menuBarWindow = WindowInfo.getMenuBarWindow(from: windows, for: display) else {
            return false
        }
        let position = menuBarWindow.frame.origin
        do {
            let uiElement = try systemWideElement.elementAtPosition(Float(position.x), Float(position.y))
            return try uiElement?.role() == .menuBar
        } catch {
            return false
        }
    }

    /// Returns the frame of the application menu for the given display.
    func getApplicationMenuFrame(for displayID: CGDirectDisplayID) -> CGRect? {
        let displayBounds = CGDisplayBounds(displayID)

        guard
            let menuBar = try? systemWideElement.elementAtPosition(Float(displayBounds.origin.x), Float(displayBounds.origin.y)),
            let role = try? menuBar.role(),
            role == .menuBar,
            let items: [UIElement] = try? menuBar.arrayAttribute(.children)?.filter({ (try? $0.attribute(.enabled)) == true })
        else {
            return nil
        }

        let itemFrames = items.lazy.compactMap { try? $0.attribute(.frame) as CGRect? }
        let applicationMenuFrame = itemFrames.reduce(.null, CGRectUnion)

        if applicationMenuFrame.width <= 0 {
            return nil
        }

        // The Accessibility API returns the menu bar for the active screen, regardless of the
        // display origin used. This workaround prevents an incorrect frame from being returned
        // for inactive displays in multi-display setups where one display has a notch.
        if
            let mainScreen = NSScreen.main,
            let thisScreen = NSScreen.screens.first(where: { $0.displayID == displayID }),
            thisScreen != mainScreen,
            let notchedScreen = NSScreen.screens.first(where: { $0.hasNotch }),
            let leftArea = notchedScreen.auxiliaryTopLeftArea,
            applicationMenuFrame.width >= leftArea.maxX
        {
            return nil
        }

        return applicationMenuFrame
    }

    /// Shows the right-click menu.
    func showRightClickMenu(at point: CGPoint) {
        let menu = NSMenu(title: "Ice")

        let editItem = NSMenuItem(
            title: "Edit Menu Bar Appearance…",
            action: #selector(showAppearanceEditorPopover),
            keyEquivalent: ""
        )
        editItem.target = self
        menu.addItem(editItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "Ice Settings…",
            action: #selector(AppDelegate.openSettingsWindow),
            keyEquivalent: ","
        )
        menu.addItem(settingsItem)

        menu.popUp(positioning: nil, at: point, in: nil)
    }

    /// Hides the application menus.
    func hideApplicationMenus() {
        guard let appState else {
            Logger.menuBarManager.error("Error hiding application menus: Missing app state")
            return
        }
        Logger.menuBarManager.info("Hiding application menus")
        appState.activate(withPolicy: .regular)
        isHidingApplicationMenus = true
    }

    /// Shows the application menus.
    func showApplicationMenus() {
        guard let appState else {
            Logger.menuBarManager.error("Error showing application menus: Missing app state")
            return
        }
        Logger.menuBarManager.info("Showing application menus")
        appState.deactivate(withPolicy: .accessory)
        isHidingApplicationMenus = false
    }

    /// Toggles the visibility of the application menus.
    func toggleApplicationMenus() {
        if isHidingApplicationMenus {
            showApplicationMenus()
        } else {
            hideApplicationMenus()
        }
    }

    /// Shows the appearance editor popover, centered under the menu bar.
    @objc private func showAppearanceEditorPopover() {
        guard let appState else {
            Logger.menuBarManager.error("Error showing appearance editor popover: Missing app state")
            return
        }
        let panel = MenuBarAppearanceEditorPanel(appState: appState)
        panel.orderFrontRegardless()
        panel.showAppearanceEditorPopover()
    }

    /// Returns the menu bar section with the given name.
    func section(withName name: MenuBarSection.Name) -> MenuBarSection? {
        sections.first { $0.name == name }
    }
}

// MARK: MenuBarManager: BindingExposable
extension MenuBarManager: BindingExposable { }

// MARK: - MenuBarAverageColorInfo

/// Information for the menu bar's average color.
struct MenuBarAverageColorInfo: Hashable {
    enum Source: Hashable {
        case menuBarWindow
        case desktopWallpaper
    }

    var color: CGColor
    var source: Source
}

// MARK: - Hosted Menu Bar Support

/// Reasons that all menu bar sections can be forced to be shown on systems where
/// menu bar items are hosted by the system.
///
/// On these systems, items that are hidden are not laid out at all, so they can't
/// be discovered, captured, moved, or clicked. Ice temporarily shows all sections
/// whenever it needs to do one of these things.
enum HostedForcedShowReason: Hashable {
    /// Ice is surveying the items in the menu bar.
    case survey
    /// Ice is arranging items in the menu bar.
    case arrangingItems
    /// An item is temporarily shown so that it can be interacted with.
    case temporarilyShownItem
}

extension MenuBarManager {
    /// A Boolean value that indicates whether all sections are currently forced
    /// to be shown.
    var isForcingSectionsShown: Bool {
        !forcedShowReasons.isEmpty
    }

    /// Returns a Boolean value that indicates whether the sections are forced to
    /// be shown for the given reason.
    func isForcingSectionsShown(for reason: HostedForcedShowReason) -> Bool {
        forcedShowReasons.contains(reason)
    }

    /// A Boolean value that indicates whether the sections are forced to be shown
    /// in order to survey or arrange the items, which requires the spacers of
    /// the section dividers to be laid out.
    var isLayingOutSpacers: Bool {
        forcedShowReasons.contains(.survey) || forcedShowReasons.contains(.arrangingItems)
    }

    /// Claims the toggle of a section for a click on a control item.
    ///
    /// A click on a control item can also be handled as a click in an empty area
    /// of the menu bar (for example, when the location of the item can't be
    /// determined), which would toggle the section a second time and undo the
    /// first toggle. Only the first toggle for a click is allowed.
    ///
    /// - Returns: A Boolean value that indicates whether the caller should toggle
    ///   the section.
    func claimControlItemClickToggle() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if
            let lastShowOnClickToggleTime,
            let lastLeftMouseDownTime,
            lastShowOnClickToggleTime >= lastLeftMouseDownTime - 0.05,
            now - lastShowOnClickToggleTime < 1
        {
            // The section was already toggled for the current click.
            return false
        }
        lastControlItemToggleTime = now
        return true
    }

    /// Claims the toggle of a section for a click in an empty area of the menu bar.
    ///
    /// - Parameter mouseDownTime: The time of the click's mouse down event,
    ///   in seconds since system startup.
    /// - Returns: A Boolean value that indicates whether the caller should toggle
    ///   the section.
    func claimShowOnClickToggle(mouseDownTime: TimeInterval) -> Bool {
        if
            let lastControlItemToggleTime,
            lastControlItemToggleTime >= mouseDownTime - 0.05
        {
            // A control item was clicked, and has already toggled the section.
            return false
        }
        if
            let lastShowOnClickMouseDownTime,
            abs(mouseDownTime - lastShowOnClickMouseDownTime) < 0.25
        {
            // On systems where menu bar items are hosted by the system, a click
            // can be received both from the system and from the app's own items.
            return false
        }
        lastShowOnClickToggleTime = ProcessInfo.processInfo.systemUptime
        lastShowOnClickMouseDownTime = mouseDownTime
        return true
    }

    /// Adds or removes a reason for forcing all sections to be shown.
    func setSectionsForcedShown(_ shown: Bool, reason: HostedForcedShowReason) {
        guard HostedMenuBar.isActive else {
            return
        }
        let wasForced = isForcingSectionsShown
        let wasArranging = isLayingOutSpacers
        if shown {
            forcedShowReasons.insert(reason)
        } else {
            forcedShowReasons.remove(reason)
        }
        let isForced = isForcingSectionsShown
        guard wasForced != isForced else {
            if wasArranging != isLayingOutSpacers {
                // The spacers are laid out while Ice surveys or arranges the
                // items (see ControlItem), which doesn't change the hiding state.
                for section in sections {
                    section.controlItem.reapplyLengths()
                }
            }
            return
        }
        lastForcedShowChangeDate = .now
        for section in sections {
            section.controlItem.isForcedShown = isForced
        }
    }

    /// A Boolean value that indicates whether a section of Ice is hidden in the
    /// menu bar, according to the hiding states that are being applied.
    var isHostedSectionHidden: Bool {
        sections.contains { section in
            section.controlItem.isSectionDivider &&
            section.isEnabled &&
            section.controlItem.effectiveState == .hideItems
        }
    }

    /// Starts covering the system's overflow indicator while sections are hidden.
    private func configureHostedCurtain() {
        guard HostedMenuBar.isActive else {
            return
        }
        hostedCurtain.onOverflowIndicatorClick = { [weak self] in
            self?.section(withName: .hidden)?.show()
        }
        Timer.publish(every: 0.7, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else {
                    return
                }
                hostedCurtain.updateOverflowIndicatorCovers(isSectionHidden: isHostedSectionHidden)
                // Keep the layouts of the displays current, so that a transition
                // can be covered as soon as it starts.
                if !hostedCurtain.isCovering {
                    Task {
                        await self.hostedCurtain.refreshLayouts()
                    }
                }
            }
            .store(in: &cancellables)
    }

    /// Called by a section divider right before it applies the lengths for a new
    /// hiding state, so that the transition can be covered by the curtain.
    func hostedSectionDividerWillApplyLengths() {
        guard
            HostedMenuBar.isActive,
            !isPreparingHostedCurtain,
            // Covering a rearrangement would hide the moves that it waits for.
            !isForcingSectionsShown(for: .arrangingItems),
            let appState
        else {
            return
        }
        // All dividers that change in this pass apply their lengths in the same
        // pass, so prepare the curtain once, for all of them.
        isPreparingHostedCurtain = true
        DispatchQueue.main.async { [weak self] in
            self?.isPreparingHostedCurtain = false
        }

        var revealed = [MenuBarSection.Name]()
        var hidden = [MenuBarSection.Name]()
        for section in sections where section.controlItem.isSectionDivider && section.isEnabled {
            let controlItem = section.controlItem
            guard let previousState = controlItem.appliedLengthState else {
                continue
            }
            switch (previousState, controlItem.effectiveState) {
            case (.hideItems, .showItems): revealed.append(section.name)
            case (.showItems, .hideItems): hidden.append(section.name)
            default: break
            }
        }
        appState.itemManager.coverHostedTransition(
            revealing: revealed,
            hiding: hidden,
            isSectionHiddenAfterwards: isHostedSectionHidden,
            with: hostedCurtain
        )
    }

    /// Forces all sections to be shown for the given reason, and waits for the
    /// system to lay out the items.
    ///
    /// - Parameters:
    ///   - reason: The reason for showing the sections.
    ///   - discoverHiddenItems: A Boolean value that indicates whether to query
    ///     every app for items, including apps whose items were all hidden.
    func forceSectionsShownAndWait(reason: HostedForcedShowReason, discoverHiddenItems: Bool = false) async {
        setSectionsForcedShown(true, reason: reason)
        let elapsed = Date.now.timeIntervalSince(lastForcedShowChangeDate)
        // The control items collapse with an animation after a short delay (see
        // ControlItem.applyLengths). Discovering hidden items requires every
        // item to be laid out, so allow more time for the system to finish.
        let settleTime: TimeInterval = discoverHiddenItems ? 1.0 : 0.8
        if elapsed < settleTime {
            try? await Task.sleep(for: .seconds(settleTime - elapsed))
        }
        await HostedMenuBarRegistry.shared.refreshInBackground(full: discoverHiddenItems)
    }
}

// MARK: - Logger
private extension Logger {
    /// Logger to use for the menu bar manager.
    static let menuBarManager = Logger(category: "MenuBarManager")
}
