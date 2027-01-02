import SwiftUI

/// Keeps the changelog open while the pointer crosses into the scrollable popover.
struct UpdateButton: View {
    let version: String
    let notes: String?
    let install: () -> Void

    @State private var overButton = false
    @State private var overNotes = false
    @State private var showingNotes = false

    var body: some View {
        Button("Install \(version)", action: install)
            .buttonStyle(.prominent)
            .onHover { overButton = $0 }
            .task(id: overButton || overNotes) {
                guard notes != nil else { return }
                let hovering = overButton || overNotes
                do {
                    try await Task.sleep(for: .milliseconds(hovering ? 300 : 220))
                    showingNotes = hovering
                } catch { return }
            }
            .background {
                if let notes {
                    ChangelogAnchor(isPresented: showingNotes) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("What’s new in \(version)").font(.headline)
                            ScrollView {
                                Text(notes)
                                    .font(.body)
                                    .lineSpacing(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 280)
                        }
                        .padding(16)
                        .frame(width: 360)
                        .contentShape(Rectangle())
                        .onHover { overNotes = $0 }
                        .onDisappear { overNotes = false }
                    }
                }
            }
    }
}

/// A transient SwiftUI popover would consume the first click on Install.
private struct ChangelogAnchor<Content: View>: NSViewRepresentable {
    let isPresented: Bool
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> NSPopover {
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        return popover
    }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let popover = context.coordinator
        guard isPresented else { return popover.close() }
        guard !popover.isShown, view.window != nil else { return }
        let host = NSHostingController(rootView: content())
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minX)
    }

    static func dismantleNSView(_ view: NSView, coordinator: NSPopover) {
        coordinator.close()
    }
}
