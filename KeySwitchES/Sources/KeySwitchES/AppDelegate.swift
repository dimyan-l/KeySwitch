import AppKit
import SwiftUI
import ApplicationServices
import Carbon

enum Resources {
    /// Bundled dictionaries: KeySwitchES.app/Contents/Resources/Dictionaries, or ./Resources/Dictionaries when run from the project folder.
    static var dictionaryDirectory: URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("Dictionaries")) }
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources/Dictionaries"))
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("es.tsv").path) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let layouts = KeyboardLayouts()
    private let store = UserStore()
    private lazy var engine = SwitchEngine(
        layouts: layouts, store: store,
        readFrontmostBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
        verifyBackspaceUndo: CommandLine.arguments.contains("--backspace-undo") ? { text, pid in
            FocusToken.capture(expectedPID: pid)?.matchesTextBeforeCaret(text) == true
        } : nil
    )
    private lazy var clipboard = ClipboardHistory(store: store)
    private let settings = Settings.shared
    private let motion = MotionBadge()
    private lazy var preferences = PreferencesWindowController(store: store) { model in
        AnyView(ApplicationProfilesView(model: model))
    }
    private var selectionMonitors: [Any] = []
    private var webContentRequested: Set<pid_t> = []
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var selectionGeneration: UInt64 = 0
    private var selectedWord: SelectedWord?
    private var statusItem: NSStatusItem!
    private var permissionTimer: Timer?
    private var inputSourceTimer: Timer?
    private var secureInputState = SecureInputState()
    private var lastInputSourceID: String?
    private var lastExternalApp: NSRunningApplication?
    private var lastError: String?
    private var loadError: String?
    private var dictionaryLoadID: UInt64 = 0
    private var userPaused = false

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()
        preferences.model.onChange = { [weak self] in
            self?.engine.cancelPendingTyping()
            self?.dismissSelectionSuggestions()
            self?.clipboard.poll()
            self?.updateStatusTitle()
        }
        preferences.model.reload = { [weak self] in self?.loadDictionaries() }
        preferences.model.recheckPermissions = { [weak self] in self?.recheckPermissionsAndStart() }
        observe(NotificationCenter.default, .keySwitchClearClipboard) { [weak self] _ in self?.clipboard.clear() }
        statusItem = NSStatusBar.system.statusItem(withLength: 66)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        secureInputDidChange()
        updateStatusTitle()

        engine.onHotkey = { [weak self] hk in self?.handle(hk) }
        engine.onCorrection = { [weak self] original, replacement in
            self?.preferences.model.record(original, replacement)
            self?.motion.acknowledgeCorrection()
            self?.updateStatusTitle()
        }
        engine.onSuggestion = { [weak self] in self?.motion.suggestCorrection() }
        engine.onManualFixAtCaret = { [weak self] in self?.fixWordAtCaret() }
        engine.onTapStopped = { [weak self] message in
            self?.lastError = message
            self?.updateStatusTitle()
        }
        engine.onUserInput = { [weak self] in self?.dismissSelectionSuggestions() }
        let launchApp = NSWorkspace.shared.frontmostApplication
        engine.frontmostBundleID = launchApp?.bundleIdentifier
        engine.typer.updateFrontmostPID(launchApp?.processIdentifier)
        FocusToken.updateEnvironment(frontmostPID: launchApp?.processIdentifier, secureInput: SecureInput.isEnabled)
        lastExternalApp = launchApp

        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            FocusToken.updateEnvironment(frontmostPID: app?.processIdentifier, secureInput: SecureInput.isEnabled)
            self.engine.frontmostBundleID = app?.bundleIdentifier
            self.engine.typer.updateFrontmostPID(app?.processIdentifier)
            self.engine.cancelPendingTyping()
            self.dismissSelectionSuggestions()
            if let app, app.bundleIdentifier != Bundle.main.bundleIdentifier { self.lastExternalApp = app }
        }
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification) { [weak self] _ in
            self?.scheduleWakeRecovery()
        }
        observe(DistributedNotificationCenter.default(), NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)) { [weak self] _ in
            self?.inputSourceDidChange()
        }
        observe(DistributedNotificationCenter.default(), NSNotification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String)) { [weak self] _ in self?.layouts.refresh() }

        loadDictionaries()
        clipboard.start()
        startEngineWhenTrusted()
        observeSelection()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            let app = NSWorkspace.shared.frontmostApplication
            FocusToken.updateEnvironment(frontmostPID: app?.processIdentifier, secureInput: SecureInput.isEnabled)
            self?.engine.typer.updateFrontmostPID(app?.processIdentifier)
            self?.secureInputDidChange()
            self?.inputSourceDidChange()
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        inputSourceTimer = timer
        if CommandLine.arguments.contains("--settings") { preferences.present() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        preferences.present()
        return false
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         handler: @escaping @Sendable (Notification) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main, using: handler)
        observers.append((center, token))
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        inputSourceTimer?.invalidate()
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        for monitor in selectionMonitors { NSEvent.removeMonitor(monitor) }
        engine.stop()
        store.flushPendingWrites()
    }

    private func loadDictionaries() {
        dictionaryLoadID &+= 1
        let loadID = dictionaryLoadID
        guard let dir = Resources.dictionaryDirectory else {
            loadError = "No se encontraron los diccionarios (Resources/Dictionaries)"
            return
        }
        let learned = store.learned
        let userDir = UserStore.directory
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let c = try Classifier.load(dictionaryDir: dir, userDir: userDir, learned: learned)
                DispatchQueue.main.async {
                    guard self.dictionaryLoadID == loadID else { return }
                    // Words learned while the background load was running must
                    // not disappear from the live classifier.
                    for (lang, words) in self.store.learned {
                        let loaded = Set(learned[lang] ?? [])
                        for word in words where !loaded.contains(word) { c.learn(word, lang: lang) }
                    }
                    self.engine.classifier = c
                    self.loadError = nil
                }
            } catch {
                DispatchQueue.main.async {
                    guard self.dictionaryLoadID == loadID else { return }
                    self.loadError = "Error de diccionarios: \(error.localizedDescription)"
                }
            }
        }
    }

    private func startEngineWhenTrusted() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let accessibility = AXIsProcessTrustedWithOptions(opts)
        let inputMonitoring = CGPreflightListenEventAccess()
        if !inputMonitoring { _ = CGRequestListenEventAccess() }
        if accessibility && inputMonitoring { startEngine(); return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if AXIsProcessTrusted(), CGPreflightListenEventAccess() {
                t.invalidate()
                self.permissionTimer = nil
                self.startEngine()
            }
        }
    }

    private func startEngine() {
        if engine.start() {
            lastError = nil
        } else {
            lastError = "macOS no pudo iniciar la captura de teclas. Reinicia KeySwitch ES."
        }
        updateStatusTitle()
    }

    private func scheduleWakeRecovery() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.userPaused, !self.engine.isRunning,
                  AXIsProcessTrusted(), CGPreflightListenEventAccess() else { return }
            self.startEngine()
        }
    }

    private func recheckPermissionsAndStart() {
        guard !userPaused, !engine.isRunning,
              AXIsProcessTrusted(), CGPreflightListenEventAccess() else { return }
        permissionTimer?.invalidate()
        permissionTimer = nil
        startEngine()
    }

    /// Standard menu commands keep text fields and the settings window keyboard accessible.
    private func installEditMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "KeySwitch")
        appMenu.addItem(item("Ajustes…", #selector(showPreferences)))
        appMenu.items.last?.keyEquivalent = ","
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Ocultar KeySwitch ES", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Salir", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu; main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edición")
        edit.addItem(withTitle: "Deshacer", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Rehacer", action: NSSelectorFromString("redo:"), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cortar", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copiar", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Pegar", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Seleccionar todo", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit; main.addItem(editItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Ventana")
        windowMenu.addItem(withTitle: "Cerrar", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimizar", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu; main.addItem(windowItem)
        NSApp.mainMenu = main; NSApp.windowsMenu = windowMenu
    }

    /// Observe independently of status rendering: other UI updates must not hide a source change.
    private func inputSourceDidChange() {
        let source = layouts.current()
        let externalChange = engine.inputSourceDidChange(to: source.id)
        if externalChange { dismissSelectionSuggestions() }
        guard externalChange || source.id != lastInputSourceID else { return }
        layouts.refresh()
        updateStatusTitle()
    }

    private var secureInputExplanation: String {
        "La entrada segura de macOS pausa KeySwitch ES. Sal del campo de contraseña o revisa qué aplicación tiene activada la entrada segura."
    }

    private func secureInputDidChange() {
        let enabled = SecureInput.isEnabled
        FocusToken.updateEnvironment(frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                     secureInput: enabled)
        guard secureInputState.observe(enabled) else { return }
        KeyboardDiagnostics.record(.secureInputChanged)
        engine.cancelPendingTyping()
        dismissSelectionSuggestions()
        updateStatusTitle()
    }

    private func updateStatusTitle() {
        guard let button = statusItem?.button else { return }
        let source = layouts.current()
        lastInputSourceID = source.id
        if button.image == nil { motion.attach(to: button, language: source.lang) }
        motion.show(source.lang)
        motion.setPaused(secureInputState.isEnabled || !engine.isRunning || (!settings.autoEnabled && !settings.spellEnabled))
        // Keep the local animated layout badge; the lock is a separate title, not a replacement image.
        button.title = secureInputState.isEnabled ? "🔒" : ""
        button.imagePosition = secureInputState.isEnabled ? .imageLeading : .imageOnly
        statusItem.length = secureInputState.isEnabled ? 86 : 66
        button.toolTip = secureInputState.isEnabled ? secureInputExplanation : "Cambiar de teclado o abrir Ajustes"
        button.setAccessibilityHelp(button.toolTip)
        button.alphaValue = 1
    }

    // MARK: - Hotkeys

    private func handle(_ hk: Hotkey) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        waitForModifierRelease { [weak self] in
            self?.engine.afterTyping { [weak self] in
                guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      !SecureInput.isEnabled else { return }
                switch hk {
                case .flipSelection:
                    if !self.settings.isExcluded(self.engine.frontmostBundleID) { self.flipSelection() }
                case .clipboardMenu: self.showClipboardPopup()
                }
            }
        }
    }

    /// Posting ⌘C while ⌃⌥ are still physically held would send ⌃⌥⌘C to the app.
    private func waitForModifierRelease(attempt: Int = 0, _ body: @escaping () -> Void) {
        let f = CGEventSource.flagsState(.combinedSessionState)
        if attempt > 40 { return }
        if !f.contains(.maskControl) && !f.contains(.maskAlternate) && !f.contains(.maskCommand) {
            body()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
            self.waitForModifierRelease(attempt: attempt + 1, body)
        }
    }

    private func flipSelection(allowWebExposureRetry: Bool = true) {
        dismissSelectionSuggestions()
        let generation = selectionGeneration
        let source = layouts.current()
        guard let language = source.lang, layouts.hasBothLayouts else { return }
        let activePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        FocusToken.updateEnvironment(frontmostPID: activePID, secureInput: SecureInput.isEnabled)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let selected = SelectedWord.capture(includePhrases: true)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selectionGeneration == generation, !SecureInput.isEnabled else { return }
                guard let selected else {
                    if allowWebExposureRetry, let pid = activePID, self.webContentRequested.insert(pid).inserted {
                        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                            _ = FocusToken.exposeWebContent(pid: pid)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                                guard let self, self.selectionGeneration == generation else { return }
                                self.flipSelection(allowWebExposureRetry: false)
                            }
                        }
                        return
                    }
                    NSSound.beep()
                    return
                }
                guard selected.isCurrent(), self.layouts.current().id == source.id else { return }
                let flipped = self.layouts.flipText(selected.text, from: language)
                if flipped == selected.text {
                    if !self.layouts.select(language.other) { NSSound.beep() }
                    return
                }
                self.selectedWord = selected
                self.applySelectionSuggestion(flipped, switchTo: language.other)
            }
        }
    }

    // MARK: - Selection suggestions

    /// Right ⌥ next to a word that was missed earlier: put the caret inside the word or at
    /// its edge, tap, and the word is re-read in the other layout (or a typo fix is offered).
    private func fixWordAtCaret(allowWebExposureRetry: Bool = true) {
        dismissSelectionSuggestions()
        let generation = selectionGeneration
        guard engine.isRunning, AXIsProcessTrusted(), !SecureInput.isEnabled,
              !settings.isExcluded(engine.frontmostBundleID) else { return }
        let source = layouts.current()
        guard let language = source.lang else { return }
        let extra = layouts.letterPunctuation
        let activePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        FocusToken.updateEnvironment(frontmostPID: activePID, secureInput: SecureInput.isEnabled)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let capture = SelectedWord.captureAtCaret(extra: extra)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selectionGeneration == generation, self.engine.isRunning,
                      !SecureInput.isEnabled, self.layouts.current().id == source.id,
                      !self.settings.isExcluded(self.engine.frontmostBundleID) else { return }
                switch capture {
                case .noWord:
                    return
                case .unsupported:
                    if allowWebExposureRetry, let pid = activePID, self.webContentRequested.insert(pid).inserted {
                        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                            _ = FocusToken.exposeWebContent(pid: pid)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                                guard let self, self.selectionGeneration == generation else { return }
                                self.fixWordAtCaret(allowWebExposureRetry: false)
                            }
                        }
                    }
                    return
                case .word(let token):
                    guard let plan = CaretFix.plan(token: token.text, source: language, classifier: self.engine.classifier,
                                                   flip: { self.layouts.flipText($0, from: language) }) else { return }
                    let selected = token.narrowed(dropFirst: plan.dropFirst, dropLast: plan.dropLast)
                    self.selectedWord = selected
                    let apply: (String) -> Void = { [weak self] choice in
                        guard let self else { return }
                        let switchTo: Lang? = choice == plan.flip ? plan.target : nil
                        if self.applySelectionSuggestion(choice, switchTo: switchTo) {
                            self.learn(choice, from: plan)
                            let resultLang = switchTo ?? language
                            self.engine.teach(typed: plan.word, lang: language, result: choice, resultLang: resultLang)
                        }
                    }
                    // No pop-up: the best variant is applied at once, another tap puts the word back.
                    apply(plan.choices[0])
                }
            }
        }
    }

    private func learn(_ choice: String, from plan: CaretFix.Plan) {
        if choice == plan.flip, plan.learnFlip { engine.learnPositive(choice, lang: plan.target) }
    }

    private func observeSelection() {
        // Dismiss handled by engine.onUserInput
    }

    private func dismissSelectionSuggestions() {
        selectionGeneration &+= 1
        selectedWord = nil
    }

    /// Scheduled callers check selectionGeneration on main before reaching this point.
    /// A single AX request replaces the verified range. AX does not offer compare-and-swap.
    @discardableResult
    private func applySelectionSuggestion(_ choice: String, switchTo target: Lang? = nil) -> Bool {
        guard let selected = selectedWord, !SecureInput.isEnabled else { return false }
        selectedWord = nil
        selectionGeneration &+= 1
        guard choice != selected.text else { NSSound.beep(); return false }
        engine.cancelPendingTyping()
        guard selected.selectIfCaretCurrent() else {
            NSSound.beep()
            return false
        }
        if !selected.replaceDirectly(with: choice) {
            guard !SecureInput.isEnabled, choice.count <= 200 else {
                NSSound.beep()
                return false
            }
            engine.typer.updateFrontmostPID(selected.focus.pid)
            engine.typer.run([.text(choice)], targetPID: selected.focus.pid)
        }
        if let target { layouts.select(target) }
        motion.acknowledgeCorrection()
        preferences.model.record(selected.text, choice)
        return true
    }

    private func showClipboardPopup() {
        let menu = NSMenu()
        for item in clipboard.buildItems(target: self, paste: #selector(pasteClip(_:)), pin: #selector(pinClip(_:))) {
            menu.addItem(item)
        }
        NSApp.activate(ignoringOtherApps: true)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func pasteClip(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String, let app = lastExternalApp,
              !SecureInput.isEnabled else { return }
        clipboard.write(s)
        let change = NSPasteboard.general.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard !SecureInput.isEnabled, NSPasteboard.general.changeCount == change,
                  currentPID == app.processIdentifier || currentPID == ProcessInfo.processInfo.processIdentifier else { return }
            if currentPID != app.processIdentifier { app.activate(options: []) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
                      !SecureInput.isEnabled, NSPasteboard.general.changeCount == change else { return }
                self.engine.typer.updateFrontmostPID(app.processIdentifier)
                self.engine.typer.run([.command(9)], targetPID: app.processIdentifier)
            }
        }
    }

    @objc private func pinClip(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        clipboard.togglePin(s)
    }

    // MARK: - Status menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        secureInputDidChange()
        menu.removeAllItems()
        let language = layouts.currentLang?.label ?? "—"
        let state: String
        if secureInputState.isEnabled { state = "🔒 Entrada segura" }
        else if !engine.isRunning { state = "En pausa" }
        else { state = settings.autoEnabled || settings.spellEnabled ? "Activo" : "Modo manual" }
        menu.addItem(ClipboardHistory.header("KeySwitch ES · \(language) · \(state)"))
        if secureInputState.isEnabled {
            menu.addItem(ClipboardHistory.header("La entrada segura de macOS pausa las correcciones."))
            menu.addItem(ClipboardHistory.header("Sal del campo de contraseña o revisa otra aplicación."))
        }
        for error in [loadError, lastError, store.saveError].compactMap({ $0 }) {
            menu.addItem(ClipboardHistory.header("⚠︎ " + error))
        }
        if !layouts.hasBothLayouts { menu.addItem(ClipboardHistory.header("Activa los teclados de inglés y español")) }
        menu.addItem(.separator())
        let languageMenu = NSMenu()
        languageMenu.autoenablesItems = false
        for lang in Lang.allCases {
            let option = item(lang == .en ? "English · EN" : "Español · ES", #selector(selectLanguage(_:)),
                              checked: layouts.currentLang == lang)
            option.representedObject = lang.rawValue
            option.isEnabled = layouts.preferred[lang] != nil
            languageMenu.addItem(option)
        }
        let switchItem = NSMenuItem(title: "Cambiar de teclado", action: nil, keyEquivalent: "")
        switchItem.submenu = languageMenu
        menu.addItem(switchItem)
        menu.addItem(item("Cambio automático de teclado", #selector(toggleAuto), checked: settings.autoEnabled))
        menu.addItem(item("Corregir erratas", #selector(toggleSpell), checked: settings.spellEnabled))
        menu.addItem(item(engine.isRunning ? "Pausar KeySwitch ES" : "Reanudar KeySwitch ES", #selector(toggleInterception)))
        if let app = lastExternalApp, let id = app.bundleIdentifier {
            let entry = NSMenuItem(title: "Modo en \(app.localizedName ?? id)", action: nil, keyEquivalent: "")
            let modes = NSMenu()
            let stored = settings.applicationModes[id]
            let effective = settings.applicationMode(for: id)
            let current = stored ?? .inherit
            for mode in ApplicationCorrectionMode.allCases {
                let title = (mode == .inherit && stored == nil && effective == .off)
                    ? "Por omisión (Desactivado)" : mode.title
                let option = item(title, #selector(setApplicationMode(_:)), checked: mode == current)
                option.representedObject = [id, mode.rawValue]
                modes.addItem(option)
            }
            entry.submenu = modes
            menu.addItem(entry)
        }
        let clipItem = NSMenuItem(title: "Portapapeles · ⌃⌥V", action: nil, keyEquivalent: "")
        let clipMenu = NSMenu()
        for entry in clipboard.buildItems(target: self, paste: #selector(pasteClip(_:)), pin: #selector(pinClip(_:))) { clipMenu.addItem(entry) }
        clipItem.submenu = clipMenu
        menu.addItem(clipItem)
        menu.addItem(.separator())
        let settingsItem = item("Ajustes…", #selector(showPreferences))
        settingsItem.keyEquivalent = ","
        menu.addItem(settingsItem)
        menu.addItem(item("Cómo usarlo…", #selector(showHelp)))
        menu.addItem(ClipboardHistory.header("Correcciones hoy: \(engine.correctionsToday)"))
        menu.addItem(NSMenuItem(title: "Salir", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func showPreferences() { preferences.present() }
    @objc private func showHelp() { preferences.presentHelp() }

    private func item(_ title: String, _ action: Selector, checked: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.state = checked ? .on : .off
        return i
    }

    // MARK: - Menu actions

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let language = Lang(rawValue: raw) else { return }
        if layouts.select(language) { inputSourceDidChange() } else { NSSound.beep() }
    }

    @objc private func toggleAuto() { settings.autoEnabled.toggle(); preferences.model.onChange(); preferences.model.refresh() }
    @objc private func toggleSpell() { settings.spellEnabled.toggle(); preferences.model.onChange(); preferences.model.refresh() }
    @objc private func toggleInterception() {
        if engine.isRunning {
            userPaused = true
            engine.stop()
        } else if !AXIsProcessTrusted() || !CGPreflightListenEventAccess() {
            lastError = "Concede Accesibilidad y Monitorización de entrada a esta copia de KeySwitch ES."
        } else if engine.start() {
            userPaused = false
            lastError = nil
        } else {
            lastError = "macOS no pudo iniciar la captura de teclas. Reinicia KeySwitch ES."
        }
        updateStatusTitle()
    }
    @objc private func setApplicationMode(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String], values.count == 2,
              let mode = ApplicationCorrectionMode(rawValue: values[1]) else { return }
        settings.setApplicationMode(mode, for: values[0])
        preferences.model.onChange()
        preferences.model.refresh()
    }
}
