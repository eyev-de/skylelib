import Foundation

/// Process-wide thread that owns the EASession streams: their delegate events, the reads that feed
/// the C parser and the output stream's space events all run on its run loop, never on the main thread.
///
/// The main thread also runs Dart (merged platform/UI thread). While it is busy nothing drained the input
/// stream, iOS stopped taking data from the accessory, and the firmware dropped every packet whose USB
/// write did not complete within its timeout - lost recording chunks, video frames and responses.
final class StreamIOThread: Thread {
    private let ready = DispatchSemaphore(value: 0)
    private var cfRunLoop: CFRunLoop?
    private(set) var runLoop: RunLoop!

    override init() {
        super.init()
        name = "de.eyev.flutter_skyle.stream-io"
        qualityOfService = .userInteractive
    }

    /// Starts the thread and returns once its run loop accepts work.
    func startAndWait() {
        start()
        ready.wait()
    }

    override func main() {
        runLoop = RunLoop.current
        cfRunLoop = CFRunLoopGetCurrent()
        // A run loop without sources returns at once; the port keeps it alive while no stream is scheduled
        runLoop.add(NSMachPort(), forMode: .default)
        ready.signal()
        while true {
            autoreleasepool {
                _ = runLoop.run(mode: .default, before: .distantFuture)
            }
        }
    }

    /// Runs `block` on this thread and waits for it; runs inline when already on it.
    func performSync(_ block: @escaping () -> Void) {
        if Thread.current == self {
            block()
            return
        }
        let done = DispatchSemaphore(value: 0)
        perform {
            block()
            done.signal()
        }
        done.wait()
    }

    /// Queues `block` on this thread's run loop.
    func perform(_ block: @escaping () -> Void) {
        guard let loop = cfRunLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(loop)
    }
}
