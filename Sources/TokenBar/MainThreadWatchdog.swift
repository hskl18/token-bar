import Foundation
import os

/// Ends Token Bar when its main thread stops answering. An open status menu holds the Mac's mouse and keyboard,
/// so a hang there freezes every app until Token Bar exits; the crash report then shows where the main thread was.
enum MainThreadWatchdog {
    static func start(limit: TimeInterval = 10) {
        // System uptime stops while the Mac sleeps, so a wake is not read as a hang.
        let answered = OSAllocatedUnfairLock(initialState: ProcessInfo.processInfo.systemUptime)
        let thread = Thread {
            let main = CFRunLoopGetMain()
            while true {
                // Common modes also run during menu tracking and modal alerts, and while a main-queue task waits.
                CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) {
                    answered.withLock { $0 = ProcessInfo.processInfo.systemUptime }
                }
                CFRunLoopWakeUp(main)
                Thread.sleep(forTimeInterval: 1)
                let silent = ProcessInfo.processInfo.systemUptime - answered.withLock { $0 }
                if silent > limit {
                    fatalError("The main thread has not answered for \(Int(silent)) seconds")
                }
            }
        }
        thread.name = "Main thread watchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
    }
}
