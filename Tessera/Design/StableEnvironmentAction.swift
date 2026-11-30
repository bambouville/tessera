import SwiftUI

/// Caches an environment action while forwarding calls to the latest handler.
/// Fresh closures in the environment make SwiftUI re-resolve every reader below
/// the injection, including transcript Text. Keep this box in @State and refresh
/// its plain, unobserved handler during body evaluation; refreshing must not
/// invalidate the view. The action itself is constructed only once. Capture
/// dependencies explicitly so the stored handler does not retain its own box.
@MainActor
final class StableEnvironmentAction<Input, Output, Action> {
    typealias Handler = @MainActor (Input) -> Output

    private var handler: Handler
    private let fallback: Handler
    private let makeAction: (@escaping Handler) -> Action

    init(defaultHandler: @escaping Handler, makeAction: @escaping (@escaping Handler) -> Action) {
        handler = defaultHandler
        fallback = defaultHandler
        self.makeAction = makeAction
    }

    private(set) lazy var action: Action = makeAction { [weak self, fallback] input in
        guard let self else { return fallback(input) }
        return self.handler(input)
    }

    func update(_ handler: @escaping Handler) -> Action {
        self.handler = handler
        return action
    }
}

typealias StableOpenURLAction = StableEnvironmentAction<URL, OpenURLAction.Result, OpenURLAction>
typealias StableOpenArtifactAction = StableEnvironmentAction<ArtifactOpenRequest, Void, OpenArtifactAction>

extension StableEnvironmentAction where Input == URL, Output == OpenURLAction.Result, Action == OpenURLAction {
    convenience init() {
        self.init(defaultHandler: { _ in .discarded }, makeAction: { OpenURLAction(handler: $0) })
    }
}

extension StableEnvironmentAction where Input == ArtifactOpenRequest, Output == Void, Action == OpenArtifactAction {
    convenience init() {
        self.init(defaultHandler: { _ in }, makeAction: { OpenArtifactAction(handler: $0) })
    }
}
