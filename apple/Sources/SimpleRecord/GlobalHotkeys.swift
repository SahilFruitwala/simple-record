import SwiftUI
import AppKit
import Carbon.HIToolbox
import SimpleRecordKit

/// Shortcuts that work while another app is in front (Carbon's hot keys:
/// no Accessibility permission needed). Re-register whenever they change.
@MainActor
final class GlobalHotkeys {
    enum Action: UInt32, CaseIterable { case record = 1, pause, saveReplay, stream, nextScene, previousScene, studioGo }

    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private let perform: (Action) -> Void

    init(perform: @escaping (Action) -> Void) {
        self.perform = perform
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, user -> OSStatus in
            guard let event, let user else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let hotkeys = Unmanaged<GlobalHotkeys>.fromOpaque(user).takeUnretainedValue()
            if let action = Action(rawValue: id.id) {
                MainActor.assumeIsolated { hotkeys.perform(action) }
            }
            return noErr
        }, 1, &spec, me, &handler)
    }

    /// Takes these shortcuts instead of the ones before (nil: none). Returns
    /// the ones macOS refused, usually because another app has them.
    func register(_ keys: Hotkeys?) -> [String] {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        guard let keys else { return [] }
        var refused: [String] = []
        for (action, key) in zip(Action.allCases, keys.all) {
            guard let key, key.isUsable else { continue }
            var mods: UInt32 = 0
            if key.command { mods |= UInt32(cmdKey) }
            if key.shift { mods |= UInt32(shiftKey) }
            if key.option { mods |= UInt32(optionKey) }
            if key.control { mods |= UInt32(controlKey) }
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x5352_4543) /* 'SREC' */, id: action.rawValue)
            if RegisterEventHotKey(UInt32(key.keyCode), mods, id, GetApplicationEventTarget(), 0, &ref) == noErr,
               let ref {
                refs.append(ref)
            } else {
                refused.append(key.label)
            }
        }
        return refused
    }
}

/// Records a shortcut: click, then press the keys.
struct HotkeyField: View {
    @Environment(AppModel.self) private var model
    /// What the shortcut does, for VoiceOver.
    let action: String
    @Binding var hotkey: Hotkey?
    @State private var listening = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                listening ? stop() : start()
            } label: {
                Text(listening ? "Type a shortcut…" : hotkey?.label ?? "None")
                    .monospaced()
                    .frame(minWidth: 120)
            }
            .buttonStyle(.bordered)
            .tint(listening ? .accentColor : nil)
            .accessibilityLabel("Shortcut for \(action)")
            .accessibilityValue(listening ? "Type a shortcut" : hotkey?.label ?? "None")
            if hotkey != nil {
                Button { hotkey = nil } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remove the shortcut")
                    .accessibilityLabel("Remove the shortcut for \(action)")
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        listening = true
        // The current shortcuts would fire instead of being typed.
        model.typingShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            let f = e.modifierFlags
            let key = Hotkey(keyCode: e.keyCode, command: f.contains(.command), shift: f.contains(.shift),
                             option: f.contains(.option), control: f.contains(.control))
            if key.isUsable {
                hotkey = key
                stop()
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    private func stop() {
        guard listening else { return }
        listening = false
        model.typingShortcut = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
