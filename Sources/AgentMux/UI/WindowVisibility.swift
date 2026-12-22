import AppKit
import SwiftUI

/// Reports whether its window is on screen: not minimized, hidden, or fully
/// covered.
struct WindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool
    enum Event {
        case attached(isKey: Bool), becameKey, closed
    }
    var onWindowEvent: ((Event) -> Void)? = nil

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.report = { visible = $0 }
        probe.onWindowEvent = onWindowEvent
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.report = { visible = $0 }
        probe.onWindowEvent = onWindowEvent
    }

    final class Probe: NSView {
        var report: ((Bool) -> Void)?
        var onWindowEvent: ((Event) -> Void)?
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return send(false) }
            observedWindow = window
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(windowChanged(_:)),
                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
            if let onWindowEvent {
                center.addObserver(self, selector: #selector(windowChanged(_:)),
                                   name: NSWindow.didBecomeKeyNotification, object: window)
                center.addObserver(self, selector: #selector(windowChanged(_:)),
                                   name: NSWindow.willCloseNotification, object: window)
                onWindowEvent(.attached(isKey: window.isKeyWindow))
            }
            send(window.occlusionState.contains(.visible))
        }

        @objc private func windowChanged(_ notification: Notification) {
            switch notification.name {
            case NSWindow.didBecomeKeyNotification: onWindowEvent?(.becameKey)
            case NSWindow.willCloseNotification: detach()
            default: send(window?.occlusionState.contains(.visible) ?? false)
            }
        }

        // SwiftUI may retain a closed window and its view hierarchy.
        private func detach() {
            guard let observedWindow else { return }
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.willCloseNotification] {
                NotificationCenter.default.removeObserver(self, name: name, object: observedWindow)
            }
            self.observedWindow = nil
            onWindowEvent?(.closed)
            send(false)
        }

        /// After the current view update, which may not change state.
        private func send(_ visible: Bool) {
            DispatchQueue.main.async { [weak self] in self?.report?(visible) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
