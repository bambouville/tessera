import Foundation
import Network
import NIOCore
import NIOPosix
import TesseraArtifactsCore
import WebKit
import XCTest
@testable import Tessera

@MainActor
final class ArtifactThroughHostProxyTests: XCTestCase {
    private func tab(_ id: String = "a", url: String = "http://nas.home.arpa:8080/") -> ArtifactTab {
        ArtifactTab(id: id, hostID: "host", hostLabel: "build", target: .web(url: url, throughHost: true),
                    title: "nas", openedAt: 1, viewedAt: 1)
    }

    func testPersistentStoreIsStablePerHostAndIsolatedFromPublicAndArtifacts() {
        let first = ArtifactThroughHostProxy.dataStoreID(hostID: "host-a")
        XCTAssertEqual(first, ArtifactThroughHostProxy.dataStoreID(hostID: "host-a"))
        XCTAssertNotEqual(first, ArtifactThroughHostProxy.dataStoreID(hostID: "host-b"))
        XCTAssertNotEqual(first, ArtifactWebViewModel.externalDataStoreID)
        let proxy = ArtifactThroughHostProxy(hostID: "host-a") { _ in throw CancellationError() }
        XCTAssertEqual(proxy.websiteDataStore.identifier, first)
        XCTAssertTrue(proxy.websiteDataStore.isPersistent)
        XCTAssertFalse(ArtifactWebViewModel.websiteDataStore(isExternal: false).isPersistent)
    }

    func testThroughHostViewUsesHostStoreAndHasNoArtifactScripts() {
        let proxy = ArtifactThroughHostProxy(hostID: "host") { _ in throw CancellationError() }
        let model = ArtifactWebViewModel(url: URL(string: "http://nas.home.arpa:8080/")!, throughHostProxy: proxy)
        let view = model.makeWebView(openExternalURL: { _ in })
        defer { model.discard() }
        XCTAssertEqual(view.configuration.websiteDataStore.identifier, proxy.websiteDataStore.identifier)
        XCTAssertTrue(view.configuration.userContentController.userScripts.isEmpty)
        XCTAssertNil(view.url, "an unstarted proxy must never permit a device-direct load")
        XCTAssertNotNil(model.failure)
        XCTAssertEqual(model.displayURL, "http://nas.home.arpa:8080/")
        model.load(URL(string: "http://nas.home.arpa:8080/another")!)
        model.reload()
        XCTAssertNil(view.url)
        XCTAssertEqual(model.displayURL, "http://nas.home.arpa:8080/another")
    }

    func testReadyThroughHostViewLoadsOnlyWithConfiguredProxy() async throws {
        let proxy = ArtifactThroughHostProxy(hostID: "ready-\(UUID())") { _ in throw CancellationError() }
        proxy.setAllowed([.init(host: "nas.home.arpa", port: 8080)])
        try await proxy.start()
        defer { proxy.stop() }
        let model = ArtifactWebViewModel(url: URL(string: "http://nas.home.arpa:8080/")!, throughHostProxy: proxy)
        let view = model.makeWebView(openExternalURL: { _ in })
        defer { model.discard() }
        XCTAssertEqual(view.configuration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(view.configuration.websiteDataStore.proxyConfigurations[0].allowFailover)
        XCTAssertTrue(proxy.isRunning)
        XCTAssertNil(model.failure)
    }

    func testStopCancelsSSHOpenThatNeverConfirms() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let confirmation = loop.makePromise(of: Int.self)
        let opened = expectation(description: "child initialized without confirmation")
        let closed = expectation(description: "pending child closed on stop")
        let cancelled = expectation(description: "open waiter resumed without confirmation")
        let proxy = ArtifactThroughHostProxy(hostID: "pending-\(UUID())") { _ in
            do {
                _ = try await awaitCancellableDirectTCPIPOpen({ retainChild in
                    retainChild(1) // fake SSH child, before channel-open-confirmation
                    opened.fulfill()
                    return confirmation.futureResult
                }, close: { _ in closed.fulfill() })
                XCTFail("withheld open completed")
            } catch is CancellationError {
                cancelled.fulfill()
            }
            throw CancellationError()
        }
        proxy.setAllowed([.init(host: "nas.home.arpa", port: 8080)])
        try await proxy.start()
        defer { proxy.stop(); confirmation.fail(CancellationError()) }
        let client = try await connect(proxy, destination: .init(host: "nas.home.arpa", port: 8080), awaitsReply: false)
        defer { client.cancel() }
        await fulfillment(of: [opened], timeout: 5)
        proxy.stop() // same stop boundary used by last-close/background/detach
        await fulfillment(of: [closed, cancelled], timeout: 5)
        XCTAssertEqual(proxy.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(proxy.websiteDataStore.proxyConfigurations[0].allowFailover)
    }

    func testCancelledOpenClosesLateInitializerAndLateSuccess() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let confirmation = loop.makePromise(of: Int.self)
        let began = expectation(description: "open began")
        let ended = expectation(description: "cancel ended waiter")
        let lateChildClosed = expectation(description: "late initialized child closed")
        let lateSuccessClosed = expectation(description: "late success closed")
        let fake = ArtifactPendingOpenFake()
        let task = Task {
            do {
                _ = try await awaitCancellableDirectTCPIPOpen({ retainChild in
                    fake.setInitializer(retainChild)
                    began.fulfill()
                    return confirmation.futureResult
                }, close: { value in
                    if value == 1 { lateChildClosed.fulfill() }
                    if value == 2 { lateSuccessClosed.fulfill() }
                })
                XCTFail("cancelled open succeeded")
            } catch is CancellationError { ended.fulfill() }
            catch { XCTFail("unexpected error: \(error)") }
        }
        defer { task.cancel() }
        await fulfillment(of: [began], timeout: 5)
        task.cancel()
        await fulfillment(of: [ended], timeout: 5)
        fake.initialize(1)
        confirmation.succeed(2)
        await fulfillment(of: [lateChildClosed, lateSuccessClosed], timeout: 5)
    }

    func testFirstTabStartsAndLastTabClosesOneProxyPerHost() async throws {
        var created = 0
        let pages = ArtifactPageForwarder { source in
            created += 1
            return ArtifactThroughHostProxy(hostID: source.hostID) { _ in throw CancellationError() }
        }
        let source = ArtifactSSHSource(sessionID: UUID(), hostID: "host", manager: PortForwarderManager())
        pages.harnessAddSource(source)
        try await pages.open(tab(), rules: [], sources: [source])
        let proxy = try XCTUnwrap(pages.proxy(for: tab()))
        defer { pages.stopThroughHost() }
        XCTAssertTrue(proxy.isRunning)
        XCTAssertTrue(source.manager.hasLiveForwards, "the Files carrier must stay leased")
        XCTAssertGreaterThan(proxy.port, 0)
        XCTAssertEqual(proxy.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(proxy.websiteDataStore.proxyConfigurations[0].allowFailover)
        try await pages.open(tab("b", url: "http://other.internal/"), rules: [], sources: [source])
        XCTAssertTrue(pages.proxy(for: tab("b", url: "http://other.internal/")) === proxy)
        XCTAssertEqual(created, 1)
        pages.close("a")
        XCTAssertTrue(proxy.isRunning)
        pages.close("b")
        XCTAssertFalse(proxy.isRunning)
        XCTAssertFalse(source.manager.hasLiveForwards)
        XCTAssertEqual(proxy.port, 0)
        // Keep the dead proxy installed until the view is evicted, so closing
        // or disconnecting cannot accidentally send this page device-direct.
        XCTAssertEqual(proxy.websiteDataStore.proxyConfigurations.count, 1)
    }

    func testDisconnectAndBackgroundCloseListenerAndRevokeLease() async throws {
        let pages = ArtifactPageForwarder { source in
            ArtifactThroughHostProxy(hostID: source.hostID) { _ in throw CancellationError() }
        }
        let manager = PortForwarderManager()
        let source = ArtifactSSHSource(sessionID: UUID(), hostID: "host", manager: manager)
        pages.harnessAddSource(source)
        try await pages.open(tab(), rules: [], sources: [source])
        let disconnected = try XCTUnwrap(pages.proxy(for: tab()))
        let model = ArtifactWebViewModel(url: URL(string: "http://nas.home.arpa:8080/")!, throughHostProxy: disconnected)
        let retainedView = model.makeWebView(openExternalURL: { _ in })
        defer { model.discard() }
        await manager.detach()
        XCTAssertFalse(disconnected.isRunning)
        XCTAssertTrue(model.throughHostProxy === disconnected)
        XCTAssertEqual(retainedView.configuration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(retainedView.configuration.websiteDataStore.proxyConfigurations[0].allowFailover)
        XCTAssertNil(pages.proxy(for: tab()))
        try await pages.open(tab(), rules: [], sources: [source])
        let backgrounded = try XCTUnwrap(pages.proxy(for: tab()))
        pages.stopThroughHost() // ArtifactsStore.setApplicationForeground(false)
        XCTAssertFalse(backgrounded.isRunning)
        XCTAssertNil(pages.proxy(for: tab()))
        XCTAssertNotEqual(disconnected.credentials, backgrounded.credentials)
    }

    func testReconciliationStopsCarrierAndThroughHostURLNeverRebases() async throws {
        let pages = ArtifactPageForwarder { source in
            ArtifactThroughHostProxy(hostID: source.hostID) { _ in throw CancellationError() }
        }
        let source = ArtifactSSHSource(sessionID: UUID(), hostID: "host", manager: PortForwarderManager())
        pages.harnessAddSource(source)
        try await pages.open(tab(), rules: [], sources: [source])
        guard case let .forwardedPage(url, _, _) = pages.content(for: tab()) else { return XCTFail("no proxy content") }
        XCTAssertEqual(url.absoluteString, "http://nas.home.arpa:8080/")
        XCTAssertNil(ArtifactPageForwarder.url(for: tab(), localPort: 12345))
        let proxy = try XCTUnwrap(pages.proxy(for: tab()))
        pages.reconcile(sources: [])
        XCTAssertFalse(proxy.isRunning)
        XCTAssertNil(pages.content(for: tab()))
    }

    func testCrossOriginFramesCanLoadDirectButMainFrameNeedsDeviceFirstTab() {
        let initial = URL(string: "http://nas.home.arpa:8080/")!
        let destination = URL(string: "https://example.com/login")!
        XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: destination,
            trigger: .other, targetsMainFrame: false, throughHost: true), .allow)
        XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: initial, destination: destination,
            trigger: .other, targetsMainFrame: true, throughHost: true), .openExternal)
        XCTAssertEqual(ArtifactWebNavigationPolicy.decision(initialURL: initial,
            destination: URL(string: "http://nas.home.arpa:8081/")!, trigger: .other,
            targetsMainFrame: true, throughHost: true), .openExternal)
    }

    func testNonallowedSOCKSConnectionUsesDeviceSocketAndRelaysBulkData() async throws {
        let deviceServer = ArtifactEphemeralListener()
        let bound = try await deviceServer.listen(preferredPort: 0)
        let served = expectation(description: "device socket")
        let body = Data(repeating: 90, count: 4 * 1024 * 1024)
        let serverTask = Task { @MainActor in
            do {
                for try await accepted in bound.connections {
                    defer { accepted.connection.cancel() }
                    try await ArtifactProxyIO.ready(accepted.connection)
                    let input = try await ArtifactProxyIO.receive(accepted.connection)
                    XCTAssertEqual(String(decoding: input.data, as: UTF8.self), "device-only")
                    try await ArtifactProxyIO.send(accepted.connection, body)
                    served.fulfill()
                    break
                }
            } catch { XCTFail("device socket: \(error)") }
        }
        defer { deviceServer.stop(); serverTask.cancel() }
        let proxy = ArtifactThroughHostProxy(hostID: "direct-\(UUID())") { _ in
            XCTFail("nonallowed destination reached SSH")
            throw CancellationError()
        }
        proxy.setAllowed([.init(host: "nas.home.arpa", port: 8080)])
        try await proxy.start()
        defer { proxy.stop() }
        let client = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port)!, using: .tcp)
        try await ArtifactProxyIO.ready(client)
        defer { client.cancel() }
        try await ArtifactProxyIO.send(client, Data([5, 1, 2]))
        let greeting = try await read(client, count: 2)
        XCTAssertEqual(greeting, Data([5, 2]))
        let user = Array(proxy.credentials.username.utf8), password = Array(proxy.credentials.password.utf8)
        try await ArtifactProxyIO.send(client, Data([1, UInt8(user.count)] + user + [UInt8(password.count)] + password))
        let authentication = try await read(client, count: 2)
        XCTAssertEqual(authentication, Data([1, 0]))
        try await ArtifactProxyIO.send(client, Data([5, 1, 0, 1, 127, 0, 0, 1, UInt8(bound.port >> 8), UInt8(bound.port & 255)]))
        let connected = try await read(client, count: 10)
        XCTAssertEqual(connected, Data(ArtifactsSOCKS.reply(success: true)))
        try await ArtifactProxyIO.send(client, Data("device-only".utf8))
        let reply = try await read(client, count: body.count)
        XCTAssertEqual(reply, body)
        await fulfillment(of: [served], timeout: 5)
    }

    func testRevokingOnePairClosesItsLiveTunnelWhileOtherPairKeepsProxyRunning() async throws {
        let started = expectation(description: "A channel pumping")
        let closed = expectation(description: "A channel closed")
        let eof = expectation(description: "A client ended")
        var closeCount = 0
        let a = ArtifactsSOCKSEndpoint(host: "nas.home.arpa", port: 8080)
        let b = ArtifactsSOCKSEndpoint(host: "printer.internal", port: 80)
        let proxy = ArtifactThroughHostProxy(hostID: "revoke-\(UUID())") { endpoint in
            XCTAssertEqual(endpoint, a)
            return ArtifactProxyTunnel(run: { local, _ in
                started.fulfill()
                _ = try await ArtifactProxyIO.receive(local)
            }, close: {
                closeCount += 1
                closed.fulfill()
            })
        }
        proxy.setAllowed([a, b])
        try await proxy.start()
        defer { proxy.stop() }
        let client = try await connect(proxy, destination: a)
        defer { client.cancel() }
        await fulfillment(of: [started], timeout: 5)
        let reader = Task { @MainActor in
            do {
                let input = try await ArtifactProxyIO.receive(client)
                XCTAssertTrue(input.complete)
            } catch { } // Reset and FIN both prove the revoked socket ended.
            eof.fulfill()
        }
        defer { reader.cancel() }
        proxy.setAllowed([b])
        await fulfillment(of: [closed, eof], timeout: 5)
        XCTAssertTrue(proxy.isRunning)
        XCTAssertEqual(closeCount, 1)

        let refused = try await connect(proxy, destination: a, awaitsReply: false)
        defer { refused.cancel() }
        let reply = try await read(refused, count: 10)
        XCTAssertEqual(Array(reply.prefix(2)), [5, 2], "the still-live proxy must refuse the revoked pair")
    }

    private func connect(_ proxy: ArtifactThroughHostProxy, destination: ArtifactsSOCKSEndpoint, awaitsReply: Bool = true) async throws -> NWConnection {
        let client = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port)!, using: .tcp)
        do {
            try await ArtifactProxyIO.ready(client)
            try await ArtifactProxyIO.send(client, Data([5, 1, 2]))
            let greeting = try await read(client, count: 2)
            XCTAssertEqual(greeting, Data([5, 2]))
            let user = Array(proxy.credentials.username.utf8), password = Array(proxy.credentials.password.utf8)
            try await ArtifactProxyIO.send(client, Data([1, UInt8(user.count)] + user + [UInt8(password.count)] + password))
            let authentication = try await read(client, count: 2)
            XCTAssertEqual(authentication, Data([1, 0]))
            let host = Array(destination.host.utf8)
            try await ArtifactProxyIO.send(client, Data([5, 1, 0, 3, UInt8(host.count)] + host + [UInt8(destination.port >> 8), UInt8(destination.port & 255)]))
            if awaitsReply {
                let connected = try await read(client, count: 10)
                XCTAssertEqual(connected, Data(ArtifactsSOCKS.reply(success: true)))
            }
            return client
        } catch { client.cancel(); throw error }
    }

    private func read(_ client: NWConnection, count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            let input = try await ArtifactProxyIO.receive(client)
            result.append(input.data)
            if input.complete { break }
        }
        return result
    }

    /// Simulator-testable proof of Apple's authenticated SOCKS integration,
    /// original hostname routing, and byte-preserving fake SSH pump.
    func testWebKitRequestsOriginalHostThroughAuthenticatedSOCKS() async throws {
        let finished = expectation(description: "WebKit HTTP response")
        let deviceResource = expectation(description: "public resource is reached on device")
        let deviceServer = ArtifactEphemeralListener()
        let deviceBound = try await deviceServer.listen(preferredPort: 0)
        let serverTask = Task { @MainActor in
            do {
                for try await accepted in deviceBound.connections {
                    defer { accepted.connection.cancel() }
                    try await ArtifactProxyIO.ready(accepted.connection)
                    var header = Data()
                    while header.range(of: Data("\r\n\r\n".utf8)) == nil {
                        let input = try await ArtifactProxyIO.receive(accepted.connection)
                        header.append(input.data)
                        if input.complete { break }
                    }
                    XCTAssertTrue(String(decoding: header, as: UTF8.self).contains("GET /device-resource "))
                    let body = "<html>device resource</html>"
                    try await ArtifactProxyIO.send(accepted.connection, Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8))
                    try await ArtifactProxyIO.send(accepted.connection, nil, complete: true)
                    deviceResource.fulfill()
                    break
                }
            } catch { XCTFail("device server failed: \(error)") }
        }
        defer { deviceServer.stop(); serverTask.cancel() }
        var destinations: [ArtifactsSOCKSEndpoint] = []
        var requests: [Data] = []
        let proxy = ArtifactThroughHostProxy(hostID: "e2e-\(UUID())") { destination in
            destinations.append(destination)
            return ArtifactProxyTunnel(run: { local, initial in
                var request = initial
                while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                    let next = try await ArtifactProxyIO.receive(local)
                    request.append(next.data)
                    if next.complete { break }
                }
                guard !request.isEmpty else { return } // WebKit may open a speculative connection.
                requests.append(request)
                let body = "<html><title>origin kept</title><link rel='icon' href='data:,'><iframe src='http://127.0.0.1:\(deviceBound.port)/device-resource'></iframe></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                try await ArtifactProxyIO.send(local, Data(response.utf8))
                try await ArtifactProxyIO.send(local, nil, complete: true)
                // Complete the response gracefully; do not cancel the socket
                // immediately after handing FIN to Network.framework.
                while !Task.isCancelled {
                    if try await ArtifactProxyIO.receive(local).complete { return }
                }
            }, close: {})
        }
        proxy.setAllowed([.init(host: "nas.home.arpa", port: 8080)])
        try await proxy.start()
        defer { proxy.stop() }
        let address = URL(string: "http://nas.home.arpa:8080/")!
        let model = ArtifactWebViewModel(url: address, throughHostProxy: proxy)
        let view = model.makeWebView(openExternalURL: { _ in })
        view.frame = .init(x: 0, y: 0, width: 390, height: 600)
        defer { model.discard() }
        var completed = false
        let observation = view.observe(\.isLoading, options: [.new]) { view, _ in
            MainActor.assumeIsolated {
                if !view.isLoading, view.url?.host == "nas.home.arpa", !completed {
                    completed = true
                    finished.fulfill()
                }
            }
        }
        defer { observation.invalidate() }
        // makeWebView already submits the initial URL. Loading it again here
        // cancels/restarts navigation and creates a second CONNECT.
        await fulfillment(of: [finished, deviceResource], timeout: 15)
        view.stopLoading()
        XCTAssertNil(model.failure)
        XCTAssertFalse(destinations.isEmpty)
        XCTAssertTrue(destinations.allSatisfy { $0 == .init(host: "nas.home.arpa", port: 8080) })
        let pageRequests = requests.filter { String(decoding: $0, as: UTF8.self).hasPrefix("GET / HTTP/") }
        XCTAssertEqual(pageRequests.count, 1, "a single navigation must not retry the page request")
        XCTAssertTrue(requests.allSatisfy { String(decoding: $0, as: UTF8.self).lowercased().contains("\r\nhost: nas.home.arpa:8080\r\n") })
        XCTAssertEqual(view.url?.host, "nas.home.arpa")
        XCTAssertEqual(view.title, "origin kept")
    }
}


/// Thread-safe initializer seam: cancellation may arrive before NIO creates
/// its child. The fake deliberately withholds channel-open-confirmation.
private final class ArtifactPendingOpenFake: @unchecked Sendable {
    private let lock = NSLock()
    private var initializer: (@Sendable (Int) -> Void)?
    func setInitializer(_ value: @escaping @Sendable (Int) -> Void) {
        lock.lock(); initializer = value; lock.unlock()
    }
    func initialize(_ value: Int) {
        lock.lock(); let callback = initializer; lock.unlock()
        callback?(value)
    }
}
