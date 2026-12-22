import SwiftUI
import Observation
import AltranscribeCore

/// A floating Liquid Glass panel for captions, kept above other apps and in every Space, like Live Captions.
@MainActor @Observable final class CaptionWindow: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private(set) var isVisible = false
    init(model: AppModel) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 340),
                        styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView],
                        backing: .buffered, defer: false)
        super.init()
        panel.delegate = self
        panel.title = L("Altranscribe Captions")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        // The panel draws its own controls on hover; the traffic lights would cover the first words.
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 420, height: 130)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        // The person sizes the panel and the captions fill whatever size it has. As the window's own content view,
        // the hosting view also sized the window from the captions, and while the panel was being placed the two
        // could resize each other until AppKit stopped the app. Inside a plain view it only follows the panel.
        let host = NSHostingView(rootView: CaptionView(model: model) { [weak self] in self?.hide() }.tint(Color.ink))
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 340))
        host.frame = content.bounds
        content.addSubview(host)
        panel.contentView = content
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - 380, y: frame.minY + 60))
        }
    }
    /// The panel fades in where it was left, and fades out before it leaves the screen.
    func show() {
        isVisible = true
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.1 : 0.25
            panel.animator().alphaValue = 1
        }
    }
    func hide() {
        isVisible = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.1 : 0.2
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Showing it again mid-fade wins over the fade-out.
                guard let self, !self.isVisible else { return }
                self.panel.orderOut(nil)
            }
        }
    }
    func windowWillClose(_ notification: Notification) { isVisible = false }
    func updateLanguage() { panel.title = L("Altranscribe Captions") }
}

private struct CaptionView: View {
    @Bindable var model: AppModel
    let close: () -> Void
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var showingOptions = false
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The state is the dot; the controls come forward when the pointer is over the panel.
            HStack(spacing: 6) {
                PulsingDot(color: model.phase == .recording ? .systemRed : model.phase == .paused ? .systemOrange : .tertiaryLabelColor,
                           pulsing: model.phase == .recording, diameter: 7)
                Spacer()
                if hovering || showingOptions {
                    HStack(spacing: 6) {
                        control("textformat.size", help: L("Caption Options")) { showingOptions.toggle() }
                            .popover(isPresented: $showingOptions) {
                                Form { CaptionControls(model: model) }
                                    .formStyle(.grouped)
                                    .frame(width: 320)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        if model.isCapturing {
                            control(model.phase == .paused ? "play.fill" : "pause.fill",
                                    help: L(model.phase == .paused ? "Resume" : "Pause")) { model.togglePause() }
                            control("stop.fill", help: L("Stop")) { model.stopAndSave() }
                        }
                        control("xmark", help: L("Hide Captions")) { close() }
                    }
                    .transition(.opacity)
                }
            }
            .frame(height: 28)
            .animation(Motion.quick, value: model.phase)
            if !model.captionSegments.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: model.settings.captionSize * 0.55) {
                            ForEach(model.captionSegments) { segment in
                                captions(segment)
                                    .transition(.asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)),
                                                            removal: .opacity.animation(.easeOut(duration: 0.1))))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("caption-bottom")
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                        .animation(reduceMotion ? .easeInOut(duration: 0.12) : .smooth(duration: 0.55), value: model.captionSegments.map(\.id))
                    }
                    .defaultScrollAnchor(.bottom)
                    .defaultScrollAnchor(.top, for: .sizeChanges)
                    .defaultScrollAnchor(.top, for: .alignment)
                    .scrollIndicators(.never)
                    // Earlier sentences dissolve under the panel's controls instead of being cut off there.
                    .fadesUnderBars()
                    .task(id: contentHeight) {
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.55)) {
                            proxy.scrollTo("caption-bottom", anchor: .bottom)
                        }
                    }
                }
            } else if let notice = model.captionPlaceholder {
                Text(notice.text)
                    .font(.system(size: model.settings.captionSize * 0.86))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Image(systemName: "captions.bubble")
                    .font(.system(size: model.settings.captionSize, weight: .light))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
        }
        .animation(Motion.content, value: model.currentCaption == nil)
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .ignoresSafeArea()
        .onHover { value in withAnimation(Motion.quick) { hovering = value } }
        .onChange(of: model.settings) { _, _ in model.saveSettings() }
        .id(interfaceLanguage)
        .environment(\.locale, InterfaceLanguage.current.locale)
    }

    @ViewBuilder private func captions(_ segment: TranscriptSegment) -> some View {
        let size = model.settings.captionSize
        let translationOnly = model.settings.captionTranslationOnly && model.captionRecord?.targetLanguage != nil
        let current = segment.id == model.currentCaption?.id
        let shown = segment.shown
        VStack(alignment: .leading, spacing: size * 0.25) {
            if !translationOnly {
                StreamingText(segment.liveParagraphs(shown.text, limit: model.settings.visibleCaptionCount), active: current)
                    .font(.system(size: size, weight: .semibold))
                    .textSelection(.enabled)
            }
            if let translation = translationOnly ? segment.translation : shown.translation, segment.hasTranslation {
                // A translation that may still change is drawn fainter until it is final.
                StreamingText(segment.liveParagraphs(translation, limit: model.settings.visibleCaptionCount), active: current)
                    .font(.system(size: translationOnly ? size : size * 0.92, weight: translationOnly ? .semibold : .regular))
                    .foregroundStyle(segment.translationIsProvisional == true ? AnyShapeStyle(.tertiary)
                                     : translationOnly ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .textSelection(.enabled)
            } else if let error = segment.translationError {
                Text(error.text).font(.caption).foregroundStyle(.orange).transition(.opacity)
            }
        }
        .animation(Motion.content, value: segment.translation != nil)
        .animation(Motion.quick, value: segment.translationIsProvisional)
        .animation(Motion.quick, value: translationOnly)
        .modifier(SentenceEmphasis(current: current, scales: false))
    }

    /// Standard circular buttons on the glass panel, so the system draws their fill, press state and focus.
    private func control(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .contentTransition(.symbolEffect(.replace))
                .font(.system(size: 10, weight: .bold))
                .frame(width: 14, height: 14)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .help(help)
        .accessibilityLabel(help)
    }
}
