import Foundation

// One SIGINT source for the whole session. Installing and removing a handler per turn left
// moments where SIGINT was back at SIG_DFL, and a ctrl-c landing there killed claudeline.
// At the prompt the line editor has ISIG off and reads ctrl-c as a key, so nothing is lost
// by ignoring the signal while no handler is set.
enum InterruptRouter {
    private static let lock = NSLock()
    private static var handler: (() -> Void)?
    private static var source: DispatchSourceSignal?

    static func install() {
        lock.lock(); defer { lock.unlock() }
        guard source == nil else { return }
        signal(SIGINT, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        s.setEventHandler {
            lock.lock(); let h = handler; lock.unlock()
            h?()
        }
        s.resume()
        source = s
    }

    static func set(_ h: (() -> Void)?) {
        lock.lock(); handler = h; lock.unlock()
    }
}
