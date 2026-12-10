import IOKit

/// Temporal dithering on Apple Silicon display pipes.
///
/// Each framebuffer publishes a writable `enableDither` registry property.
/// Turning it off stops the pipe flickering pixels between neighbouring
/// colours to fake extra bit depth, which some people perceive as shimmer or
/// eye strain. The cost is visible banding on smooth gradients.
///
/// Verified on macOS 26.5 / M5 Max (2026-11-25): no privileges needed, the
/// property reads back immediately. A reconnected display gets a fresh
/// framebuffer that defaults to dithering on, so callers re-apply after
/// every rescan.
enum Dither {
    /// Returns how many framebuffers accepted the value.
    @discardableResult
    static func set(enabled: Bool) -> Int {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOMobileFramebufferShim"),
                                           &iterator) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iterator) }
        var changed = 0
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let value = enabled ? kCFBooleanTrue : kCFBooleanFalse
            if IORegistryEntrySetCFProperty(service, "enableDither" as CFString, value) == KERN_SUCCESS {
                changed += 1
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return changed
    }
}
