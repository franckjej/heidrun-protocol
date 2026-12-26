import Foundation
import Testing
@testable import HeidrunCore

/// Joining a private chat: classic servers answer with the members and
/// topic, heidrun-server pushes the members instead.
@Suite("Private chat join")
struct PrivateChatJoinTests {
    private static let chat = ChatID(rawValue: 0x0102_0304)
    private static let alice = User(socket: 7, icon: 128, nickname: "Alice")
    private static let bob = User(socket: 8, icon: 129, nickname: "Bob")

    /// Hands queued packets to the engine's read loop.
    private actor ScriptedTransport: HotlineTransport {
        private var buffer = Data()
        private var waiting: (count: Int, continuation: CheckedContinuation<Data, Error>)?

        func enqueue(_ packet: Data) {
            buffer.append(packet)
            guard let (count, continuation) = waiting, buffer.count >= count else { return }
            waiting = nil
            continuation.resume(returning: take(count))
        }

        func send(_ data: Data) async throws {}

        func receiveExactly(_ count: Int) async throws -> Data {
            if buffer.count >= count { return take(count) }
            return try await withCheckedThrowingContinuation { waiting = (count, $0) }
        }

        func close() async {
            waiting?.continuation.resume(throwing: HotlineError.notConnected)
            waiting = nil
        }

        private func take(_ count: Int) -> Data {
            defer { buffer = Data(buffer.dropFirst(count)) }
            return Data(buffer.prefix(count))
        }
    }

    /// Sends a join (task number 1), feeds `packets`, and returns the
    /// events up to a closing broadcast.
    private func events(afterJoinReceiving packets: [Data]) async throws -> [HotlineEvent] {
        let transport = ScriptedTransport()
        let engine = HotlineProtocolEngine(transport: transport, stringEncoding: .macOSRoman, packetObserver: nil)
        let stream = engine.events
        await engine.start()
        try await engine.send(
            transactionID: 115,
            fields: [PacketField(key: .chatReference, data: Self.chat.data)],
            expectsReply: false
        )
        let marker = PacketCodec.encode(classID: 0, transactionID: 355, taskNumber: 0, fields: [])
        for packet in packets + [marker] { await transport.enqueue(packet) }
        var received: [HotlineEvent] = []
        for await event in stream {
            if case .broadcastReceived = event { break }
            received.append(event)
        }
        await engine.disconnect()
        return received
    }

    private var chatField: PacketField { PacketField(key: .chatReference, data: Self.chat.data) }

    @Test("the answer's members and topic arrive as events")
    func answerWithMembers() async throws {
        let answer = PacketCodec.encode(classID: 1, transactionID: 0, taskNumber: 1, fields: [
            .string(.chatSubject, "Plans", encoding: .macOSRoman),
            UserListEntryCodec.encode(Self.alice, encoding: .macOSRoman),
            UserListEntryCodec.encode(Self.bob, encoding: .macOSRoman)
        ])
        let received = try await events(afterJoinReceiving: [answer])
        #expect(received == [
            .privateChatJoined(chat: Self.chat, user: Self.alice),
            .privateChatJoined(chat: Self.chat, user: Self.bob),
            .privateChatSubjectChanged(chat: Self.chat, subject: "Plans")
        ])
    }

    @Test("a refused join is reported with the server's message")
    func refused() async throws {
        let answer = PacketCodec.encode(classID: 1, transactionID: 0, taskNumber: 1, errorID: 1, fields: [
            .string(.errorMessage, "No such chat", encoding: .macOSRoman)
        ])
        let received = try await events(afterJoinReceiving: [answer])
        #expect(received == [.privateChatJoinRefused(chat: Self.chat, message: "No such chat")])
    }

    @Test("a push that happens to carry the join's task number stays a push")
    func pushWithSameTaskNumber() async throws {
        let push = PacketCodec.encode(classID: 0, transactionID: 302, taskNumber: 1, fields: [.uint16(.socket, 9)])
        let received = try await events(afterJoinReceiving: [push])
        #expect(received == [.userLeft(socket: 9)])
    }

    @Test("a new member is read from one packed field or from separate ones")
    func joinedPushFormats() async throws {
        let packed = PacketCodec.encode(classID: 0, transactionID: 117, taskNumber: 0, fields: [
            chatField, UserListEntryCodec.encode(Self.alice, encoding: .macOSRoman)
        ])
        let separate = PacketCodec.encode(classID: 0, transactionID: 117, taskNumber: 0, fields: [
            chatField, .uint16(.socket, 8), .uint16(.icon, 129), .uint16(.status, 0),
            .string(.nickname, "Bob", encoding: .macOSRoman)
        ])
        let received = try await events(afterJoinReceiving: [packed, separate])
        #expect(received == [
            .privateChatJoined(chat: Self.chat, user: Self.alice),
            .privateChatJoined(chat: Self.chat, user: Self.bob)
        ])
    }
}
