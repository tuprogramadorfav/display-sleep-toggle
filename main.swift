import AppKit
import Carbon.HIToolbox
import IOKit
import SystemConfiguration
import os

// Toggles "Turn display off when inactive", on battery and on power adapter together, between Never and 10 minutes.
// Switches to Never while in clamshell mode and back to 10 minutes when the lid opens.
// Shortcuts swap with macOS's: Cmd + Brightness Down switches to Never and dims the built-in
// screen to minimum (the next Brightness Up restores the brightness and switches back to 10 minutes),
// and fn-Cmd-F1 toggles display mirroring instead.
// Built and started at login by ./module.nix (nix-darwin) or ./install.sh, which also install the sudoers rule it needs.

let pmset = "/usr/bin/pmset"
let onMinutes = 10

@discardableResult
func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

// Reads displaysleep from every power source section ("Battery Power:", "AC Power:") of `pmset -g custom`.
// Nil when they differ, which only happens after a change in System Settings.
func currentDisplaySleep() -> Int? {
    let values = run(pmset, ["-g", "custom"]).output.split(separator: "\n").compactMap { line -> Int? in
        let parts = line.split(separator: " ")
        return parts.count == 2 && parts[0] == "displaysleep" ? Int(parts[1]) : nil
    }
    return Set(values).count == 1 ? values.first : nil
}

// Calls onChange on the main thread when display sleep may have changed, so nothing polls pmset.
// powerd publishes the current power source's settings in SCDynamicStore right away, and a few
// seconds later rewrites its preferences file, which holds both power sources: a change in System
// Settings to the source not in use only shows up there.
final class PowerSettingsWatcher {
    static let settingsKey = "State:/IOKit/PowerManagement/CurrentSettings"
    static let preferencesPath = "/Library/Preferences/com.apple.PowerManagement.plist"

    private let onChange: () -> Void
    private var store: SCDynamicStore?
    private var fileSource: DispatchSourceFileSystemObject?
    private var changePending = false

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        let store = SCDynamicStoreCreate(nil, "DisplaySleepToggle" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<PowerSettingsWatcher>.fromOpaque(info).takeUnretainedValue().changed()
        }, &context)
        if let store {
            SCDynamicStoreSetNotificationKeys(store, [Self.settingsKey] as CFArray, nil)
            SCDynamicStoreSetDispatchQueue(store, .main)
            self.store = store
        }
        watchPreferencesFile()
    }

    // powerd replaces the file instead of writing into it, so each replacement moves the watch to the new file.
    private func watchPreferencesFile() {
        let fd = open(Self.preferencesPath, O_EVTONLY)
        guard fd >= 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.watchPreferencesFile() }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self, unowned source] in
            guard let self else { return }
            changed()
            if !source.data.isDisjoint(with: [.delete, .rename]) {
                source.cancel()
                watchPreferencesFile()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        fileSource = source
    }

    // One change can arrive as several events; they become one onChange.
    private func changed() {
        guard !changePending else { return }
        changePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.changePending = false
            self?.onChange()
        }
    }
}

func isLidClosed() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    defer { IOObjectRelease(root) }
    let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
    return value?.takeRetainedValue() as? Bool ?? false
}

// Built-in screen brightness (0...1). Apple Silicon has no public API for this, so it uses
// the private DisplayServices framework, loaded at runtime.
func displayServicesFunction<T>(_ name: String, as type: T.Type) -> T? {
    guard let framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
          let symbol = dlsym(framework, name) else { return nil }
    return unsafeBitCast(symbol, to: type)
}

// Nil when the lid is closed, since the built-in screen is then offline.
func builtInDisplay() -> CGDirectDisplayID? {
    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count)
    return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
}

func builtInBrightness() -> Float? {
    typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    guard let display = builtInDisplay(),
          let getBrightness = displayServicesFunction("DisplayServicesGetBrightness", as: GetBrightness.self) else { return nil }
    var level: Float = 0
    return getBrightness(display, &level) == 0 ? level : nil
}

func setBuiltInBrightness(_ level: Float) {
    typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    guard let display = builtInDisplay(),
          let setBrightness = displayServicesFunction("DisplayServicesSetBrightness", as: SetBrightness.self) else { return }
    _ = setBrightness(display, level)
}

// Carbon hot keys work system-wide without the Accessibility permission.
var hotKeyAction: (() -> Void)?

func registerHotKey(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
    hotKeyAction = action
    var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
        hotKeyAction?()
        return noErr
    }, 1, &pressed, nil, nil)
    var ref: EventHotKeyRef?
    let id = EventHotKeyID(signature: OSType(0x4453_4c54), id: 1)  // "DSLT"
    RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &ref)
}

// Same as macOS's own mirroring shortcut: mirror every display to the main one, or stop mirroring.
func toggleMirroring() {
    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count)
    let online = displays.prefix(Int(count))
    guard online.count > 1 else { return }
    let main = CGMainDisplayID()
    let mirrored = online.contains { CGDisplayIsInMirrorSet($0) != 0 }
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success else { return }
    for display in online where display != main {
        CGConfigureDisplayMirrorOfDisplay(config, display, mirrored ? kCGNullDirectDisplay : main)
    }
    CGCompleteDisplayConfiguration(config, .permanently)
}

// Cmd + Brightness Down can't be a hot key: the built-in keyboard sends the brightness keys as key
// codes 145 (down) and 144 (up) with fn held, Apple's external keyboards send them as system-defined
// media key events, and macOS acts on both before hot keys. A HID-level event tap sees them first
// and swallows the presses it handles, so macOS doesn't also toggle mirroring or step the brightness.
// Needs the Accessibility permission.
let keyLog = Logger(subsystem: "io.github.tuprogramadorfav.DisplaySleepToggle", category: "keys")
let brightnessDownKeyCode: Int64 = 145
let brightnessUpKeyCode: Int64 = 144
// NX_SYSDEFINED events of subtype NX_SUBTYPE_AUX_CONTROL_BUTTONS carry the media keys,
// with NX_KEYTYPE_BRIGHTNESS_DOWN and NX_KEYTYPE_BRIGHTNESS_UP from IOKit's ev_keymap.h.
let systemDefinedEventType: UInt32 = 14
let auxControlButtonsSubtype: Int16 = 8
let auxBrightnessDownKey = 3
let auxBrightnessUpKey = 2

struct BrightnessKeyEvent {
    let isUp: Bool // the Brightness Up key, otherwise Brightness Down
    let isDown: Bool // pressed, otherwise released
    let isRepeat: Bool
}

// The brightness key in a key or media key event, from either keyboard.
func brightnessKeyEvent(type: CGEventType, event: CGEvent) -> BrightnessKeyEvent? {
    if type == .keyDown || type == .keyUp {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        guard code == brightnessDownKeyCode || code == brightnessUpKeyCode else { return nil }
        return BrightnessKeyEvent(isUp: code == brightnessUpKeyCode, isDown: type == .keyDown,
                                  isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
    }
    guard type.rawValue == systemDefinedEventType, let media = NSEvent(cgEvent: event),
          media.subtype.rawValue == auxControlButtonsSubtype else { return nil }
    // data1: key in the high 16 bits, then the key state (0x0A pressed, 0x0B released), then the repeat bit.
    let key = (media.data1 & 0xFFFF0000) >> 16
    guard key == auxBrightnessDownKey || key == auxBrightnessUpKey else { return nil }
    return BrightnessKeyEvent(isUp: key == auxBrightnessUpKey, isDown: (media.data1 & 0xFF00) >> 8 == 0x0A,
                              isRepeat: media.data1 & 0x1 != 0)
}

// Whether the Accessibility permission is still granted. AXIsProcessTrusted and the other permission
// checks cache their answer for the life of the process, but WindowServer decides on every tap
// creation, so this creates a throwaway listen-only tap.
func canCreateKeyTap() -> Bool {
    guard let tap = CGEvent.tapCreate(
        tap: .cghidEventTap, place: .tailAppendEventTap, options: .listenOnly,
        eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
        callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil
    ) else { return false }
    CFMachPortInvalidate(tap)
    return true
}

// The brightness key tap. Every key press on the Mac waits for its callback, so the callback runs on
// a thread that does nothing else: no pmset calls, menus or alerts (the main thread), and no calls
// into WindowServer. WindowServer waits for the callback while delivering a key, so a callback thread
// that is itself waiting for WindowServer can stall both until macOS's tap timeout; letters then repeat
// and the brightness keys fall through to macOS. Version 1.0 checked the permission on the callback
// thread twice a second, and after 22 days of running it let keys repeat and Cmd + Brightness Down
// fall through (2026-12-10). That was never proven to be the cause, but it is the likeliest one.
//
// A checker on another thread creates a throwaway tap every second (and whenever the Accessibility
// list changes) to see whether the permission is still granted. It removes the tap once the
// permission is gone, because macOS then stops delivering keyboard input to every app until the tap
// goes away, and installs it again once it's back.
//
// WindowServer's own tap statistics (CGGetEventTapList's avgUsecLatency) are no measure of health:
// they jump to seconds while the keyboard is idle. Version 1.1 acted on them and restarted a healthy
// app over and over. The callback measures each key's real delay itself and logs the slow ones.
final class BrightnessKeyTap {
    static let checkInterval: DispatchTimeInterval = .seconds(1)
    // Keys this late are worth a log line: people notice typing lag at around 100-200 ms.
    static let lateEventNanoseconds: UInt64 = 200_000_000

    private let onDim: () -> Void
    private let onUndoDim: () -> Void
    // Set on the main thread while the next Brightness Up should undo the dim; read by the callback.
    private let undoArmedState = OSAllocatedUnfairLock(initialState: false)
    private let installedState = OSAllocatedUnfairLock(initialState: false)
    private let checker = DispatchQueue(label: "BrightnessKeyTap.checker", qos: .userInitiated)
    private var checkTimer: DispatchSourceTimer?
    private let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    // Only the tap thread touches these.
    private var runLoop: CFRunLoop!
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    // Swallows the rest of the Brightness Up press (repeats and key up) that triggered the undo.
    private var swallowingBrightnessUp = false

    init(onDim: @escaping () -> Void, onUndoDim: @escaping () -> Void) {
        self.onDim = onDim
        self.onUndoDim = onUndoDim
    }

    var isInstalled: Bool { installedState.withLock { $0 } }

    var undoArmed: Bool {
        get { undoArmedState.withLock { $0 } }
        set { undoArmedState.withLock { $0 = newValue } }
    }

    // Starts the tap thread and the checker, and returns once the tap thread has tried to install the tap.
    func start() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            // A run loop returns once it has nothing to watch, which would end this thread whenever there
            // is no tap (no permission yet, or after it was switched off). This source never fires.
            var context = CFRunLoopSourceContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil,
                                                 equal: nil, hash: nil, schedule: nil, cancel: nil, perform: { _ in })
            CFRunLoopAddSource(runLoop, CFRunLoopSourceCreate(nil, 0, &context), .commonModes)
            install()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "BrightnessKeyTap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        let timer = DispatchSource.makeTimerSource(queue: checker)
        timer.schedule(deadline: .now() + Self.checkInterval, repeating: Self.checkInterval, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.checkPermission() }
        timer.resume()
        checkTimer = timer
    }

    // Checks the permission now instead of at the next tick, e.g. when the Accessibility list changes.
    func checkNow() {
        checker.async { [weak self] in self?.checkPermission() }
    }

    // On the checker thread.
    private func checkPermission() {
        let granted = canCreateKeyTap()
        if granted && !isInstalled {
            onTapThread { $0.install() }
        } else if !granted && isInstalled {
            keyLog.notice("Accessibility permission removed, removing the key tap")
            onTapThread { $0.remove() }
        }
    }

    private func onTapThread(_ block: @escaping (BrightnessKeyTap) -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            if let self { block(self) }
        }
        CFRunLoopWakeUp(runLoop)
    }

    private func install() {
        guard tap == nil, let newTap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue
                                          | 1 << systemDefinedEventType),
            callback: { _, type, event, info in
                Unmanaged<BrightnessKeyTap>.fromOpaque(info!).takeUnretainedValue().handle(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        let newSource = CFMachPortCreateRunLoopSource(nil, newTap, 0)
        CFRunLoopAddSource(runLoop, newSource, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        tap = newTap
        source = newSource
        installedState.withLock { $0 = true }
        keyLog.notice("Key tap installed")
    }

    private func remove() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(runLoop, source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        swallowingBrightnessUp = false
        installedState.withLock { $0 = false }
    }

    // How long ago the event happened. Event timestamps count mach_absolute_time ticks.
    private func age(of event: CGEvent) -> UInt64 {
        let now = mach_absolute_time()
        guard now > event.timestamp else { return 0 }
        return (now - event.timestamp) * UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if type == .tapDisabledByTimeout { keyLog.error("macOS disabled the key tap for answering too slowly, enabling it again") }
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        let late = age(of: event)
        if late > Self.lateEventNanoseconds {
            keyLog.notice("A key event reached the tap \(late / 1_000_000) ms after it happened")
        }
        guard let key = brightnessKeyEvent(type: type, event: event) else { return pass }
        let modifiers = event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        let isPress = key.isDown && !key.isRepeat
        // The actions shell out to pmset, so they run on the main thread after the callback returns.
        if !key.isUp && modifiers == .maskCommand {
            if isPress {
                keyLog.debug("Cmd + Brightness Down")
                DispatchQueue.main.async(execute: onDim)
            }
            return nil
        }
        if key.isUp {
            if swallowingBrightnessUp {
                if !key.isDown { swallowingBrightnessUp = false }
                return nil
            }
            if isPress && modifiers.subtracting(.maskCommand).isEmpty && undoArmed {
                keyLog.debug("Brightness Up after dim")
                // Disarmed here, so a second press before the main thread runs the undo reaches macOS.
                undoArmed = false
                swallowingBrightnessUp = true
                DispatchQueue.main.async(execute: onUndoDim)
                return nil
            }
        }
        return pass
    }
}

// A small on/off switch. Template image, so it follows the menu bar's colors like system icons.
// On: filled track with the knob cut out on the right. Off: outlined track with the knob on the left.
func switchImage(on: Bool) -> NSImage {
    let image = NSImage(size: NSSize(width: 26, height: 15), flipped: false) { rect in
        let lineWidth: CGFloat = 1.5
        // The outline is stroked on its center line, so inset it to keep both states the same size.
        let trackRect = on ? rect : rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        let track = NSBezierPath(roundedRect: trackRect, xRadius: trackRect.height / 2, yRadius: trackRect.height / 2)
        let inset: CGFloat = 3
        let knobSize = rect.height - inset * 2
        let knobX = on ? rect.maxX - inset - knobSize : rect.minX + inset
        let knob = NSBezierPath(ovalIn: NSRect(x: knobX, y: inset, width: knobSize, height: knobSize))
        NSColor.black.set()
        if on {
            track.append(knob)
            track.windingRule = .evenOdd
            track.fill()
        } else {
            track.lineWidth = lineWidth
            track.stroke()
            knob.fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var powerSettingsWatcher: PowerSettingsWatcher?
    lazy var keyTap = BrightnessKeyTap(onDim: { [weak self] in self?.keepOnAndDim() },
                                       onUndoDim: { [weak self] in self?.undoKeepOnAndDim() })
    var lidClosed = false
    // True when the clamshell automation switched to Never, so opening the lid should switch back.
    var restoreOnLidOpen = false
    // Brightness before Cmd + Brightness Down dimmed the screen. While set, the next Brightness Up undoes the dim.
    var brightnessBeforeDim: Float? {
        didSet { keyTap.undoArmed = brightnessBeforeDim != nil }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        menu.delegate = self
        refresh()
        checkLid()
        registerHotKey(keyCode: kVK_F1, modifiers: cmdKey) { toggleMirroring() }
        keyTap.start()
        if !keyTap.isInstalled {
            // Shows the system prompt to allow Accessibility; the checker installs the tap once it's granted.
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
        // Posted when the Accessibility list changes. Delivered immediately, since AppKit holds back
        // distributed notifications for apps that aren't active, and this one never is.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(accessibilityChanged),
            name: NSNotification.Name("com.apple.accessibility.api"), object: nil,
            suspensionBehavior: .deliverImmediately)
        // Closing or opening the lid turns the built-in display off or on.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.checkLid() }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.checkLid()
            self?.refresh()
        }
        // Picks up changes made in System Settings.
        powerSettingsWatcher = PowerSettingsWatcher { [weak self] in self?.refresh() }
    }

    // TCC can apply the change a moment after the notification, so the checker looks twice.
    @objc func accessibilityChanged() {
        keyTap.checkNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.keyTap.checkNow() }
    }

    @objc func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func checkLid() {
        let closed = isLidClosed()
        guard closed != lidClosed else { return }
        lidClosed = closed
        if closed {
            if currentDisplaySleep() != 0 {
                setDisplaySleep(0)
                restoreOnLidOpen = true
            }
        } else if restoreOnLidOpen {
            restoreOnLidOpen = false
            if currentDisplaySleep() == 0 { setDisplaySleep(onMinutes) }
        }
    }

    func refresh() {
        let minutes = currentDisplaySleep()
        let image = switchImage(on: minutes == 0)
        image.accessibilityDescription = minutes == 0 ? "Keep display on: on" : "Keep display on: off"
        item.button?.image = image
        item.button?.toolTip = switch minutes {
        case nil: "Display sleep differs on battery and power adapter"
        case 0: "Display stays on (never sleeps)"
        case let m?: "Display sleeps after \(m) min"
        }
    }

    @objc func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            toggle()
        }
    }

    @objc func toggle() {
        // A manual choice wins over the clamshell automation and the dim undo.
        restoreOnLidOpen = false
        brightnessBeforeDim = nil
        setDisplaySleep(currentDisplaySleep() == 0 ? onMinutes : 0)
    }

    @objc func keepOnAndDim() {
        // A manual choice wins over the clamshell automation.
        restoreOnLidOpen = false
        // Pressing it again while dimmed keeps the original brightness to return to.
        if brightnessBeforeDim == nil { brightnessBeforeDim = builtInBrightness() }
        if currentDisplaySleep() != 0 { setDisplaySleep(0) }
        setBuiltInBrightness(0)
    }

    func undoKeepOnAndDim() {
        guard let level = brightnessBeforeDim else { return }
        brightnessBeforeDim = nil
        setBuiltInBrightness(level)
        setDisplaySleep(onMinutes)
    }

    func setDisplaySleep(_ minutes: Int) {
        let result = run("/usr/bin/sudo", ["-n", pmset, "-a", "displaysleep", String(minutes)])
        if result.status != 0 {
            let alert = NSAlert()
            alert.messageText = "Could not change display sleep"
            alert.informativeText = "The passwordless sudo rule for pmset is missing. Run install.sh again, or enable the nix-darwin module (see the README).\n\n\(result.output)"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        let minutes = currentDisplaySleep()
        let status = minutes == 0 ? "Display sleep: Never" : "Display sleep: \(minutes.map { "\($0) min" } ?? "differs on battery and power adapter")"
        menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
        let dim = NSMenuItem(title: "Keep On and Dim Screen (⌘ Brightness Down)", action: #selector(keepOnAndDim), keyEquivalent: "")
        dim.target = self
        menu.addItem(dim)
        if !keyTap.isInstalled {
            let allow = NSMenuItem(title: "Allow Accessibility for ⌘ Brightness Down…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            allow.target = self
            menu.addItem(allow)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
