import AppKit
import SwiftUI

struct TimelineToolControls: View {
    @Bindable var listening: EpisodeListeningState
    var showsPrimary = true
    var showsCommand = true

    var body: some View {
        HStack(spacing: 4) {
            if showsPrimary { selector("Primary tool", selection: $listening.tool, command: false) }
            if showsCommand { selector("Command-click tool", selection: $listening.commandTool, command: true) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Timeline tools")
        .accessibilityValue(listening.effectiveTool.rawValue)
        .accessibilityIdentifier(showsPrimary && showsCommand ? "alignment.waveforms.tools"
                                : showsPrimary ? "alignment.waveforms.primaryTools" : "alignment.waveforms.commandTools")
    }

    private func selector(_ title: String, selection: Binding<EpisodeListeningState.Tool>, command: Bool) -> some View {
        NativeActionMenu(label: title, symbol: selection.wrappedValue.symbol,
            identifier: command ? "alignment.waveforms.commandTool" : "alignment.waveforms.tool",
            value: selection.wrappedValue.rawValue, prefix: command ? "⌘" : nil,
            actions: EpisodeListeningState.Tool.allCases.map { tool in
                .init(title: tool.rawValue, symbol: tool.symbol, isSelected: tool == selection.wrappedValue) {
                    selection.wrappedValue = tool
                }
            })
        .frame(width: command ? 58 : 44, height: 24)
        .padding(2)
        .background((listening.commandHeld == command ? Color.accentColor : .clear).opacity(0.15),
                    in: RoundedRectangle(cornerRadius: 5))
        .help(command
              ? "Hold Command to use \(selection.wrappedValue.rawValue); release to restore the primary tool."
              : "Pointer selects intervals. Hold Option to show selection edges across all tracks. Automation moves fade points horizontally and flat levels vertically. Move recorder respects locks. Reviewed and Reject act on filler regions.")
    }
}

struct TimelineToolModifierMonitor: NSViewRepresentable {
    let listening: EpisodeListeningState

    func makeNSView(context: Context) -> MonitorView { MonitorView(listening: listening) }
    func updateNSView(_ nsView: MonitorView, context: Context) { nsView.updateListening(listening) }
    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) { nsView.stop() }

    final class MonitorView: NSView {
        private(set) var listening: EpisodeListeningState
        private var monitor: Any?
        private var resignObserver: NSObjectProtocol?

        init(listening: EpisodeListeningState) {
            self.listening = listening
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .leftMouseDown, .leftMouseUp]) {
                [weak self] event in
                guard let self, (event.window ?? NSApp.keyWindow) === self.window, self.window?.isKeyWindow == true,
                      self.window?.attachedSheet == nil else { return event }
                self.process(event)
                return event
            }
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.listening.updateToolModifiers([]) }
            }
        }

        func process(_ event: NSEvent) {
            listening.updateToolModifiers(event.modifierFlags)
        }

        func updateListening(_ value: EpisodeListeningState) {
            guard listening !== value else { return }
            listening.updateToolModifiers([])
            listening = value
            listening.updateToolModifiers(window?.isKeyWindow == true && window?.attachedSheet == nil
                ? NSEvent.modifierFlags : [])
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            monitor = nil
            resignObserver = nil
            listening.updateToolModifiers([])
        }
    }
}
