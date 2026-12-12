import AppKit
import SwiftUI

/// macOS has no API to add a share to the Finder sidebar. So, like apps that ask for
/// Full Disk Access, Magic Mount opens the right Finder window and shows next to it
/// what to drag where.
@MainActor
enum SidebarHelp {
    private static var panel: NSPanel?

    static func show(_ mountPoint: URL) {
        show([mountPoint])
    }

    /// Several shares at once. The sidebar takes one item per drag, so each share
    /// gets its own icon to drag, one after the other.
    static func show(_ mountPoints: [URL]) {
        guard !mountPoints.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(mountPoints)
        let name = mountPoints.count == 1
            ? FileManager.default.displayName(atPath: mountPoints[0].path)
            : String(localized: "\(mountPoints.count) Shares")

        panel?.close()
        let volumes = mountPoints.map { Volume(url: $0, icon: NSWorkspace.shared.icon(forFile: $0.path)) }
        let view = SidebarHelpView(name: name, volumes: volumes) {
            Self.panel?.close()
            Self.panel = nil
        }
        let hosting = NSHostingController(rootView: view)
        let newPanel = NSPanel(contentViewController: hosting)
        newPanel.styleMask = [.titled, .closable, .nonactivatingPanel]
        newPanel.title = String(localized: "Add to Finder Sidebar")
        newPanel.level = .floating
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            newPanel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - newPanel.frame.width - 24, y: frame.maxY - 24))
        }
        newPanel.orderFrontRegardless()
        panel = newPanel
    }
}

private struct Volume: Identifiable {
    let url: URL
    let icon: NSImage
    var id: URL { url }
    var name: String { FileManager.default.displayName(atPath: url.path) }
}

private struct SidebarHelpView: View {
    let name: String
    let volumes: [Volume]
    let done: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 84), spacing: 8)]

    var body: some View {
        VStack(spacing: 16) {
            // Shows the way instead of explaining it.
            SidebarDemo(icon: volumes.first?.icon ?? NSWorkspace.shared.icon(for: .volume))
                .frame(height: 150)
                .accessibilityElement()
                .accessibilityLabel(Text("Drag the icons into Favorites in the Finder sidebar."))

            // The icons are the shares themselves: drag them straight into the sidebar.
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(volumes) { volume in
                        VStack(spacing: 4) {
                            VolumeDragSource(volume: volume)
                                .frame(width: 56, height: 56)
                                .accessibilityLabel(Text(verbatim: volume.name))
                            Text(verbatim: volume.name)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: volumes.count <= 8)

            Button("Done", action: done)
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// A tiny Finder window: a share icon glides into Favorites and drops in
/// where a blue insertion line appears. Loops; holds still with Reduce Motion.
private struct SidebarDemo: View {
    let icon: NSImage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let cycle = 3.2

    var body: some View {
        if reduceMotion {
            frame(at: 0.62)
        } else {
            TimelineView(.animation) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                frame(at: (t.truncatingRemainder(dividingBy: Self.cycle)) / Self.cycle)
            }
        }
    }

    /// `p` runs from 0 to 1 once per loop.
    private func frame(at p: Double) -> some View {
        GeometryReader { geo in
            let sidebarWidth: CGFloat = 140
            let travel = smooth((p - 0.1) / 0.5)          // 0.1 to 0.6: moving
            let landed = p >= 0.6 && p < 0.8              // insertion line shows
            let added = p >= 0.68                         // entry in the list
            let fade = p < 0.8 ? 1 : max(0, 1 - (p - 0.8) / 0.08)
            let start = CGPoint(x: sidebarWidth + (geo.size.width - sidebarWidth) * 0.6, y: geo.size.height * 0.6)
            let end = CGPoint(x: sidebarWidth * 0.42, y: 76)
            let ghost = CGPoint(x: start.x + (end.x - start.x) * travel,
                                y: start.y + (end.y - start.y) * travel - sin(travel * .pi) * 18)

            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Favorites").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.bottom, 2)
                        row("airplayaudio", "AirDrop")
                        row("square.grid.2x2", String(localized: "Applications"))
                        ZStack(alignment: .leading) {
                            if added {
                                HStack(spacing: 6) {
                                    Image(nsImage: icon).resizable().frame(width: 14, height: 14)
                                    Text("Share").lineLimit(1)
                                }
                            }
                            Capsule().fill(Color.accentColor).frame(height: 2)
                                .opacity(landed && !added ? 1 : 0)
                        }
                        .frame(height: added ? 16 : 4)
                        row("menubar.dock.rectangle", String(localized: "Desktop"))
                        row("doc", String(localized: "Documents"))
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .padding(10)
                    .frame(width: sidebarWidth, alignment: .leading)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(.quaternary.opacity(0.6))

                    Rectangle().fill(.background.opacity(0.6))
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))

                if p >= 0.05 && p < 0.68 {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 36, height: 36)
                        .opacity(0.9)
                        .shadow(radius: 3, y: 2)
                        .position(ghost)
                }
            }
            .animation(.easeOut(duration: 0.15), value: added)
            .opacity(fade)
        }
    }

    private func row(_ symbol: String, _ title: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(Color.accentColor).frame(width: 14)
            Text(verbatim: title).lineLimit(1)
        }
        .frame(height: 16)
    }

    private func smooth(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c * c * (3 - 2 * c)
    }
}

/// The share's icon, draggable like in the Finder. SwiftUI's onDrag hands the
/// Finder a copy in a cache folder; this puts the volume's own file URL on the
/// pasteboard, so the sidebar adds the share itself. One share per drag: the
/// sidebar doesn't take several items at once.
private struct VolumeDragSource: NSViewRepresentable {
    let volume: Volume

    func makeNSView(context: Context) -> DragView {
        DragView(volume: volume)
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.volume = volume
        view.needsDisplay = true
    }

    final class DragView: NSView, NSDraggingSource {
        var volume: Volume

        init(volume: Volume) {
            self.volume = volume
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func draw(_ dirtyRect: NSRect) {
            volume.icon.draw(in: bounds)
        }

        override func mouseDown(with event: NSEvent) {}

        override func mouseDragged(with event: NSEvent) {
            let item = NSDraggingItem(pasteboardWriter: volume.url as NSURL)
            item.setDraggingFrame(bounds, contents: volume.icon)
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.link, .generic] : []
        }
    }
}
