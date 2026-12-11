import CoreGraphics
import Foundation

/// All DDC I2C traffic runs on this one thread. Bursts of writes coalesce
/// last-value-wins per display with >= 50ms between hardware writes (slider
/// drags and key repeats arrive far faster than monitors accept them).
///
/// Faithful port of the Tauri version's worker: a refresh keeps pending
/// writes (they re-apply against fresh handles), a failed write sets a heal
/// flag, and the next pass rebuilds handles once before retrying.
final class DDCWorker {
    private enum Message {
        case refresh(ids: [CGDirectDisplayID], reconnected: Set<CGDirectDisplayID>,
                     reply: ([CGDirectDisplayID: Float?]) -> Void)
        case set(CGDirectDisplayID, hardware: Float, logical: Float, generation: UInt64)
        case cancel(CGDirectDisplayID)
    }

    private let condition = NSCondition()
    private var queue: [Message] = []
    private var monitors: [CGDirectDisplayID: (service: DDCService, max: UInt16)] = [:]
    /// Displays whose bus stalls for seconds and then never answers (seen on
    /// HDMI hubs and TV-class panels: 6 to 12 s a read). Not read again while
    /// they stay connected, so one silent display cannot hold up every scan
    /// and every key press behind it. Worker thread only.
    private var silent: Set<CGDirectDisplayID> = []
    /// Displays that have answered a read this session. A stall on one of
    /// these is a bad moment (a wake), not a silent panel. Worker thread only.
    private var answered: Set<CGDirectDisplayID> = []
    /// Slow failures so far per display. It takes two, in separate scans, to be
    /// marked silent: a working monitor can stall once while it wakes up or
    /// right after it is plugged in, and the next scan's read then lands.
    private var strikes: [CGDirectDisplayID: Int] = [:]

    /// Minimum gap between hardware writes. Monitors accept DDC far slower
    /// than a slider drag or a held key produces values; without this the bus
    /// floods and panels start ignoring or mis-applying writes. 50ms is the
    /// interval the DDC/CI spec allows between messages, and it is why writes
    /// coalesce last-value-wins rather than queueing.
    private static let writeSpacing: TimeInterval = 0.05
    /// A value is retried across heal-rebuilds up to this many passes before we
    /// give up (a truly dead monitor / DDC-off panel must not spin the loop).
    private static let maxWriteTries = 3

    /// Fired on the worker thread after each write attempt resolves: true =
    /// a readable panel returned the requested value, false = transport or
    /// read-back verification gave up. On failure, the final argument carries
    /// the last readable hardware level so the cache can follow the panel.
    var onWriteResult: ((CGDirectDisplayID, UInt64, Float, Bool, Float?) -> Void)?

    init() {
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "ddc-worker"
        thread.qualityOfService = .utility // slow I2C busywork shouldn't run at default priority
        thread.start()
    }

    /// Re-enumerate monitors for `ids` and read brightness. The reply maps
    /// id -> 0...1, or nil for monitors that enumerate but won't answer reads
    /// (write-only panels): those stay controllable assuming MCCS max 100.
    func refresh(ids: [CGDirectDisplayID], reconnected: Set<CGDirectDisplayID> = [],
                 reply: @escaping ([CGDirectDisplayID: Float?]) -> Void) {
        send(.refresh(ids: ids, reconnected: reconnected, reply: reply))
    }

    /// Synchronous refresh with timeout, for the display-rescan path.
    func refreshSync(ids: [CGDirectDisplayID], reconnected: Set<CGDirectDisplayID> = [],
                     timeout: TimeInterval = 30) -> [CGDirectDisplayID: Float?]? {
        let semaphore = DispatchSemaphore(value: 0)
        // Boxed so a reply arriving after the timeout can't race the read below.
        let box = Locked<[CGDirectDisplayID: Float?]>([:])
        refresh(ids: ids, reconnected: reconnected) { levels in
            box.set(levels)
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            Log.note("ddc: refresh timed out after \(Int(timeout))s")
            return nil
        }
        return box.get()
    }

    func set(_ id: CGDirectDisplayID, hardware: Float, logical: Float, generation: UInt64) {
        send(.set(id, hardware: hardware, logical: logical, generation: generation))
    }

    func cancel(_ id: CGDirectDisplayID) { send(.cancel(id)) }

    private func send(_ message: Message) {
        condition.lock()
        queue.append(message)
        condition.signal()
        condition.unlock()
    }

    // MARK: - Worker loop

    /// Monotonic seconds since boot — immune to wall-clock steps (NTP, manual
    /// changes) the way engine.rs's Instant is. Wall time is only ever used to
    /// convert a remaining interval into an NSCondition deadline.
    private static func now() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private func run() {
        // Hardware/logical values, write generation, retry count, and the last
        // level observed while verification failed. A fresh value replaces the
        // whole tuple, preserving last-value-wins behavior.
        var pending: [CGDirectDisplayID: (hardware: Float, logical: Float,
                                         generation: UInt64, tries: Int,
                                         observed: Float?)] = [:]
        var heal = false
        var lastWrite = -Self.writeSpacing // allow the first write immediately

        while true {
            // Block if idle; while writes are pending, wait only until the
            // spacing window elapses so bursts coalesce last-value-wins.
            condition.lock()
            if pending.isEmpty {
                while queue.isEmpty { condition.wait() }
            } else {
                var remaining = Self.writeSpacing - (Self.now() - lastWrite)
                while queue.isEmpty, remaining > 0 {
                    condition.wait(until: Date().addingTimeInterval(remaining))
                    remaining = Self.writeSpacing - (Self.now() - lastWrite)
                }
            }
            let batch = queue
            queue.removeAll()
            condition.unlock()

            for message in batch {
                switch message {
                case .refresh(let ids, let reconnected, let reply):
                    reply(rebuild(ids: ids, reconnected: reconnected))
                    heal = false // a refresh IS the heal
                case .set(let id, let hardware, let logical, let generation):
                    pending[id] = (hardware, logical, generation, 0, nil)
                case .cancel(let id):
                    pending[id] = nil
                }
            }

            guard !pending.isEmpty, Self.now() - lastWrite >= Self.writeSpacing else {
                continue
            }
            if heal {
                // Stale handles (sleep/wake without a reconfigure callback)
                // fail writes — rebuild once, then retry the pending values.
                Log.note("ddc: healing stale handles")
                _ = rebuild(ids: Array(monitors.keys))
                heal = false
            }
            // Retry-preserving: a failed value STAYS pending (and triggers a
            // heal-rebuild before the next pass) until it lands or we give up,
            // instead of being silently dropped — which used to eat the first
            // adjustment after wake.
            var stillPending: [CGDirectDisplayID: (hardware: Float, logical: Float,
                                                   generation: UInt64, tries: Int,
                                                   observed: Float?)] = [:]
            for (id, item) in pending {
                // A missing rebuilt handle can also mean an active panel stopped
                // answering. Report failure so the controller cannot retain an
                // optimistic pending value forever; an unplugged display has
                // already left the store, so its callback is harmless.
                guard monitors[id] != nil else {
                    onWriteResult?(id, item.generation, item.logical, false, item.observed)
                    continue
                }
                let result = apply(id: id, value: item.hardware, generation: item.generation)
                var observed = result.observed ?? item.observed
                if result.ok {
                    onWriteResult?(id, item.generation, item.logical, true, observed)
                } else if item.tries + 1 >= Self.maxWriteTries {
                    // If every Set transport call failed, verification produced
                    // no sample. Read once at terminal failure so an earlier
                    // coalesced write cannot leave hardware and cache divergent.
                    // Skip it when a newer set/cancel is already waiting; that
                    // state owns the panel and must not sit behind another read.
                    if observed == nil, !isSuperseded(id: id, generation: item.generation),
                       let service = monitors[id]?.service,
                       let reading = readWithRetries(service) {
                        observed = Float(reading.value) / Float(reading.max)
                    }
                    Log.note("ddc: gave up on display \(id) after \(Self.maxWriteTries) tries")
                    onWriteResult?(id, item.generation, item.logical, false, observed)
                } else {
                    stillPending[id] = (item.hardware, item.logical,
                                        item.generation, item.tries + 1, observed)
                    heal = true
                }
            }
            pending = stillPending
            lastWrite = Self.now()
        }
    }

    private func rebuild(ids: [CGDirectDisplayID],
                         reconnected: Set<CGDirectDisplayID> = []) -> [CGDirectDisplayID: Float?] {
        monitors.removeAll()
        // Unplugged, or plugged in again: a display gets a fresh look.
        // A quick unplug and replug keeps its id, so it comes through as
        // `reconnected` instead; either way it is a new connection.
        silent.formIntersection(ids)
        silent.subtract(reconnected)
        answered.subtract(reconnected)
        strikes = strikes.filter { ids.contains($0.key) && !reconnected.contains($0.key) }
        var out: [CGDirectDisplayID: Float?] = [:]
        for service in DDCService.enumerate(displayIDs: ids) {
            let id = service.displayID
            if !silent.contains(id), let reading = readWithRetries(service) {
                answered.insert(id)
                strikes[id] = nil
                out[id] = Float(reading.value) / Float(reading.max)
                monitors[id] = (service, reading.max)
            } else {
                out[service.displayID] = Float?.none
                monitors[service.displayID] = (service, 100)
            }
        }
        return out
    }

    private func readWithRetries(_ service: DDCService) -> (value: UInt16, max: UInt16)? {
        // Never touch a silent display's bus, from any caller.
        if silent.contains(service.displayID) { return nil }
        for attempt in 0..<4 {
            if attempt > 0 { usleep(30_000) }
            let started = Self.now()
            if let reading = service.getVCP(DDCService.brightnessVCP) { return reading }
            // A good read takes well under a tenth of a second. One that took
            // seconds to fail is a stalled bus: the next try stalls too, so stop,
            // and stop asking a display that has never answered at all.
            if Self.now() - started > 1 {
                let id = service.displayID
                if !answered.contains(id) {
                    strikes[id, default: 0] += 1
                    if strikes[id, default: 0] >= 2 {
                        silent.insert(id)
                        Log.note("ddc: display \(id) stalls and never answers; using software dimming")
                    }
                }
                return nil
            }
        }
        return nil
    }

    private func apply(id: CGDirectDisplayID, value: Float,
                       generation: UInt64) -> (ok: Bool, observed: Float?) {
        // A silent display's bus stalls for seconds a frame; writing to it would
        // hold up every other display behind it for nothing.
        guard !silent.contains(id), let (service, maxValue) = monitors[id] else { return (false, nil) }
        let raw = UInt16((min(max(value, 0), 1) * Float(maxValue)).rounded())
        var observed: Float?
        for attempt in 0..<3 {
            if attempt > 0 { usleep(20_000) }
            guard service.setVCP(DDCService.brightnessVCP, value: raw) else { continue }
            // A newer coalesced target already owns this display. Its generation
            // check will discard this callback, so do not stall the bus reading
            // back an intermediate drag sample.
            if isSuperseded(id: id, generation: generation) { return (true, nil) }
            guard let reading = readWithRetries(service) else { continue }
            observed = Float(reading.value) / Float(reading.max)
            let expected = UInt16((min(max(value, 0), 1) * Float(reading.max)).rounded())
            if Self.readbackMatches(expected: expected, actual: reading.value,
                                    maximum: reading.max) {
                return (true, observed)
            }
        }
        return (false, observed)
    }

    private func isSuperseded(id: CGDirectDisplayID, generation: UInt64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return queue.contains { message in
            switch message {
            case .set(let queuedID, _, _, let queuedGeneration):
                return queuedID == id && queuedGeneration > generation
            case .cancel(let queuedID):
                return queuedID == id
            case .refresh:
                return false
            }
        }
    }

    /// Panels often quantize brightness by a few raw steps. Accept a two-percent
    /// window (at least two units) while still rejecting an ACKed-but-dropped set.
    static func readbackMatches(expected: UInt16, actual: UInt16, maximum: UInt16) -> Bool {
        let tolerance = max(2, Int(maximum) / 50)
        return abs(Int(expected) - Int(actual)) <= tolerance
    }
}
