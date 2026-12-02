import Foundation

/// SplitMix64: the same numbers for the same seed, on every machine.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// Runs every Swift concurrency job on the main thread, one after the other in the order they
/// became ready, so that a run can be repeated exactly.
enum MainThreadJobs {
    private typealias Original = @convention(thin) (UnownedJob) -> Void
    private typealias Hook = @convention(thin) (UnownedJob, Original) -> Void

    nonisolated(unsafe) private static var started = 0
    /// Takes a job that would have gone to the thread pool, to start it later.
    nonisolated(unsafe) private static var delay: (UnownedJob) -> Bool = { _ in false }

    /// `settle` is on its way back, which is never delayed.
    nonisolated(unsafe) private static var isSettling = false

    private static func slot(_ name: String) -> UnsafeMutablePointer<Hook?>? {
        dlsym(dlopen(nil, 0), name)?.assumingMemoryBound(to: Hook?.self)
    }

    @MainActor
    static func run(delaying delay: @escaping (UnownedJob) -> Bool, _ body: @MainActor () async -> Void) async -> Bool {
        guard let global = slot("swift_task_enqueueGlobal_hook"),
              let main = slot("swift_task_enqueueMainExecutor_hook") else { return false }
        let previous = (global.pointee, main.pointee)
        self.delay = delay
        global.pointee = { job, _ in
            if MainThreadJobs.isSettling || !MainThreadJobs.delay(job) { MainActor.shared.enqueue(job) }
        }
        main.pointee = { job, original in
            MainThreadJobs.started += 1
            original(job)
        }
        await body()
        (global.pointee, main.pointee) = previous
        self.delay = { _ in false }
        return true
    }

    /// Returns once every job has run as far as it can without time passing.
    @MainActor
    static func settle() async {
        var before: Int
        repeat {
            before = started
            // Behind everything that is ready now. Coming back from here is one job itself.
            await withCheckedContinuation { waiter in
                DispatchQueue.main.async {
                    isSettling = true
                    waiter.resume()
                    isSettling = false
                }
            }
        } while started > before + 1
    }
}

/// A clock that only moves when told to. Like a Mac's, it has a time that runs on during sleep and
/// one that doesn't.
final class VirtualTime: @unchecked Sendable {
    private struct Timer {
        var due: TimeInterval
        var duringSleep: Bool
        var isApp: Bool
        var action: () -> Void
    }

    private(set) var now: TimeInterval = 0
    private(set) var awake: TimeInterval = 0
    /// The app isn't getting any time to run. What it waits for has to wait for it.
    var appIsStopped = false
    /// How long the app has been able to run.
    private(set) var appRunning: TimeInterval = 0
    private var timers: [Int: Timer] = [:]
    private var nextID = 0

    func newID() -> Int {
        nextID += 1
        return nextID
    }

    /// `duringSleep`: whether time spent asleep counts. Nothing runs before the Mac wakes either way.
    @discardableResult
    func after(_ delay: TimeInterval, duringSleep: Bool = false, isApp: Bool = false, id: Int? = nil,
               _ action: @escaping () -> Void) -> Int {
        let id = id ?? newID()
        timers[id] = Timer(due: (duringSleep ? now : awake) + max(0, delay), duringSleep: duringSleep, isApp: isApp, action: action)
        return id
    }

    func cancel(_ id: Int) { timers[id] = nil }

    func fireNow(_ id: Int) { timers.removeValue(forKey: id)?.action() }

    /// Lets this much time pass within one uninterrupted piece of work.
    func spend(_ seconds: TimeInterval) {
        now += seconds
        awake += seconds
        if !appIsStopped { appRunning += seconds }
    }

    func sleep(_ seconds: TimeInterval) { now += seconds }

    /// What the app waits with instead of `Task.sleep`. Like that, it returns at once when cancelled.
    func wait(_ seconds: TimeInterval) async {
        let id = newID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if Task.isCancelled { return waiter.resume() }
                after(seconds, duringSleep: true, isApp: true, id: id) { waiter.resume() }
            }
        } onCancel: { fireNow(id) }
    }

    @MainActor
    func advance(_ seconds: TimeInterval, afterEach check: () -> Void) async {
        let end = awake + seconds
        await MainThreadJobs.settle()
        check()
        while let (id, wait) = next(), awake + wait <= end {
            spend(wait)
            fireNow(id)
            await MainThreadJobs.settle()
            check()
        }
        if awake < end { spend(end - awake) }
    }

    private func next() -> (id: Int, wait: TimeInterval)? {
        timers.filter { !(appIsStopped && $0.value.isApp) }
            .map { (id: $0.key, wait: max(0, $0.value.due - ($0.value.duringSleep ? now : awake))) }
            .min { ($0.wait, $0.id) < ($1.wait, $1.id) }
    }
}
