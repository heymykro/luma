import Carbon

/// ⌃⌥1–5 apply the warmth presets, from any app.
///
/// Carbon's RegisterEventHotKey rather than the event tap: it needs no
/// Accessibility grant, swallows only the exact chord, and the system
/// arbitrates conflicts (a chord another app already owns just fails to
/// register here instead of firing twice).
final class Hotkeys {
    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private let onPreset: (Int) -> Void

    /// ANSI keycodes for 1...5 (not contiguous).
    private static let digitKeys: [UInt32] = [18, 19, 20, 21, 23]
    private static let signature: OSType = 0x4C554D41 // "LUMA"

    init(onPreset: @escaping (Int) -> Void) {
        self.onPreset = onPreset
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<Hotkeys>.fromOpaque(context!).takeUnretainedValue()
            DispatchQueue.main.async { me.onPreset(Int(id.id)) }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func setEnabled(_ on: Bool) {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []
        guard on else { return }
        for (index, key) in Self.digitKeys.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: UInt32(index))
            if RegisterEventHotKey(key, UInt32(controlKey | optionKey), id,
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs.append(ref)
            }
        }
    }
}
