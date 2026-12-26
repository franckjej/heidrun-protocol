#if canImport(Network)
import Foundation
import Testing
@testable import HeidrunCore

@Suite("Download request fields")
struct DownloadRequestFieldsTests {
    private func fields(offset: UInt64, largeFiles: Bool) throws -> [PacketField] {
        try HotlineNetworkClient.downloadRequestFields(
            path: RemotePath(components: ["Movies"]),
            name: "big.bin",
            dataForkOffset: offset,
            resourceForkOffset: 0,
            largeFiles: largeFiles,
            encoding: .macOSRoman
        )
    }

    private func legacyOffset(_ fields: [PacketField]) -> UInt32? {
        fields.first(.fileResumeInfo).flatMap { ResumeInfoCodec.decode($0.data)?.dataForkOffset }
    }

    @Test("a fresh download carries no resume fields")
    func fresh() throws {
        let request = try fields(offset: 0, largeFiles: true)
        #expect(request.first(.fileResumeInfo) == nil)
        #expect(request.first(.offset64) == nil)
    }

    @Test("offsets up to 32 bits use the legacy blob only", arguments: [1, UInt64(UInt32.max)])
    func legacyRange(offset: UInt64) throws {
        let request = try fields(offset: offset, largeFiles: true)
        #expect(legacyOffset(request).map(UInt64.init) == offset)
        #expect(request.first(.offset64) == nil)
    }

    @Test("an offset over 4 GiB rides offset64, with the legacy blob clamped")
    func beyondLegacyRange() throws {
        let offset: UInt64 = 0x1_0001_0000
        let request = try fields(offset: offset, largeFiles: true)
        #expect(request.uint64(.offset64) == offset)
        #expect(legacyOffset(request) == .max)
    }

    @Test("an offset over 4 GiB is refused when the server has no large files")
    func refusedWithoutLargeFiles() {
        #expect(throws: HotlineError.self) {
            try fields(offset: 0x1_0000_0000, largeFiles: false)
        }
    }
}
#endif
