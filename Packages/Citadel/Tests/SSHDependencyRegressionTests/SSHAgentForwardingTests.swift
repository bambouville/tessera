@testable import Citadel
import NIOCore
import NIOEmbedded
import NIOSSH
import XCTest

final class SSHAgentForwardingTests: XCTestCase {
    func testUnsolicitedAndPendingOpensAreRejected() throws {
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish() }
        var initialized = 0
        let forwarding = SSHAgentForwarding(maximumChannels: 4) { channel in
            initialized += 1
            return channel.eventLoop.makeSucceededVoidFuture()
        }
        XCTAssertThrowsError(try forwarding.open(channel).wait())
        XCTAssertEqual(initialized, 0)
        let inbound = SSHClientInboundChannelHandler()
        XCTAssertThrowsError(try inbound.handleChannel(channel: channel, channelType: .authAgent).wait())
        inbound.installAgentForwarding(forwarding)
        XCTAssertThrowsError(try inbound.handleChannel(channel: channel, channelType: .authAgent).wait())
    }

    func testOnlySuccessAuthorizesOpensAndFailureCannotAuthorize() throws {
        for accepted in [true, false] {
            let channel = EmbeddedChannel()
            let child = EmbeddedChannel()
            defer { _ = try? channel.finish(); _ = try? child.finish() }
            let forwarding = SSHAgentForwarding(maximumChannels: 4) { $0.eventLoop.makeSucceededVoidFuture() }
            let reply = channel.eventLoop.makePromise(of: Bool.self)
            try channel.pipeline.addHandler(SSHAgentRequestHandler(forwarding: forwarding, reply: reply)).wait()
            let event: Any = accepted ? ChannelSuccessEvent() : ChannelFailureEvent()
            channel.pipeline.fireUserInboundEventTriggered(event)
            XCTAssertEqual(try reply.futureResult.wait(), accepted)
            XCTAssertEqual(forwarding.isAccepted, accepted)
            if accepted { XCTAssertNoThrow(try forwarding.open(child).wait()) }
            else { XCTAssertThrowsError(try forwarding.open(child).wait()) }
            forwarding.retire()
            child.embeddedEventLoop.run()
        }
    }

    func testChannelCapReleaseAndRetirement() throws {
        let loop = EmbeddedEventLoop()
        let channels = (0..<5).map { _ in EmbeddedChannel(loop: loop) }
        defer { for channel in channels { _ = try? channel.finish() } }
        let forwarding = SSHAgentForwarding(maximumChannels: 4) { $0.eventLoop.makeSucceededVoidFuture() }
        forwarding.accepted()
        for channel in channels.prefix(4) { XCTAssertNoThrow(try forwarding.open(channel).wait()) }
        XCTAssertThrowsError(try forwarding.open(channels[4]).wait())
        try channels[0].close().wait()
        loop.run()
        XCTAssertNoThrow(try forwarding.open(channels[4]).wait())
        forwarding.retire()
        loop.run()
        XCTAssertThrowsError(try forwarding.open(channels[0]).wait())
        forwarding.accepted()
        XCTAssertThrowsError(try forwarding.open(channels[0]).wait())
    }

    func testDeviceWideCapSurvivesASecondConnectionAndReleasesOnClose() throws {
        let loop = EmbeddedEventLoop()
        let channels = (0..<5).map { _ in EmbeddedChannel(loop: loop) }
        defer { channels.forEach { _ = try? $0.finish() }; loop.run() }
        let first = SSHAgentForwarding(maximumChannels: 4) { $0.eventLoop.makeSucceededVoidFuture() }
        let second = SSHAgentForwarding(maximumChannels: 4) { $0.eventLoop.makeSucceededVoidFuture() }
        first.accepted(); second.accepted()
        for channel in channels.prefix(4) { try first.open(channel).wait() }
        XCTAssertThrowsError(try second.open(channels[4]).wait())
        try channels[0].close().wait()
        loop.run()
        try second.open(channels[4]).wait()
        first.retire(); second.retire()
        loop.run()
    }

    func testNewShellRetiresPreviousCapability() throws {
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish() }
        let inbound = SSHClientInboundChannelHandler()
        let first = SSHAgentForwarding(maximumChannels: 4) { $0.eventLoop.makeSucceededVoidFuture() }
        first.accepted()
        inbound.installAgentForwarding(first)
        let next = SSHAgentForwarding(maximumChannels: 4) { $0.eventLoop.makeSucceededVoidFuture() }
        inbound.installAgentForwarding(next)
        XCTAssertThrowsError(try first.open(channel).wait())
        XCTAssertThrowsError(try inbound.handleChannel(channel: channel, channelType: .authAgent).wait())
    }

    func testTimeoutRetiresAndLateReplyCannotAuthorize() throws {
        let loop = EmbeddedEventLoop()
        let channel = EmbeddedChannel(loop: loop)
        defer { _ = try? channel.finish() }
        let forwarding = SSHAgentForwarding(maximumChannels: 4) { $0.eventLoop.makeSucceededVoidFuture() }
        let reply = loop.makePromise(of: Bool.self)
        try channel.pipeline.addHandler(SSHAgentRequestHandler(forwarding: forwarding, reply: reply)).wait()
        loop.advanceTime(by: .seconds(15))
        XCTAssertThrowsError(try reply.futureResult.wait())
        channel.pipeline.fireUserInboundEventTriggered(ChannelSuccessEvent())
        XCTAssertThrowsError(try forwarding.open(channel).wait())
    }
}
