import Foundation
import Testing
@testable import HeidrunCore

@Suite("Keep-alive option")
struct KeepaliveOptionTests {
    private func loggedInClient(
        on server: MiniHotlineServer,
        sendsKeepalive: Bool
    ) async throws -> (client: HotlineNetworkClient, connection: ServerConnection) {
        async let accepted = server.acceptHandshake()
        let client = try await HotlineNetworkClient.connect(
            settings: ConnectionSettings(name: "test", address: "127.0.0.1", port: server.port),
            sendsKeepalive: sendsKeepalive
        )
        let connection = try await accepted
        async let served: Void = {
            let packet = try await connection.readPacket()
            try await connection.sendReply(
                transactionID: packet.header.transactionID,
                taskNumber: packet.header.taskNumber
            )
        }()
        try await client.login(name: "guest", password: "", nickname: "Tester", icon: 1)
        try await served
        return (client, connection)
    }

    @Test("login starts the ping only when asked to", arguments: [true, false])
    func pingFollowsOption(sendsKeepalive: Bool) async throws {
        let server = try await MiniHotlineServer.start()
        defer { server.stop() }
        let (client, connection) = try await loggedInClient(on: server, sendsKeepalive: sendsKeepalive)
        #expect(await client.isKeepaliveRunning == sendsKeepalive)
        await client.disconnect()
        connection.close()
    }

    @Test("the server's own ping is answered with keep-alive off")
    func answersServerPing() async throws {
        let server = try await MiniHotlineServer.start()
        defer { server.stop() }
        let (client, connection) = try await loggedInClient(on: server, sendsKeepalive: false)
        try await connection.sendPush(transactionID: 500)
        let reply = try await connection.readPacket()
        #expect(reply.header.classID == 1)
        #expect(reply.header.transactionID == 0)
        await client.disconnect()
        connection.close()
    }
}
