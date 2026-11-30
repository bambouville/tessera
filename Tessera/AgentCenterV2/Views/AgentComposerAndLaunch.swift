import GameController
import PhotosUI
import SwiftUI
import TesseraCore
import UniformTypeIdentifiers

/// Shared by the thread's title, footer and composer. Keep material observation
/// local to chrome; scrolling does not publish geometry into this modifier.
struct AgentThreadChromeSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.designTokens) private var T

    func body(content: Content) -> some View {
        content
            .floatingGlass(reduceTransparency ? .solid : appearance?.chromeMaterial ?? .highestSupported,
                           tint: T.sidebarBg, solidFill: T.panelBg, in: shape)
            .overlay(shape.strokeBorder(T.border, lineWidth: 0.5))
            .stackBoundary()
    }
}

struct AgentComposerView: View {
    @Bindable var model: AgentCenterV2PresentationModel
    let thread: AgentThreadSnapshot
    let isCompact: Bool
    @Environment(\.designTokens) private var T
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.duoDeckPlacement) private var deckPlacement
    @Environment(AppearancePreferences.self) private var appearance: AppearancePreferences?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(AgentThreadPresentationStore.self) private var presentationStore: AgentThreadPresentationStore?
    @State private var composerFocused = false
    @State private var composerOwner = UUID()
    @State private var menuBackstop = AgentChromeMenuBackstop()

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Menu {
                Button("File") {
                    model.prepareAttachments(for: thread, source: .file, composerWasFocused: composerFocused)
                }
                .accessibilityIdentifier("agent-center-v2-attach-file")
                Button("Photo") {
                    model.prepareAttachments(for: thread, source: .photo, composerWasFocused: composerFocused)
                }
                .accessibilityIdentifier("agent-center-v2-attach-photo")
            } label: {
                Group {
                    if isUploading {
                        ProgressView().controlSize(.small)
                            .accessibilityIdentifier("agent-center-v2-upload-progress")
                    } else {
                        Image(systemName: "plus").font(.system(size: 17, weight: .regular))
                    }
                }
                .foregroundStyle(T.fgMuted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(AgentComposerButtonStyle())
            .disabled(isSending || isUploading || thread.binding == nil)
            .accessibilityIdentifier("agent-center-v2-attach")
            .accessibilityLabel(isUploading ? "Uploading Attachment" : "Add Attachment")
            .simultaneousGesture(backstopArming)
            .background {
                Circle().fill(T.opaquePanelBg).opacity(menuBackstop.isOn ? 1 : 0)
                Color.clear.modifier(AgentThreadChromeSurface(shape: Circle()))
            }
            messageCapsule
        }
        .padding(.horizontal, isCompact ? 12 : 16)
        .padding(.vertical, 7)
        .background { if !floatsOverTranscript { T.panelBg } }
        .overlay(alignment: .top) { if !floatsOverTranscript { Rectangle().fill(T.border).frame(height: 1) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-center-v2-composer-chrome")
        .stackBoundary()
        .onAppear { model.setComposerMounted(true, for: thread.summary.id) }
        .onDisappear {
            menuBackstop.cancel()
            if presentationStore?.isCurrentComposer(for: thread.summary.id, owner: composerOwner) ?? true {
                model.setComposerMounted(false, for: thread.summary.id)
            }
        }
        .stackBoundary()
    }


    /// Only the controls that open a menu arm the opaque backstop (a menu drops
    /// the glass backdrop); a tap elsewhere in the composer must not flash it.
    private var backstopArming: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in menuBackstop.touchChanged(true) }
            .onEnded { _ in menuBackstop.touchChanged(false) }
    }

    private var messageCapsule: some View {
            HStack(alignment: .bottom, spacing: 2) {
            AgentComposerTextView(
                threadID: thread.summary.id,
                text: Binding(
                    get: { model.draftBinding(for: thread.summary.id) },
                    set: { model.setDraft($0, for: thread.summary.id) }
                ),
                isFocused: $composerFocused,
                focusRequest: model.composerFocusRequest,
                consumeFocusRequest: { model.consumeComposerFocusRequest($0) },
                placeholder: placeholder,
                fontSize: composerFontSize,
                textColor: UIColor(T.fg),
                tintColor: UIColor(T.accent),
                onSend: { if hasDraft { model.sendDraft(for: thread) } },
                presentationStore: presentationStore,
                presentationOwner: composerOwner,
                isSelectedThread: { model.selectedThreadID == thread.summary.id },
                onMount: { model.setComposerMounted(true, for: thread.summary.id) },
                onUnmount: {
                    model.setComposerMounted(false, for: thread.summary.id)
                    if model.selectedThreadID == nil || model.selectedThreadID == thread.summary.id,
                       model.keyboardFocus == .composer { model.keyboardFocus = .none }
                },
                onRestoreFocus: { model.requestComposerFocus(for: thread.summary.id) },
                onFocusChange: { focused in
                    if focused { model.keyboardFocus = .composer }
                    else if model.keyboardFocus == .composer { model.keyboardFocus = .none }
                }
            )
            .frame(maxWidth: .infinity)
            .overlay(alignment: .topLeading) {
                if model.draftBinding(for: thread.summary.id).isEmpty {
                    Text(placeholder)
                        .font(.system(size: composerFontSize))
                        .foregroundStyle(T.fgDim)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 13)
            .overlay(alignment: .topLeading) {
                if AgentTextInsertion.shellCommand(provider: thread.summary.id.providerID.rawValue,
                                                   text: model.draftBinding(for: thread.summary.id)) != nil {
                    // Fixed size: it sits in the field's 13 pt top inset and
                    // must not grow over the draft at large Dynamic Type.
                    Label("Shell Command", systemImage: "terminal")
                        .font(Typography.uiFixed(size: 9)).foregroundStyle(T.fgMuted)
                        .lineLimit(1).allowsHitTesting(false)
                        // Centres the label between the pill's edge and the draft's first line.
                        .padding(.top, 2)
                        .accessibilityIdentifier("agent-composer-shell-indicator")
                        .accessibilityLabel("Shell Command")
                }
            }
            // A laptop-folded Duo types into the top half with the keyboard
            // over the desk; iPhone keyboards have no key to put it away.
            if deckPlacement?.keyboardUp == true {
                Button(action: Self.hideKeyboard) {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(T.fgMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(AgentComposerButtonStyle())
                .accessibilityIdentifier("agent-center-v2-hide-keyboard")
                .accessibilityLabel("Hide Keyboard")
            }
            // The mic retains its empty-draft slot; stop is the trailing action.
            if hasDraft {
                AgentInterruptGate(thread: thread) { interruptButton }
            }
            Button {
                if hasDraft { model.sendDraft(for: thread) }
                else { model.onAction?(.beginDictation(thread.summary.id)) }
            } label: {
                Group {
                    if isSending {
                        ProgressView().controlSize(.small)
                            .accessibilityIdentifier("agent-center-v2-send-progress")
                    } else {
                        // ⌘↩ is listed in the system's hold-⌘ overlay (the text
                        // view's titled key command), not drawn on the button.
                        Image(systemName: hasDraft ? "arrow.up" : "mic")
                            .font(.system(size: 17, weight: .medium))
                    }
                }
                .foregroundStyle(hasDraft ? T.fg : T.fgMuted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(AgentComposerButtonStyle())
            .disabled(isSending || isUploading)
            .accessibilityIdentifier(hasDraft || isSending ? "agent-center-v2-send" : "agent-center-v2-dictation")
            .accessibilityLabel(isSending ? "Sending Message" : hasDraft ? "Send" : "Dictate Message")
            .accessibilityValue(showsSendShortcut ? "Command return" : "")
            .simultaneousGesture(backstopArming)
            .contextMenu {
                if thread.summary.id.providerID == .codex, thread.summary.status == .working, hasDraft {
                    Button("Queue Message") { model.sendDraft(for: thread, queueWhenWorking: true) }
                        .disabled(isSending || isUploading)
                }
            } preview: {
                Text("Queue Message").padding()
                    .background(T.opaquePanelBg)
                    .onAppear { menuBackstop.menuPresenceChanged(true) }
                    .onDisappear { menuBackstop.menuPresenceChanged(false) }
            }
            if !hasDraft {
                AgentInterruptGate(thread: thread) { interruptButton }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 2)
        .background {
            if menuBackstop.isOn { RoundedRectangle(cornerRadius: 22).fill(T.opaquePanelBg) }
            if floatsOverTranscript {
                Color.clear.modifier(AgentThreadChromeSurface(shape: RoundedRectangle(cornerRadius: 22, style: .continuous)))
            } else {
                RoundedRectangle(cornerRadius: 22, style: .continuous).fill(T.inputBgSoft)
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(T.border, lineWidth: 1))
            }
        }
        .stackBoundary()
    }

    private var floatsOverTranscript: Bool { !reduceTransparency && (appearance?.chromeMaterial ?? .highestSupported) != .solid }

    private var interruptButton: some View {
        Button { model.onAction?(.interrupt(thread.summary.id)) } label: {
            ZStack {
                Circle().fill(T.fg).frame(width: 30, height: 30)
                Rectangle().fill(T.inputBgSoft).frame(width: 10, height: 10)
            }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(AgentComposerButtonStyle())
        .accessibilityLabel("Interrupt")
        .accessibilityIdentifier("agent-center-v2-interrupt")
    }

    private var isSending: Bool { model.pendingSends[thread.summary.id] != nil }
    private var isUploading: Bool { model.uploadingThreads.contains(thread.summary.id) }
    private var hasDraft: Bool { !model.draftBinding(for: thread.summary.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// ⌘↩ exists only on a hardware keyboard, on iPad and iPhone alike, so
    /// VoiceOver names it only with one attached and only while the button
    /// sends. Sighted people find it in the hold-⌘ overlay.
    private var showsSendShortcut: Bool { hasDraft && !isSending && !isUploading && AgentHardwareKeyboard.shared.isConnected }
    /// Prose size scaled like `tesseraSansScaled`, shared by the UIKit text
    /// view and its placeholder so both render one font.
    private var composerFontSize: CGFloat {
        UIFontMetrics(forTextStyle: .body).scaledValue(
            for: AgentTranscriptTypography.proseSize(isPhone: CompactLayout.isPhone(horizontalSizeClass)),
            compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        )
    }
    static func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private var placeholder: String {
        // "answer above" points at the conversation's prompt card.
        switch thread.summary.status {
        case .waitingForInput: return String(localized: "Answer above, or type to redirect")
        case .working: return String(localized: "Message \(thread.summary.providerName)…")
        case .idle, .finished, .unavailable: return String(localized: "Prompt \(thread.summary.providerName)…")
        }
    }
}

/// Observable GameController keyboard presence for the composer's shortcut
/// hint; `GCKeyboardShim` answers once, this follows connects and disconnects.
@MainActor @Observable
final class AgentHardwareKeyboard {
    static let shared = AgentHardwareKeyboard()
    private(set) var isConnected: Bool

    private init() {
        isConnected = GCKeyboardShim.isConnected
        #if DEBUG
        if ProcessInfo.processInfo.environment["TESSERA_AGENT_CENTER_V2_HARNESS_HARDWARE_KEYBOARD"] == "1" {
            isConnected = true
            return
        }
        #endif
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isConnected = GCKeyboardShim.isConnected }
            }
        }
    }
}

/// The composer's UIKit text view. SwiftUI's vertical `TextField` treats a
/// hardware Return as a submission: the field swallows the key-down and ends
/// editing on key-up, so Return can never add a line. A `UITextView` inserts
/// newlines natively for Return and ⇧Return, IME composition included, and
/// ⌘Return and ⌃Return send through priority key commands on the text view
/// itself (the terminal's pattern), ahead of any text-system handling.
struct AgentComposerTextView: UIViewRepresentable {
    let threadID: AgentThreadID
    @Binding var text: String
    @Binding var isFocused: Bool
    let focusRequest: AgentCenterV2PresentationModel.ComposerFocusRequest?
    let consumeFocusRequest: (AgentCenterV2PresentationModel.ComposerFocusRequest) -> Bool
    let placeholder: String
    let fontSize: CGFloat
    let textColor: UIColor
    let tintColor: UIColor
    let onSend: () -> Void
    var presentationStore: AgentThreadPresentationStore? = nil
    var presentationOwner = UUID()
    var isSelectedThread: () -> Bool = { true }
    var onMount: () -> Void = {}
    var onUnmount: () -> Void = {}
    var onRestoreFocus: () -> Void = {}
    var onFocusChange: (Bool) -> Void = { _ in }
    private static let maximumLines: CGFloat = 5

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ComposerTextView {
        let view = ComposerTextView()
        HiddenStatusBarScrollToTopPolicy.apply(to: view)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.smartInsertDeleteType = .no
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.accessibilityIdentifier = "agent-center-v2-composer"
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let coordinator = context.coordinator
        view.onWindowChange = { [weak coordinator] view in coordinator?.windowChanged(view) }
        coordinator.mount(view)
        return view
    }

    func updateUIView(_ view: ComposerTextView, context: Context) {
        let switchedThread = context.coordinator.threadID != threadID
        // An unfinished composition belongs to the old thread's draft: commit
        // it while the coordinator still writes through that draft's binding.
        if switchedThread, view.markedTextRange != nil { view.unmarkText() }
        if switchedThread { context.coordinator.unmount() }
        context.coordinator.parent = self
        view.onSend = onSend
        if view.font?.pointSize != fontSize { view.font = .systemFont(ofSize: fontSize) }
        view.textColor = textColor
        view.tintColor = tintColor
        view.accessibilityLabel = placeholder
        if switchedThread {
            context.coordinator.threadID = threadID
            view.text = text
            context.coordinator.mount(view)
        } else if view.text != text, view.markedTextRange == nil {
            // Never rewrite the text under an IME composition or a matching
            // edit; either would reset the caret.
            view.text = text
        }
        if let request = focusRequest, request.threadID == threadID,
           context.coordinator.lastFocusRequestID != request.id {
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak view] in
                guard coordinator.threadID == request.threadID,
                      coordinator.lastFocusRequestID != request.id,
                      coordinator.isMounted,
                      coordinator.isCurrent,
                      let view, view.window != nil,
                      coordinator.parent.consumeFocusRequest(request) else { return }
                coordinator.lastFocusRequestID = request.id
                view.becomeFirstResponder()
            }
        }
    }

    static func dismantleUIView(_ view: ComposerTextView, coordinator: Coordinator) {
        if view.markedTextRange != nil { view.unmarkText() }
        coordinator.unmount()
        view.onWindowChange = nil
        view.delegate = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposerTextView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? max(uiView.bounds.width, 1)
        let lineHeight = (uiView.font ?? .systemFont(ofSize: fontSize)).lineHeight
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: ceil(min(max(fitting, lineHeight), lineHeight * Self.maximumLines)))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: AgentComposerTextView
        var threadID: AgentThreadID
        var lastFocusRequestID: UUID?
        private let owner: UUID
        private(set) var isMounted = false
        private var restoresFocus = false
        init(_ parent: AgentComposerTextView) {
            self.parent = parent
            threadID = parent.threadID
            owner = parent.presentationOwner
        }

        var isCurrent: Bool { parent.presentationStore?.isCurrentComposer(for: threadID, owner: owner) ?? true }

        func mount(_ view: ComposerTextView) {
            isMounted = true
            let selected = parent.isSelectedThread
            restoresFocus = parent.presentationStore?.mountComposer(for: threadID, owner: owner,
                snapshot: { [weak view] in selected() && view?.retainsFocus == true }) ?? false
            parent.onMount()
            if view.isFirstResponder { parent.isFocused = true; parent.onFocusChange(true) }
            windowChanged(view)
        }

        func unmount() {
            guard isMounted else { return }
            isMounted = false
            restoresFocus = false
            if parent.presentationStore?.unmountComposer(for: threadID, owner: owner) ?? true {
                parent.onUnmount()
            }
        }

        func windowChanged(_ view: ComposerTextView) {
            guard view.window != nil, restoresFocus else { return }
            restoresFocus = false
            let expectedThread = threadID
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, self.isMounted, self.isCurrent, self.threadID == expectedThread,
                      view?.window != nil, self.parent.isSelectedThread() else { return }
                // Use the existing one-shot, selection-checked focus request.
                self.parent.onRestoreFocus()
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            if parent.text != textView.text { parent.text = textView.text }
        }
        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.isFocused = true
            if isMounted && isCurrent { parent.onFocusChange(true) }
        }
        func textViewDidEndEditing(_ textView: UITextView) {
            parent.isFocused = false
            if isMounted && isCurrent { parent.onFocusChange(false) }
        }
    }

    final class ComposerTextView: UITextView {
        var onSend: (() -> Void)?
        var onWindowChange: ((ComposerTextView) -> Void)?
        private var focusBeforeRemoval = false
        private var leavingWindow = false

        var retainsFocus: Bool { leavingWindow ? focusBeforeRemoval : isFirstResponder }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil, window != nil {
                focusBeforeRemoval = isFirstResponder
                leavingWindow = true
            } else if newWindow != nil {
                leavingWindow = false
            }
            super.willMove(toWindow: newWindow)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(self)
        }

        override var keyCommands: [UIKeyCommand]? {
            let send = ScreenShortcut.sendMessage.bindings.map { binding in
                let command = UIKeyCommand(title: ScreenShortcut.sendMessage.title, action: #selector(sendFromKeyboard),
                                           input: binding.key.keyCommandInput, modifierFlags: binding.modifierFlags)
                command.wantsPriorityOverSystemBehavior = true
                return command
            }
            return (super.keyCommands ?? []) + send
        }

        @objc private func sendFromKeyboard() {
            // Commit an IME composition first, as Return would, so the
            // send carries what the field shows.
            if markedTextRange != nil { unmarkText() }
            onSend?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // Scrolling is only for drafts past five lines; a draft that fits
            // must not keep an offset from before the frame grew.
            if contentSize.height <= bounds.height + 0.5, contentOffset.y != 0 { contentOffset = .zero }
        }
    }
}

private struct AgentComposerButtonStyle: ButtonStyle {
    @Environment(\.designTokens) private var T
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? T.border : .clear, in: Circle())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

struct AgentAttachmentPhotoPicker: UIViewControllerRepresentable {
    let request: AgentCenterV2PresentationModel.AttachmentPickerRequest
    let onStartLoading: (@escaping () -> Void) -> Bool
    let onCompletion: (Result<[URL], Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: PHPickerViewController, coordinator: Coordinator) {
        coordinator.cancel()
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: AgentAttachmentPhotoPicker
        private var completed = false
        private var loadingTask: Task<Void, Never>?
        private var load: AgentAttachmentPhotoLoad?
        init(_ parent: AgentAttachmentPhotoPicker) { self.parent = parent }

        func cancel() {
            loadingTask?.cancel()
            load?.cancel()
            loadingTask = nil
            load = nil
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !completed else { return }
            completed = true
            guard !results.isEmpty else { parent.onCompletion(.success([])); return }
            let load = AgentAttachmentPhotoLoad(directory: parent.request.photoDirectory)
            self.load = load
            guard parent.onStartLoading({ [weak self] in self?.cancel() }) else { cancel(); return }
            picker.view.isUserInteractionEnabled = false
            let directory = parent.request.photoDirectory
            loadingTask = Task { @MainActor [self] in
                do {
                    var urls: [URL] = []
                    for result in results {
                        let provider = result.itemProvider
                        let name = provider.suggestedName
                        let url = try await load.loadFile(suggestedName: name) { completion in
                            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, error in
                                completion(url, error)
                            }
                        }
                        urls.append(url)
                    }
                    try Task.checkCancellation()
                    loadingTask = nil
                    self.load = nil
                    parent.onCompletion(.success(urls))
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    loadingTask = nil
                    self.load = nil
                    guard !Task.isCancelled else { return }
                    parent.onCompletion(.failure(error))
                }
            }
        }
    }
}

struct AgentLaunchSheet: View {
    @Bindable var model: AgentCenterV2PresentationModel
    let mode: AgentCenterV2PresentationModel.LaunchMode
    let isCompact: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.designTokens) private var T

    private var selectedTarget: AgentCenterV2PresentationModel.LaunchTarget? {
        model.launchTargets.first { $0.id == model.launchDraft.targetID }
    }

    private var availableProviders: [AgentProviderID] {
        let capability: AgentActionCapability = isFork ? .fork : .spawn
        return (selectedTarget?.providerIDs ?? []).filter {
            AgentProviderRegistry.builtIn.manifest(for: $0)?.actions.contains(capability) == true
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    field("Task") {
                        TextField(isFork ? "What should this branch do differently…" : "Describe the task…", text: $model.launchDraft.task, axis: .vertical)
                            .lineLimit(3...8)
                            .fieldStyle(T)
                    }
                    field("Name · Optional") {
                        TextField(isFork ? "Name this fork…" : "Name this thread…", text: $model.launchDraft.name)
                            .fieldStyle(T)
                    }
                    field("Host · Live Sessions Only") {
                        AgentCenterV2FlowLayout(spacing: 7) {
                            ForEach(model.launchTargets) { target in
                                choice(target.title, detail: target.detail, selected: model.launchDraft.targetID == target.id) {
                                    model.launchDraft.targetID = target.id
                                    let capability: AgentActionCapability = isFork ? .fork : .spawn
                                    model.launchDraft.providerID = target.providerIDs.first {
                                        AgentProviderRegistry.builtIn.manifest(for: $0)?.actions.contains(capability) == true
                                    }
                                    model.launchDraft.directory = target.recentDirectories.first ?? ""
                                    model.launchDraft.windowID = target.windows.first?.id
                                    model.launchDraft.paneID = target.windows.first?.paneIDs.first
                                }
                            }
                        }
                    }
                    if !isFork {
                        field("Agent") {
                            AgentCenterV2FlowLayout(spacing: 7) {
                                ForEach(availableProviders, id: \.self) { provider in
                                    choice(provider.rawValue, selected: model.launchDraft.providerID == provider) { model.launchDraft.providerID = provider }
                                }
                            }
                        }
                    }
                    field("Directory · Validated Remote Locations") {
                        if let directories = selectedTarget?.recentDirectories, !directories.isEmpty {
                            AgentCenterV2FlowLayout(spacing: 7) {
                                ForEach(directories, id: \.self) { directory in
                                    choice(directory, mono: true, selected: model.launchDraft.directory == directory) { model.launchDraft.directory = directory }
                                }
                            }
                        } else {
                            Text("No validated remote location is available for this session.")
                                .font(Typography.ui(size: 10.5))
                                .foregroundStyle(T.fgDim)
                        }
                    }
                    field("Placement") {
                        Picker("Placement", selection: $model.launchDraft.placement) {
                            Text("New Window").tag(AgentCenterV2PresentationModel.LaunchDraft.Placement.newWindow)
                            Text("Split a Pane").tag(AgentCenterV2PresentationModel.LaunchDraft.Placement.split)
                        }
                        .pickerStyle(.segmented)
                        if model.launchDraft.placement == .split {
                            Picker("Window", selection: $model.launchDraft.windowID) {
                                ForEach(selectedTarget?.windows ?? []) { window in
                                    Text("Window \(window.id) · \(window.title)").tag(Optional(window.id))
                                }
                            }
                            .padding(.top, 10)
                            Picker("Pane", selection: $model.launchDraft.paneID) {
                                Text("New Pane").tag(Optional<String>.none)
                                ForEach(selectedTarget?.windows.first(where: { $0.id == model.launchDraft.windowID })?.paneIDs ?? [], id: \.self) { paneID in
                                    Text("Pane \(paneID)").tag(Optional(paneID))
                                }
                            }
                            .padding(.top, 8)
                            Picker("Shape", selection: $model.launchDraft.axis) {
                                Text("Split Right").tag(AgentSplitAxis.right)
                                Text("Split Down").tag(AgentSplitAxis.down)
                            }
                            .pickerStyle(.segmented)
                            .padding(.top, 8)
                        }
                    }
                    field("Isolation") {
                        Picker("Isolation", selection: $model.launchDraft.isolation) {
                            Text("Current Branch").tag(AgentCenterV2PresentationModel.LaunchDraft.Isolation.currentWorktree)
                            Text("New Worktree + Branch").tag(AgentCenterV2PresentationModel.LaunchDraft.Isolation.newWorktree)
                        }
                        .pickerStyle(.segmented)
                        if model.launchDraft.isolation == .newWorktree {
                            TextField("Branch name", text: $model.launchDraft.branch)
                                .fieldStyle(T)
                                .padding(.top, 8)
                        }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Summary")
                            .font(Typography.kicker)
                            .foregroundStyle(T.fgDim)
                        Text(summary)
                            .font(Typography.ui(size: 10.5))
                            .foregroundStyle(T.fgMuted)
                    }
                    .padding(.top, 13)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
                .preventHiddenStatusBarScrollToTop()
            }
            .navigationTitle(isFork ? "Fork Thread" : "New Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isFork ? "Fork" : "Launch") {
                        model.submitLaunch()
                        dismiss()
                    }
                    .modifier(NativeButtonStyle(prominent: true))
                    .disabled(!canLaunch)
                    .accessibilityIdentifier("agent-center-v2-submit-launch")
                }
            }
        }
        .laptopSheetDetents(isCompact ? [.medium, .large] : [.large])
        .presentationDragIndicator(.visible)
    }

    private var isFork: Bool { if case .fork = mode { true } else { false } }
    private var canLaunch: Bool {
        !model.launchDraft.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && model.launchDraft.targetID != nil
            && model.launchDraft.providerID.map { availableProviders.contains($0) } == true
            && AgentRemotePath(model.launchDraft.directory) != nil
            && (model.launchDraft.isolation == .currentWorktree || !model.launchDraft.branch.isEmpty)
    }
    private var summary: String {
        let kind = isFork ? "Fork" : "Launch"
        let provider = model.launchDraft.providerID?.rawValue ?? "agent"
        let target = selectedTarget?.title ?? "connected host"
        let place = model.launchDraft.placement == .newWindow ? "a new tmux window" : "a tmux split"
        let isolation = model.launchDraft.isolation == .currentWorktree ? "the current worktree" : "a new worktree"
        return "\(kind) \(provider) on \(target) in \(place), using \(isolation)."
    }

    @ViewBuilder
    private func field<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(Typography.kicker).foregroundStyle(T.fgDim)
            content()
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(T.border).frame(height: 1) }
    }

    private func choice(_ title: String, detail: String? = nil, mono: Bool = false, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(mono ? Typography.code(size: 10.5) : Typography.ui(size: 10.5)).lineLimit(1)
                if let detail { Text(detail).foregroundStyle(selected ? T.accent : T.fgFaint).lineLimit(1) }
            }
            .font(Typography.ui(size: 10.5))
            .foregroundStyle(selected ? T.fg : T.fgMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: isCompact ? 44 : nil)
            .background(selected ? T.accentSoft : T.inputBgSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(selected ? T.accent.opacity(0.35) : T.border, lineWidth: 1))
        }
    }
}

private extension View {
    func fieldStyle(_ tokens: DesignTokens) -> some View {
        font(Typography.ui(size: 11))
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(tokens.inputBgSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(tokens.border, lineWidth: 1))
    }
}

/// FilesPanelView's touch-down → preview → dismissal-linger pattern, scoped to
/// the composer. Menu items are UIKit objects; their onAppear is not a signal.
@MainActor @Observable
final class AgentChromeMenuBackstop {
    private(set) var isOn = false
    private var touchActive = false
    private var previews = 0
    private var releaseTask: Task<Void, Never>?
    private var failsafeTask: Task<Void, Never>?

    func touchChanged(_ active: Bool) {
        guard active != touchActive else { return }
        touchActive = active
        failsafeTask?.cancel()
        if active {
            releaseTask?.cancel()
            isOn = true
            failsafeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self, self.previews == 0 else { return }
                self.touchActive = false
                self.release(after: 0)
            }
        } else if previews == 0 { release(after: 800_000_000) }
    }

    func menuPresenceChanged(_ present: Bool) {
        previews = max(0, previews + (present ? 1 : -1))
        if previews > 0 {
            releaseTask?.cancel()
            isOn = true
        } else {
            touchActive = false
            release(after: 900_000_000)
        }
    }

    private func release(after delay: UInt64) {
        releaseTask?.cancel()
        releaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, !self.touchActive, self.previews == 0 else { return }
            self.isOn = false
        }
    }

    func cancel() {
        releaseTask?.cancel()
        failsafeTask?.cancel()
        previews = 0
        touchActive = false
        isOn = false
    }
}
