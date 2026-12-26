#if canImport(Network)
import Foundation
import Network

// Hotline file transfers happen on a separate TCP stream the server opens
// on demand; the reply to startDownload/startUpload contains a transferID
// and total size, and the client then dials the server again on the
// transfer port to read/write the actual bytes. The side-channel actor
// (FileTransferActor) plus the framing codecs in this package handle
// that stream end-to-end. The control-channel request/reply pairs below
// produce the TransferHandle that callers hand off to the side-channel.

extension HotlineNetworkClient {

    // MARK: - Transfers

    public func startDownload(
        at path: RemotePath,
        name: String,
        dataForkOffset: UInt32,
        resourceForkOffset: UInt32
    ) async throws -> TransferHandle {
        try await requestDownload(
            at: path,
            name: name,
            dataForkOffset: UInt64(dataForkOffset),
            resourceForkOffset: resourceForkOffset
        )
    }

    public func startDownload(
        at path: RemotePath,
        name: String,
        resumingAt dataForkOffset: UInt64
    ) async throws -> TransferHandle {
        try await requestDownload(at: path, name: name, dataForkOffset: dataForkOffset, resourceForkOffset: 0)
    }

    /// Assemble the TX 202 (downloadFile) request fields. The 74-byte
    /// resume blob (objID 203) goes out only when a fork has an offset,
    /// matching HEClient.m line 1597. A data-fork offset over 32 bits
    /// rides `offset64` beside the clamped blob.
    static func downloadRequestFields(
        path: RemotePath,
        name: String,
        dataForkOffset: UInt64,
        resourceForkOffset: UInt32,
        largeFiles: Bool,
        encoding: String.Encoding
    ) throws -> [PacketField] {
        var fields: [PacketField] = [
            .string(.fileName, name, encoding: encoding),
            .path(.filePath, path, encoding: encoding)
        ]
        let resume = ResumeInfo(
            dataForkOffset: UInt32(clamping: dataForkOffset),
            resourceForkOffset: resourceForkOffset
        )
        guard !resume.isFresh else { return fields }
        fields.append(PacketField(key: .fileResumeInfo, data: ResumeInfoCodec.encode(resume)))
        if dataForkOffset > 0xFFFF_FFFF {
            // The clamped offset alone would resume at the wrong byte.
            guard largeFiles else { throw HotlineError.notImplemented }
            fields.append(.uint64(.offset64, dataForkOffset))
        }
        return fields
    }

    private func requestDownload(
        at path: RemotePath,
        name: String,
        dataForkOffset: UInt64,
        resourceForkOffset: UInt32
    ) async throws -> TransferHandle {
        // Control channel: transID 202 — downloadFile.
        let fields = try Self.downloadRequestFields(
            path: path,
            name: name,
            dataForkOffset: dataForkOffset,
            resourceForkOffset: resourceForkOffset,
            largeFiles: largeFilesEnabled,
            encoding: stringEncoding
        )
        let reply = try await sendExpectingReply(
            transactionID: 202,
            fields: fields
        )
        guard let transferID = reply.uint32(.transferID) else {
            throw HotlineError.malformedReply(reason: "missing transferID")
        }
        // Prefer the 64-bit size when the server sends it; fall back to the
        // legacy 32-bit field otherwise.
        let totalSize = reply.uint64(.xferSize64)
            ?? UInt64(reply.uint32(.transferSize) ?? 0)

        // The side channel always carries the FILP envelope — classic
        // Hotline servers and heidrun-server alike, fresh or resumed.
        let framed = true
        let largeFile = largeFilesEnabled && totalSize > 0xFFFF_FFFF
        let actor = try await openSideChannel(
            transferID: transferID,
            totalSize: totalSize,
            isLargeFile: largeFile
        )
        activeTransfers[transferID] = actor
        return TransferHandle(transferID: transferID, totalSize: totalSize, framed: framed)
    }

    public func startFolderDownload(at path: RemotePath, name: String) async throws -> TransferHandle {
        // Control channel: transID 210 — downloadFolder.
        // Fields per HEClient.m line 1700+: fileName(201), filePath(202).
        let reply = try await sendExpectingReply(
            transactionID: 210,
            fields: [
                .string(.fileName, name, encoding: stringEncoding),
                .path(.filePath, path, encoding: stringEncoding)
            ]
        )
        guard let transferID = reply.uint32(.transferID) else {
            throw HotlineError.malformedReply(reason: "missing transferID")
        }
        // Prefer the 64-bit folder size when the server sends it; fall back
        // to the legacy 32-bit field otherwise.
        let totalSize = reply.uint64(.xferSize64)
            ?? UInt64(reply.uint32(.transferSize) ?? 0)

        // Open the side channel with the 18-byte folder-download
        // handshake. Drive the per-item header / FILP / INFO / DATA /
        // MACR stream with `folderDownloadStream(for:)`.
        let actor = try await openFolderSideChannel(
            transferID: transferID,
            totalSize: totalSize,
            isDownload: true
        )
        activeTransfers[transferID] = actor
        return TransferHandle(transferID: transferID, totalSize: totalSize)
    }

    /// Assemble the TX 203 (uploadFile) request fields. Pure so the
    /// large-file dialect can be unit-tested without a side channel.
    /// `largeFile` true ⇒ a `.uint64(.xferSize64, size)` field is appended
    /// after the clamped legacy `transferSize`; false ⇒ byte-identical to
    /// the pre-large-files request.
    static func uploadRequestFields(
        path: RemotePath,
        name: String,
        size: UInt64,
        resume: Bool,
        largeFile: Bool,
        encoding: String.Encoding
    ) -> [PacketField] {
        var fields: [PacketField] = [
            .path(.filePath, path, encoding: encoding),
            .uint32(.transferSize, UInt32(clamping: size)),
            .string(.fileName, name, encoding: encoding)
        ]
        if largeFile {
            fields.append(.uint64(.xferSize64, size))
        }
        if resume {
            fields.append(.uint16(.parameter, 1))
        }
        return fields
    }

    public func startUpload(at path: RemotePath, name: String, size: UInt64, resume: Bool) async throws -> TransferHandle {
        // Control channel: transID 203 — uploadFile.
        // Fields per HEClient.m line 1771+:
        //   filePath(202), transferSize(108)=size, fileName(201), [optional resume flag]
        let largeFile = largeFilesEnabled && size > 0xFFFF_FFFF
        let fields = Self.uploadRequestFields(
            path: path,
            name: name,
            size: size,
            resume: resume,
            largeFile: largeFile,
            encoding: stringEncoding
        )
        let reply = try await sendExpectingReply(transactionID: 203, fields: fields)
        guard let transferID = reply.uint32(.transferID) else {
            throw HotlineError.malformedReply(reason: "missing transferID")
        }

        // Large files send their 24-byte handshake now; legacy uploads
        // defer theirs to `sendUpload`, which knows the envelope size.
        // Classic servers (hxd) accept exactly one HTXF preamble.
        let actor = largeFile
            ? try await openSideChannel(transferID: transferID, totalSize: size, isLargeFile: true)
            : try await openRawSideChannel(transferID: transferID, totalSize: size)
        activeTransfers[transferID] = actor
        return TransferHandle(transferID: transferID, totalSize: size)
    }

    public func sendUpload(
        _ content: Data,
        for handle: TransferHandle,
        fileName: String,
        type: FourCharCode,
        creator: FourCharCode,
        creationDate: Date,
        modificationDate: Date,
        resourceFork: Data,
        progress: (@Sendable (UInt64) async -> Void)?
    ) async throws {
        guard let actor = activeTransfers[handle.transferID] else {
            throw HotlineError.notConnected
        }

        let isLargeFile = actor.isLargeFile

        // Large-file mode: skip the FILP/INFO/DATA/MACR envelope entirely
        // and ship the data fork as raw bytes behind the 24-byte handshake
        // (already sent by openSideChannel). Resource forks aren't carried
        // on this path — large files are data-fork-only.
        if isLargeFile {
            try await sendLargeUpload(content, on: actor, progress: progress)
            activeTransfers.removeValue(forKey: handle.transferID)
            return
        }

        let nameBytes = fileName.data(using: stringEncoding, allowLossyConversion: true) ?? Data()
        // Non-large-file single-file path: the data fork is ≤4 GiB here
        // (large files take the `isLargeFile` branch above), so the total
        // fits a UInt32 handshake.
        let total = UploadFraming.totalSize(
            nameLength: nameBytes.count,
            dataLength: UInt64(content.count),
            resourceLength: UInt64(resourceFork.count)
        )

        // The single HTXF handshake, carrying the envelope size
        // (HETransferThread.m upload path).
        try await actor.sendBytes(
            TransferHandshake.encode(transferID: handle.transferID, transferSize: UInt32(clamping: total))
        )

        // FILP + INFO + DATA hdr, then data-fork bytes in chunks (so
        // progress fires mid-transfer), then MACR trailer + resource fork.
        let prefix = UploadFraming.encodePrefix(
            fileName: fileName,
            type: type,
            creator: creator,
            creationDate: creationDate,
            modificationDate: modificationDate,
            dataLength: UInt64(content.count),
            encoding: stringEncoding
        )
        try await actor.sendBytes(prefix)

        let chunkSize = 64 * 1024
        var offset = 0
        var sent: UInt64 = 0
        while offset < content.count {
            let end = min(offset + chunkSize, content.count)
            try await actor.sendBytes(content.subdata(in: offset..<end))
            sent &+= UInt64(end - offset)
            offset = end
            if let progress { await progress(sent) }
        }

        // Fold the MACR trailer + resource fork into the closing FIN so
        // the kernel drains everything before the connection tears down.
        try await actor.finishUpload(UploadFraming.encodeSuffix(resourceFork: resourceFork))
        activeTransfers.removeValue(forKey: handle.transferID)
    }

    /// Stream a large file's data fork as raw bytes. The 24-byte
    /// large-file HTXF handshake is sent by `openSideChannel`; this just
    /// pushes the body in progress-friendly chunks and closes with a FIN.
    private func sendLargeUpload(
        _ content: Data,
        on actor: FileTransferActor,
        progress: (@Sendable (UInt64) async -> Void)?
    ) async throws {
        let chunkSize = 64 * 1024
        var offset = content.startIndex
        var sent: UInt64 = 0
        while offset < content.endIndex {
            let end = content.index(offset, offsetBy: chunkSize, limitedBy: content.endIndex) ?? content.endIndex
            try await actor.sendBytes(content[offset..<end])
            sent &+= UInt64(content.distance(from: offset, to: end))
            offset = end
            if let progress { await progress(sent) }
        }
        try await actor.finishUpload()
    }

    /// Assemble the TX 213 (uploadFolder) request fields. Pure so the
    /// large-file dialect can be unit-tested without a side channel.
    /// `largeFile` true ⇒ a `.uint64(.xferSize64, size)` field is appended
    /// after the clamped legacy `transferSize`; false ⇒ byte-identical to
    /// the pre-large-files request.
    static func folderUploadRequestFields(
        path: RemotePath,
        name: String,
        size: UInt64,
        itemCount: UInt16,
        resume: Bool,
        largeFile: Bool,
        encoding: String.Encoding
    ) -> [PacketField] {
        var fields: [PacketField] = [
            .path(.filePath, path, encoding: encoding),
            .string(.fileName, name, encoding: encoding),
            .uint32(.transferSize, UInt32(clamping: size)),
            .uint16(.folderItemCount, itemCount)
        ]
        if largeFile {
            fields.append(.uint64(.xferSize64, size))
        }
        if resume {
            fields.append(.uint16(.folderResumeFlag, 1))
        }
        return fields
    }

    public func startFolderUpload(
        at path: RemotePath,
        name: String,
        size: UInt64,
        itemCount: UInt16,
        resume: Bool
    ) async throws -> TransferHandle {
        // Control channel: transID 213 — uploadFolder.
        // Fields per HEClient.m line 1860+:
        //   filePath(202), folderName(201), folderSize(108)=size,
        //   itemCount(220)=itemCount, optional folderResumeFlag(204)=1.
        let largeFile = largeFilesEnabled && size > 0xFFFF_FFFF
        let fields = Self.folderUploadRequestFields(
            path: path,
            name: name,
            size: size,
            itemCount: itemCount,
            resume: resume,
            largeFile: largeFile,
            encoding: stringEncoding
        )
        let reply = try await sendExpectingReply(transactionID: 213, fields: fields)
        guard let transferID = reply.uint32(.transferID) else {
            throw HotlineError.malformedReply(reason: "missing transferID")
        }

        let actor = try await openFolderSideChannel(
            transferID: transferID,
            totalSize: size,
            isDownload: false
        )
        activeTransfers[transferID] = actor
        return TransferHandle(transferID: transferID, totalSize: size)
    }

    /// Drive the per-item handshake for a folder upload started with
    /// `startFolderUpload(...)`. Sub-directories appear as items with
    /// `isDirectory == true` and empty `data`; files carry the data
    /// fork and, when present, the resource fork on the per-item MACR
    /// block.
    public func sendFolderUpload(
        _ items: [FolderUploadItem],
        for handle: TransferHandle,
        type: FourCharCode = .file,
        creator: FourCharCode = .unknown,
        creationDate: Date = Date(),
        modificationDate: Date = Date(),
        progress: (@Sendable (UInt64) async -> Void)? = nil
    ) async throws {
        guard let actor = activeTransfers[handle.transferID] else {
            throw HotlineError.notConnected
        }

        // Cumulative count of data-fork bytes the server has accepted,
        // updated after each item. Directories and skipped items don't
        // bump the counter — they contribute zero payload bytes.
        var cumulativeBytes: UInt64 = 0

        var first = true
        for item in items {
            if !first {
                // Server sends `3` between items meaning "ready for the
                // next one". Anything else means it has decided to stop
                // and we should bail out.
                let next = try await actor.receiveUInt16()
                guard next == FolderUploadFraming.readyForNextItem else {
                    throw HotlineError.malformedReply(reason: "unexpected folder sync \(next)")
                }
            }
            first = false

            // 1) Send the per-item header (path components + isDir flag).
            let header = FolderUploadFraming.encodeItemHeader(
                relativePath: item.relativePath,
                isDirectory: item.isDirectory,
                encoding: stringEncoding
            )
            try await actor.sendBytes(header)

            // 2) Server replies with what to do for this entry: 1 upload,
            //    2 resume, 3 skip.
            guard let action = FolderUploadFraming.ItemAction(rawValue: try await actor.receiveUInt16()) else {
                throw HotlineError.malformedReply(reason: "unknown folder item action")
            }

            switch action {
            case .skip:
                continue
            case .resume:
                // Server sends UInt16 length + N bytes of resume info.
                // We parse the data-fork offset and skip that many bytes
                // off the front of our payload; the resource fork ships
                // whole regardless (it's tiny relative to the data fork
                // and resume's defined against the data fork).
                let blobSize = try await actor.receiveUInt16()
                let blob = try await actor.receiveExactly(Int(blobSize))
                let info = ResumeInfoCodec.decode(blob) ?? ResumeInfo()
                try await sendItemPayload(
                    item: item,
                    on: actor,
                    type: type,
                    creator: creator,
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataForkOffset: info.dataForkOffset
                )
                let offset = UInt64(info.dataForkOffset)
                let remaining = UInt64(item.data.count) > offset
                    ? UInt64(item.data.count) - offset
                    : 0
                cumulativeBytes &+= remaining
            case .upload:
                try await sendItemPayload(
                    item: item,
                    on: actor,
                    type: type,
                    creator: creator,
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataForkOffset: 0
                )
                cumulativeBytes &+= UInt64(item.data.count)
            }
            await progress?(cumulativeBytes)
        }

        try await actor.finishUpload()
        activeTransfers.removeValue(forKey: handle.transferID)
    }

    private func sendItemPayload(
        item: FolderUploadItem,
        on actor: FileTransferActor,
        type: FourCharCode,
        creator: FourCharCode,
        creationDate: Date,
        modificationDate: Date,
        dataForkOffset: UInt32 = 0
    ) async throws {
        guard !item.isDirectory else { return }
        let fileName = item.relativePath.last ?? ""
        let nameBytes = fileName.data(using: stringEncoding, allowLossyConversion: true) ?? Data()

        // Skip the prefix the server already has on disk for resumes.
        let dataPayload: Data
        let offset = Int(dataForkOffset)
        if offset >= item.data.count {
            dataPayload = Data()
        } else if offset > 0 {
            dataPayload = item.data.suffix(from: item.data.startIndex + offset)
        } else {
            dataPayload = item.data
        }

        let total = UploadFraming.totalSize(
            nameLength: nameBytes.count,
            dataLength: UInt64(dataPayload.count),
            resourceLength: UInt64(item.resourceFork.count)
        )

        // The server expects the per-item total size before the FILP
        // block (HETransferThread.m line 904). Legacy = UInt32; large-file
        // sessions widen it to UInt64 so a >4 GiB item is representable.
        try await actor.sendBytes(
            FolderUploadFraming.encodeItemSizePrefix(total, largeFile: largeFilesEnabled)
        )

        let framed = UploadFraming.encode(
            fileName: fileName,
            type: type,
            creator: creator,
            creationDate: creationDate,
            modificationDate: modificationDate,
            data: dataPayload,
            resourceFork: item.resourceFork,
            encoding: stringEncoding
        )
        try await actor.sendBytes(framed)
    }

    public func cancelTransfer(_ handle: TransferHandle) async throws {
        // Tell the server to abort: trans=214, transferID(107) field.
        // Without this the server keeps streaming bytes until our side-
        // channel TCP drops, holding its transfer-queue slot open the
        // whole time. Sent before the local actor tear-down so the wire
        // notification is on its way before we stop draining the socket.
        // `try?` because the user-visible cancel must not fail if the
        // main connection is itself wobbling — local cleanup still runs.
        var transferIDBytes = Data()
        transferIDBytes.appendBigEndian(handle.transferID)
        _ = try? await sendNoReply(
            transactionID: 214,
            fields: [PacketField(key: .transferID, data: transferIDBytes)]
        )
        if let actor = activeTransfers.removeValue(forKey: handle.transferID) {
            await actor.cancel()
        }
    }

    /// Internal accessor — used by `downloadStream` after a framed
    /// envelope is decoded to stash the resource fork until the caller
    /// claims it via `consumeResourceFork`.
    func storeBufferedResourceFork(_ data: Data, for transferID: UInt32) {
        bufferedResourceForks[transferID] = data
    }

    /// Claim the resource fork buffered during the most recent framed
    /// `downloadStream` for this `transferID`. Read-once: subsequent
    /// calls return empty `Data`. Always returns empty for non-framed
    /// transfers, for sessions where the server didn't echo
    /// `resourceForkSupport`, or for files with no resource fork.
    public func consumeResourceFork(for transferID: UInt32) -> Data {
        bufferedResourceForks.removeValue(forKey: transferID) ?? Data()
    }

    /// Download a single file as a fully-parsed `UploadEnvelope` (data
    /// fork + resource fork + metadata). Buffers the data fork in
    /// memory; for multi-GB downloads use `downloadStream(for:)` and
    /// claim the resource fork afterward via `consumeResourceFork`.
    public func downloadEnvelope(for handle: TransferHandle) async throws -> UploadEnvelope {
        guard let actor = activeTransfers[handle.transferID] else {
            throw HotlineError.notConnected
        }
        activeTransfers.removeValue(forKey: handle.transferID)
        var dataFork = Data()
        let result: FlattenedFileStream.Result
        do {
            result = try await FlattenedFileStream.decode(
                readExactly: { try await actor.receiveExactly($0) },
                encoding: stringEncoding,
                onData: { dataFork.append($0) }
            )
        } catch {
            await actor.cancel()
            throw error
        }
        await actor.cancel()
        return UploadEnvelope(
            fileName: result.metadata.fileName,
            data: dataFork,
            resourceFork: result.resourceFork,
            type: result.metadata.type,
            creator: result.metadata.creator
        )
    }

    /// Stream a download's data-fork bytes. The side channel always
    /// carries the FILP envelope; the decoder sizes its reads from the
    /// fork headers, so a server that misreports the outer transfer
    /// size can't truncate the file. The resource fork is stashed for
    /// `consumeResourceFork`.
    nonisolated public func downloadStream(for handle: TransferHandle) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            Task { [weak self] in
                guard let self else {
                    continuation.finish(throwing: HotlineError.notConnected)
                    return
                }
                guard let actor = await self.transferActor(for: handle.transferID) else {
                    continuation.finish(throwing: HotlineError.notConnected)
                    return
                }
                // A consumer that drops its iterator tears the side
                // channel down, which fails the pending read below.
                continuation.onTermination = { _ in
                    Task { await actor.cancel() }
                }
                let encoding = await self.stringEncoding
                do {
                    let result = try await FlattenedFileStream.decode(
                        readExactly: { try await actor.receiveExactly($0) },
                        encoding: encoding,
                        onData: { continuation.yield($0) }
                    )
                    if !result.resourceFork.isEmpty {
                        await self.storeBufferedResourceFork(result.resourceFork, for: handle.transferID)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// Stream the contents of a folder download started with
    /// `startFolderDownload(...)`. Each element is one file or directory
    /// the server is sending; the data fork lives in `data`, while
    /// sub-directories arrive with `isDirectory == true` and empty data.
    ///
    /// Directories are ACK'd with action=3 (skip) and acted on locally;
    /// files are ACK'd with action=1 (download), or action=2 + an RFLT
    /// blob when `resumeProvider` says we already have a partial copy.
    /// In the resume case each item's `dataForkOffset` tells the caller
    /// where to write the incoming bytes.
    nonisolated public func folderDownloadStream(
        for handle: TransferHandle,
        resumeProvider: FolderDownloadResumeProvider? = nil,
        progress: (@Sendable (Int) async -> Void)? = nil
    ) -> AsyncThrowingStream<FolderDownloadItem, Error> {
        AsyncThrowingStream { continuation in
            Task { [weak self] in
                guard let self else {
                    continuation.finish(throwing: HotlineError.notConnected)
                    return
                }
                guard let actor = await self.transferActor(for: handle.transferID) else {
                    continuation.finish(throwing: HotlineError.notConnected)
                    return
                }
                let encoding = await self.stringEncoding
                let largeFile = await self.largeFilesEnabled
                await FolderDownloadDecoder.drive(
                    actor: actor,
                    encoding: encoding,
                    largeFile: largeFile,
                    resumeProvider: resumeProvider,
                    progress: progress,
                    continuation: continuation
                )
                continuation.finish()
                await self.discardTransfer(transferID: handle.transferID)
            }
        }
    }

    private func discardTransfer(transferID: UInt32) {
        if let actor = activeTransfers.removeValue(forKey: transferID) {
            Task { await actor.cancel() }
        }
    }

    // MARK: - Side-channel helpers

    private func transferActor(for transferID: UInt32) -> FileTransferActor? {
        activeTransfers[transferID]
    }

    /// Open a fresh TCP connection to the server's transfer port (control
    /// port + 1), perform the HTXF handshake, and hand back the actor
    /// that wraps the connection.
    private func openSideChannel(
        transferID: UInt32,
        totalSize: UInt64,
        isLargeFile: Bool = false
    ) async throws -> FileTransferActor {
        let actor = try await openRawSideChannel(
            transferID: transferID,
            totalSize: totalSize,
            isLargeFile: isLargeFile
        )
        try await actor.sendHandshake(transferSize: 0)
        return actor
    }

    /// Same as `openSideChannel(...)` but sends the banner-flavoured
    /// 16-byte preamble (type=2). Used by `downloadBanner()`.
    private func openBannerSideChannel(transferID: UInt32, totalSize: UInt64) async throws -> FileTransferActor {
        let actor = try await openRawSideChannel(transferID: transferID, totalSize: totalSize)
        try await actor.sendBytes(TransferHandshake.encodeBanner(transferID: transferID))
        return actor
    }

    public func downloadBanner() async throws -> ServerBanner? {
        // Control channel: transID 212 — downloadBanner. The request
        // body is empty per the Hotline spec; the reply carries
        // transferID(107) + transferSize(108) + an optional
        // bannerType(152) hint. Servers without a configured banner
        // reply with an error transaction — we surface that as `nil`
        // rather than propagating, since the absence of a banner is
        // a normal, expected condition, not a failure.
        let reply: [PacketField]
        do {
            reply = try await sendExpectingReply(transactionID: 212, fields: [])
        } catch {
            return nil
        }
        guard let transferID = reply.uint32(.transferID) else {
            throw HotlineError.malformedReply(reason: "missing transferID")
        }
        let totalSize = reply.uint32(.transferSize) ?? 0
        guard totalSize > 0 else { return nil }

        let kindRaw = reply.uint16(.bannerType) ?? ServerBanner.Kind.jpeg.rawValue
        let kind = ServerBanner.Kind(rawValue: kindRaw) ?? .jpeg

        let actor = try await openBannerSideChannel(
            transferID: transferID,
            totalSize: UInt64(totalSize)
        )
        activeTransfers[transferID] = actor

        // Drain the side-channel into a single Data buffer. Banners
        // are tiny (typically <100 KB), so this isn't worth streaming
        // — give the caller a single immutable blob and reclaim the
        // transfer slot before returning.
        var buffer = Data()
        buffer.reserveCapacity(Int(totalSize))
        do {
            for try await chunk in actor.bytes() {
                buffer.append(chunk)
                if buffer.count >= Int(totalSize) { break }
            }
        } catch {
            activeTransfers.removeValue(forKey: transferID)
            throw error
        }
        activeTransfers.removeValue(forKey: transferID)
        return ServerBanner(kind: kind, data: buffer)
    }

    /// Same as `openSideChannel(...)` but sends one of the folder-flavour
    /// HTXF preambles instead of the regular 16-byte handshake.
    private func openFolderSideChannel(
        transferID: UInt32,
        totalSize: UInt64,
        isDownload: Bool
    ) async throws -> FileTransferActor {
        let actor = try await openRawSideChannel(transferID: transferID, totalSize: totalSize)
        let handshake = isDownload
            ? TransferHandshake.encodeFolderDownload(transferID: transferID)
            : TransferHandshake.encodeFolderUpload(transferID: transferID)
        try await actor.sendBytes(handshake)
        return actor
    }

    /// Open the HTXF transport — TLS-wrapped on the (control+1) port
    /// when the session was started with `useTLS`, plain TCP otherwise.
    /// The handshake bytes the caller sends are written *after* TLS
    /// finishes (this matches the server: NIOSSL unwraps the bytes
    /// before they hit the HTXF preamble reader).
    private func openRawSideChannel(
        transferID: UInt32,
        totalSize: UInt64,
        isLargeFile: Bool = false
    ) async throws -> FileTransferActor {
        let host = NWEndpoint.Host(connectionSettings.address)
        guard let port = NWEndpoint.Port(rawValue: connectionSettings.port &+ 1) else {
            throw HotlineError.notConnected
        }
        let sideQueue = DispatchQueue(label: "Heidrun.transfer.\(transferID)")
        let acceptedBox = AcceptedFingerprintBox()
        let parameters: NWParameters
        if connectionSettings.useTLS {
            let tlsOptions = NWProtocolTLS.Options()
            // evaluator: nil ⇒ strict. The control connection already
            // established trust and pinned the fingerprint into
            // connectionSettings, so the transfer cert (same server, +1 port)
            // must match — no second prompt.
            TLSTrustVerifier.install(
                on: tlsOptions,
                host: connectionSettings.address,
                port: connectionSettings.port &+ 1,
                pinned: connectionSettings.pinnedCertificateSHA256,
                evaluator: nil,
                acceptedBox: acceptedBox,
                queue: sideQueue)
            parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        } else {
            parameters = .tcp
        }
        let sideConnection = NWConnection(host: host, port: port, using: parameters)
        try await sideConnection.startAndWaitForReady(on: sideQueue)

        return FileTransferActor(
            connection: sideConnection,
            queue: sideQueue,
            transferID: transferID,
            totalSize: totalSize,
            isLargeFile: isLargeFile
        )
    }
}
#endif
