import CoreFoundation
import Foundation
import IOKit
import IOKit.pwr_mgt

/// Acknowledges committed sleep after the helper confirms Auto, with a short deadline.
@MainActor
final class SystemPowerMonitor {
    // Swift cannot import the iokit_common_msg macros from IOMessage.h.
    enum Event: UInt32 {
        case canSleep = 0xe0000270
        case willSleep = 0xe0000280
        case willNotSleep = 0xe0000290
        case hasPoweredOn = 0xe0000300
    }

    private let model: AppModel
    private let deadline: TimeInterval
    private var connection: io_connect_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var wakeTask: Task<Void, Never>?

    init(model: AppModel, deadline: TimeInterval = 1) {
        self.model = model
        self.deadline = deadline
    }

    func start() -> Bool {
        connection = IORegisterForSystemPower(
            Unmanaged.passUnretained(self).toOpaque(), &notificationPort,
            { context, _, message, argument in
                guard let context, let event = Event(rawValue: message) else { return }
                let monitor = Unmanaged<SystemPowerMonitor>.fromOpaque(context).takeUnretainedValue()
                let token = Int(bitPattern: argument)
                MainActor.assumeIsolated {
                    monitor.receive(event) { [weak monitor] in
                        guard let monitor, monitor.connection != 0 else { return }
                        IOAllowPowerChange(monitor.connection, token)
                    }
                }
            }, &notifier
        )
        guard connection != 0, let notificationPort else {
            stop()
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notificationPort).takeUnretainedValue(),
                           .commonModes)
        return true
    }

    func stop() {
        wakeTask?.cancel()
        if notifier != 0 { IODeregisterForSystemPower(&notifier) }
        if let notificationPort {
            IONotificationPortDestroy(notificationPort)
            self.notificationPort = nil
        }
        if connection != 0 {
            IOServiceClose(connection)
            connection = 0
        }
    }

    func receive(_ event: Event, acknowledge: @escaping @MainActor () -> Void) {
        switch event {
        case .canSleep:
            // Another client can veto idle sleep. Keep polling until it is committed.
            acknowledge()
        case .willNotSleep:
            break
        case .willSleep:
            wakeTask?.cancel()
            let handBack = model.beginSystemSleep()
            // The app may stop running at the deadline. The helper can still finish a
            // request already sent, and independently recovers on disconnect or lease expiry.
            HandBackSequence.run(deadline: deadline, work: { await handBack.value }, reply: acknowledge)
        case .hasPoweredOn:
            wakeTask = Task { await model.systemDidWake() }
        }
    }
}
