@testable import Citadel
import NIOCore
import NIOEmbedded
import NIOSSH
import XCTest

final class SSHAgentReplyWriterTests: XCTestCase {
    private func activeChannel() throws -> EmbeddedChannel {
        let channel = EmbeddedChannel()
        try channel.connect(to: .init(unixDomainSocketPath: "/agent-reply-test")).wait()
        return channel
    }
    func testNeverWritableHoldsSingleReplyUntilDeadline() throws {
        let channel = try activeChannel()
        defer { _ = try? channel.finish() }
        channel.isWritable = false
        var aborted = 0
        let writer = SSHAgentReplyWriter(channel: channel) { channel in aborted += 1; channel.close(promise: nil) }
        let frame = ByteBuffer(repeating: 3, count: SSHAgentReplyWriter.maximumFrameBytes)
        var completed = false
        let first = writer.write(frame, permitted: { true })
        first.whenComplete { _ in completed = true }
        XCTAssertTrue(writer.isPending)
        XCTAssertFalse(completed)
        XCTAssertNil(try channel.readOutbound(as: SSHChannelData.self))
        XCTAssertThrowsError(try writer.write(frame, permitted: { true }).wait())
        channel.embeddedEventLoop.advanceTime(by: .seconds(5))
        XCTAssertThrowsError(try first.wait())
        XCTAssertFalse(writer.isPending)
        XCTAssertFalse(channel.isActive)
        XCTAssertEqual(aborted, 1)
        channel.isWritable = true
        writer.resume()
        XCTAssertNil(try channel.readOutbound(as: SSHChannelData.self))
    }
    func testFailedWriteClosesEvenIfChannelRemainsActive() throws {
        let channel = try activeChannel()
        defer { _ = try? channel.finish() }
        let sink = UndeliveredAgentWrite()
        try channel.pipeline.addHandler(sink).wait()
        var aborted = false
        let writer = SSHAgentReplyWriter(channel: channel) { channel in aborted = true; channel.close(promise: nil) }
        let future = writer.write(ByteBuffer(bytes: [0,0,0,1,5]), permitted: { true })
        sink.promise?.fail(ChannelError.operationUnsupported)
        XCTAssertThrowsError(try future.wait())
        XCTAssertTrue(aborted)
        XCTAssertFalse(channel.isActive)
    }

    func testWindowOpeningDrainsBeforeCompletion() throws {
        let channel = try activeChannel()
        defer { _ = try? channel.finish() }
        channel.isWritable = false
        let writer = SSHAgentReplyWriter(channel: channel)
        let future = writer.write(ByteBuffer(bytes: [0,0,0,1,5]), permitted: { true })
        XCTAssertTrue(writer.isPending)
        channel.isWritable = true
        writer.resume()
        try future.wait()
        XCTAssertFalse(writer.isPending)
        XCTAssertNotNil(try channel.readOutbound(as: SSHChannelData.self))
    }
    func testCancellationOfSubmittedWriteAbortsWithoutWaitingForIt() throws {
        let channel = try activeChannel()
        defer { _ = try? channel.finish() }
        let sink = UndeliveredAgentWrite()
        try channel.pipeline.addHandler(sink).wait()
        var allowed = true
        var aborted = false
        let writer = SSHAgentReplyWriter(channel: channel) { channel in aborted = true; channel.close(promise: nil) }
        let future = writer.write(ByteBuffer(bytes: [14,1,2,3]), permitted: { allowed })
        XCTAssertTrue(writer.isPending)
        XCTAssertEqual(sink.count, 1)
        allowed = false
        writer.abort()
        XCTAssertTrue(aborted)
        XCTAssertFalse(channel.isActive)
        XCTAssertThrowsError(try future.wait())
        sink.promise?.succeed(())
        channel.embeddedEventLoop.run()
        XCTAssertFalse(writer.isPending)
        XCTAssertNil(try channel.readOutbound(as: SSHChannelData.self))
    }
}

private final class UndeliveredAgentWrite: ChannelOutboundHandler {
    typealias OutboundIn = SSHChannelData
    var count = 0
    var promise: EventLoopPromise<Void>?
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        count += 1
        self.promise = promise
    }
}
