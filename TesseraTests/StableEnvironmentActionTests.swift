import XCTest
import SwiftUI
import UIKit
import TesseraCore
@testable import Tessera

@MainActor
final class StableEnvironmentActionTests: XCTestCase {
    func testActionKeepsItsIdentityAndIsConstructedOnlyOnceAcrossRefreshes() {
        var constructions = 0
        let box = StableEnvironmentAction<Int, String, ReferenceAction>(defaultHandler: { _ in "default" }) { handler in
            constructions += 1
            return ReferenceAction(handler: handler)
        }
        let original = box.action
        XCTAssertEqual(original.handler(1), "default")
        let first = box.update { "first:\($0)" }
        let second = box.update { "second:\($0)" }
        XCTAssertTrue(original === first)
        XCTAssertTrue(original === second)
        XCTAssertEqual(constructions, 1)
        XCTAssertEqual(original.handler(7), "second:7")
    }

    func testSavedOpenURLActionCallsLatestHandlerAndReturnsLatestResult() throws {
        let box = StableOpenURLAction()
        let url = try XCTUnwrap(URL(string: "https://example.invalid/latest"))
        var calls: [String] = []
        var accepted: Bool?
        let saved = box.update { url in
            calls.append("old:\(url.path)")
            return .handled
        }
        saved(url) { accepted = $0 }
        XCTAssertEqual(accepted, true)
        _ = box.update { url in
            calls.append("new:\(url.path)")
            return .discarded
        }
        saved(url) { accepted = $0 }
        XCTAssertEqual(accepted, false)
        XCTAssertEqual(calls, ["old:/latest", "new:/latest"])
    }

    func testSavedArtifactActionUsesLatestPlainValuesAndBinding() {
        let box = StableOpenArtifactAction()
        let oldHost = UUID()
        let newHost = UUID()
        let request = ArtifactOpenRequest(hostID: newHost, target: .file(path: "/tmp/example"), origin: .agentEdit)
        var oldSelection = "old"
        var newSelection = "new"
        let oldBinding = Binding(get: { oldSelection }, set: { oldSelection = $0 })
        let newBinding = Binding(get: { newSelection }, set: { newSelection = $0 })
        var opened: [(UUID, ArtifactOpenRequest)] = []
        let saved = box.update { [host = oldHost, selection = oldBinding] request in
            selection.wrappedValue = "opened"
            opened.append((host, request))
        }
        _ = box.update { [host = newHost, selection = newBinding] request in
            selection.wrappedValue = "opened"
            opened.append((host, request))
        }
        saved(request)
        XCTAssertEqual(oldSelection, "old")
        XCTAssertEqual(newSelection, "opened")
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(opened.first?.0, newHost)
        XCTAssertEqual(opened.first?.1, request)
    }

    /// Exercise the real scope with a persistent SwiftUI identity and a new
    /// inherited opener. Even a child that kept the old action calls the new one.
    func testThreadArtifactScopeRefreshesItsInheritedOpener() throws {
        let oldThread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "old"))
        let newThread = try XCTUnwrap(AgentThreadID(hostID: UUID(), providerID: .claude, providerSessionID: "new"))
        let probe = ArtifactProbe()
        var calls: [String] = []
        let controller = UIHostingController(rootView: ScopeHost(threadID: oldThread, revision: 0, probe: probe) { _ in calls.append("old") })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 700, height: 500)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        settle(controller)
        let saved = try XCTUnwrap(probe.actions.first)
        probe.actions.removeAll()
        controller.rootView = ScopeHost(threadID: newThread, revision: 1, probe: probe) { _ in calls.append("new") }
        settle(controller)
        XCTAssertFalse(probe.actions.isEmpty, "the updated scope rendered its probe")
        let request = ArtifactOpenRequest(hostID: newThread.hostID, target: .file(path: "/tmp/example"), origin: .agentEdit)
        saved(request)
        XCTAssertEqual(calls, ["new"])
    }

    private func settle(_ controller: UIViewController) {
        for _ in 0..<8 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }
    }

    private final class ReferenceAction {
        let handler: @MainActor (Int) -> String
        init(handler: @escaping @MainActor (Int) -> String) { self.handler = handler }
    }

    private final class ArtifactProbe {
        var actions: [OpenArtifactAction] = []
    }

    private struct ScopeHost: View {
        let threadID: AgentThreadID
        let revision: Int
        let probe: ArtifactProbe
        let receive: @MainActor (ArtifactOpenRequest) -> Void
        @State private var selection = DuoContextSelection.automatic

        var body: some View {
            AgentThreadArtifactScope(threadID: threadID, selection: $selection) {
                ProbeView(revision: revision, probe: probe)
            }
            .environment(\.openArtifact, OpenArtifactAction(handler: receive))
        }
    }

    private struct ProbeView: View {
        let revision: Int
        let probe: ArtifactProbe
        @Environment(\.openArtifact) private var action

        var body: some View {
            let _ = action.map { probe.actions.append($0) }
            Color.clear.accessibilityIdentifier("stable-action-\(revision)")
        }
    }
}
