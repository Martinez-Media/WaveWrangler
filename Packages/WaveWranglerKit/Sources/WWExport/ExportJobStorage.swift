import Darwin
import Foundation
import Synchronization

/// A provider may delay a move. Keep its synchronous accessor on one blocking
/// lane, and admit the frozen inputs *after* coordination is granted. Only the
/// coordinator's documented cancellation method crosses threads.
final class ExportMove: Sendable {
    private let lane = DispatchQueue(label: "com.wavewrangler.export-move", qos: .userInitiated)
    // Foundation allows cancel from any thread. The lane alone calls coordinate.
    private final class Coordinator: @unchecked Sendable {
        let value = NSFileCoordinator(filePresenter: nil)
    }
    private let coordinator = Mutex<Coordinator?>(nil)
    private let validation = Mutex<Task<Void, Never>?>(nil)
    private let canceled = Atomic(false)

    func cancel() {
        canceled.store(true, ordering: .releasing)
        coordinator.withLock { $0 }?.value.cancel()
        validation.withLock { $0 }?.cancel()
    }

    func perform(from source: URL, to destination: URL, sourceFD: Int32, destinationFD: Int32,
                 admit: @escaping @Sendable () async throws -> Void,
                 validate: @escaping @Sendable () throws -> Bool) async throws -> Outcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lane.async { [self] in
                    let handle = Coordinator()
                    let manager = handle.value
                    coordinator.withLock { $0 = handle }
                    defer { coordinator.withLock { $0 = nil } }
                    guard !canceled.load(ordering: .acquiring) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    var error: NSError?
                    var result: Result<Outcome, Error>?
                    manager.coordinate(writingItemAt: source, options: .forMoving,
                                       writingItemAt: destination, options: [], error: &error) { from, to in
                        result = Result {
                            guard from.standardizedFileURL == source.standardizedFileURL,
                                  to.standardizedFileURL == destination.standardizedFileURL else {
                                throw ExportFailure.destination("The export location changed. Choose the folder again.")
                            }
                            let decision = Mutex<Result<Void, Error>?>(nil)
                            let ready = DispatchSemaphore(value: 0)
                            let task = Task {
                                defer { ready.signal() }
                                do {
                                    try await admit()
                                    decision.withLock { $0 = .success(()) }
                                } catch { decision.withLock { $0 = .failure(error) } }
                            }
                            validation.withLock { $0 = task }
                            if canceled.load(ordering: .acquiring) { task.cancel() }
                            ready.wait()
                            validation.withLock { $0 = nil }
                            guard let admission = decision.withLock({ $0 }) else { throw ExportFailure.invalidState }
                            try admission.get()
                            guard !canceled.load(ordering: .acquiring) else { throw CancellationError() }
                            guard try validate() else { return .retryMetadata }
                            manager.item(at: from, willMoveTo: to)
                            guard renameatx_np(sourceFD, source.lastPathComponent, destinationFD,
                                               destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
                                let code = errno
                                if [EXDEV, ENOTSUP, EPERM, EACCES].contains(code) { return .needsCopy }
                                throw ExportFailure.destination("Cannot publish \(destination.lastPathComponent) without overwriting: \(String(cString: strerror(code)))")
                            }
                            manager.item(at: from, didMoveTo: to)
                            return .published
                        }
                    }
                    if let result { continuation.resume(with: result) }
                    else if canceled.load(ordering: .acquiring) { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume(throwing: error ?? CocoaError(.fileWriteUnknown) as NSError) }
                }
            }
        } onCancel: { cancel() }
    }

    enum Outcome: Sendable { case published, retryMetadata, needsCopy }
}

/// All content here is newly generated output, never a source-reader entry point.
final class ExportJobStorage {
    enum Strategy: Sendable { case automatic, replacementCopy, folderCopy }
    var directory: URL { staging.directory }
    let staging: ExportEncoderStaging
    private let strategy: Strategy
    private let destination: URL
    private let descriptor: Int32
    private let identity: stat
    private var publication: ExportEncoderStaging?

    init(request: ExportJobRequest, temporaryDirectory: URL, strategy: Strategy,
         retained: ExportEncoderStaging? = nil) throws {
        self.strategy = strategy
        let destination = request.directory.standardizedFileURL
        guard destination == destination.resolvingSymlinksInPath(),
              try destination.resourceValues(forKeys: [.isDirectoryKey, .isAliasFileKey]).isDirectory == true,
              try destination.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile != true else {
            throw ExportFailure.destination("Choose a real folder, not an alias or symbolic link")
        }
        for protected in request.protectedLocations {
            let path = protected.resolvingSymlinksInPath().standardizedFileURL.path
            guard destination.path != path, !destination.path.hasPrefix(path + "/") else {
                throw ExportFailure.destination("Export cannot be placed inside a recording, show, or protected staging location")
            }
        }
        let fd = Darwin.open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.failure("Open destination") }
        var original = stat()
        guard fstat(fd, &original) == 0 else { Darwin.close(fd); throw Self.failure("Inspect destination") }
        do {
            for delivery in request.deliveries {
                var existing = stat()
                guard fstatat(fd, delivery.filename, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                    throw ExportFailure.destination("Destination already exists: \(delivery.filename). Choose a different name.")
                }
            }
            let temporary = Darwin.open(temporaryDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard temporary >= 0 else { throw Self.failure("Open local export temporary directory") }
            defer { Darwin.close(temporary) }
            var local = stat()
            guard fstat(temporary, &local) == 0 else { throw Self.failure("Inspect local temporary directory") }
            let frames = request.productionFrames.count64
            var localBudget = frames * 8 + 64 * 1_024 * 1_024
            var destinationBudget: Int64 = 0
            var correctionBudget: Int64 = 0
            for delivery in request.deliveries {
                let outputFrames = Int64(ceil(Double(frames) * Double(delivery.settings.sampleRate) / 48_000))
                let bytes = outputFrames * Int64(delivery.settings.channels * 4) + 32 * 1_024 * 1_024
                // A corrected AAC remux may coexist with the first verified
                // candidate and the untagged corrective encode.
                localBudget += bytes * 2
                if case .aacLC = delivery.settings.codec, delivery.normalization != .off, delivery.metadata != .init() {
                    correctionBudget = max(correctionBudget, bytes)
                }
                destinationBudget += bytes
                if case .wave(let encoding) = delivery.settings.codec,
                   outputFrames * Int64(delivery.settings.channels * (encoding.rawValue / 8))
                    > Int64(UInt32.max) - 1_048_576 {
                    throw ExportFailure.destination("Requested WAV exceeds RIFF's 4 GiB limit. Choose a compressed format.")
                }
            }
            localBudget += correctionBudget
            // Copies can coexist with every local output, even when both folders share a volume.
            if let retained {
                try retained.validateDirectory()
                guard destination.path != retained.directory.path,
                      !destination.path.hasPrefix(retained.directory.path + "/") else {
                    throw ExportFailure.destination("Choose a folder outside the retained export.")
                }
                if retained.device != original.st_dev {
                    try Self.checkCapacity(fd, bytes: destinationBudget, location: "destination")
                }
                staging = retained
            } else {
                if local.st_dev == original.st_dev {
                    try Self.checkCapacity(fd, bytes: localBudget + destinationBudget, location: "local and destination")
                } else {
                    try Self.checkCapacity(temporary, bytes: localBudget, location: "local temporary")
                    try Self.checkCapacity(fd, bytes: destinationBudget, location: "destination")
                }
                staging = try ExportEncoderStaging(parent: temporaryDirectory, prefix: ".ww-export-job-")
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        descriptor = fd
        identity = original
        self.destination = destination
    }

    deinit { Darwin.close(descriptor) }

    func validateOwnership() throws { try staging.validateDirectory() }

    private func makePublicationDirectory() throws -> ExportEncoderStaging {
        if strategy != .folderCopy {
            let replacement: URL
            do {
                replacement = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                    appropriateFor: destination, create: true)
            } catch let error as CocoaError where [.fileWriteNoPermission, .fileReadNoPermission,
                                                    .featureUnsupported, .fileWriteUnsupportedScheme].contains(error.code) {
                return try ExportEncoderStaging(parent: destination, prefix: ".ww-export-publish-")
            }
            let temporary = try ExportEncoderStaging(replacementDirectory: replacement)
            if temporary.device == identity.st_dev { return temporary }
            try temporary.cleanup()
        }
        return try ExportEncoderStaging(parent: destination, prefix: ".ww-export-publish-")
    }

    func publish(_ file: VerifiedExport, filename: String, move: ExportMove,
                 check: @Sendable () async throws -> Void,
                 beforeCommit: @escaping @Sendable () async throws -> Void,
                 progress: @Sendable (Int64) async -> Void,
                 isolation: isolated (any Actor)? = #isolation) async throws -> URL {
        try validateOwnership()
        guard file.stagingURL.deletingLastPathComponent().deletingLastPathComponent() == directory else {
            throw ExportFailure.destination("Only this job's verified outputs may be published")
        }
        let encoderName = file.stagingURL.deletingLastPathComponent().lastPathComponent
        let encoder = openat(staging.descriptor, encoderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard encoder >= 0 else { throw Self.failure("Open private encoder directory") }
        defer { Darwin.close(encoder) }
        var encoderIdentity = stat()
        guard fstat(encoder, &encoderIdentity) == 0 else { throw Self.failure("Inspect private encoder directory") }
        let source = openat(encoder, file.stagingURL.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw Self.failure("Open verified local output") }
        defer { Darwin.close(source) }
        let owned = staging.identityCheck
        let folderFD = staging.descriptor
        let encoderDevice = encoderIdentity.st_dev, encoderInode = encoderIdentity.st_ino
        let finalURL = destination.appendingPathComponent(filename)
        let destinationPath = destination.path, destinationInode = identity.st_ino, destinationDevice = identity.st_dev
        @Sendable func validateSource() throws {
            try owned()
            var folder = stat(), path = stat(), retained = stat()
            guard fstatat(folderFD, encoderName, &folder, AT_SYMLINK_NOFOLLOW) == 0,
                  folder.st_mode & S_IFMT == S_IFDIR, folder.st_dev == encoderDevice,
                  folder.st_ino == encoderInode,
                  fstatat(encoder, file.stagingURL.lastPathComponent, &path, AT_SYMLINK_NOFOLLOW) == 0,
                  fstat(source, &retained) == 0,
                  path.st_mode & S_IFMT == S_IFREG, path.st_nlink == 1, retained.st_nlink == 1,
                  ExportOutputWitness(path) == file.witness, ExportOutputWitness(retained) == file.witness else {
                throw ExportFailure.destination("Verified local output changed before publication")
            }
        }
        @Sendable func validateCommit() throws {
            var directory = stat()
            guard lstat(destinationPath, &directory) == 0, directory.st_dev == destinationDevice,
                  directory.st_ino == destinationInode, directory.st_mode & S_IFMT == S_IFDIR else {
                throw ExportFailure.destination("Destination folder moved or changed during export")
            }
            try validateSource()
        }
        try validateCommit()
        if strategy == .automatic, file.witness.device == identity.st_dev, publication == nil {
            let result = try await move.perform(from: file.stagingURL, to: finalURL, sourceFD: encoder,
                                                destinationFD: descriptor, admit: beforeCommit) {
                try validateCommit()
                return true
            }
            if result == .published { return finalURL }
            try validateCommit()
            // A provider may forbid a move into its domain even on the same
            // device. Another move from outside that domain would fail too.
            publication = try ExportEncoderStaging(parent: destination, prefix: ".ww-export-publish-")
        }
        if publication == nil {
            publication = try makePublicationDirectory()
        }
        guard let firstStage = publication else { throw ExportFailure.invalidState }
        func transfer(to stage: ExportEncoderStaging) async throws -> Bool {
            try await copyAndCommit(file, source: source, to: finalURL, publication: stage, move: move,
                                    validate: validateCommit, check: check, beforeCommit: beforeCommit, progress: progress)
        }
        if try await transfer(to: firstStage) { return finalURL }
        if firstStage.directory.deletingLastPathComponent().standardizedFileURL.path != destination.path {
            try firstStage.validateArtifacts(missingAllowed: true)
            try firstStage.cleanup()
            publication = nil
            try await check()
            try validateCommit()
            let fallback = try ExportEncoderStaging(parent: destination, prefix: ".ww-export-publish-")
            publication = fallback
            if try await transfer(to: fallback) { return finalURL }
        }
        throw ExportFailure.destination("The destination does not support this move. Retry in another folder.")
    }

    private func copyAndCommit(_ file: VerifiedExport, source: Int32, to finalURL: URL,
                               publication: ExportEncoderStaging, move: ExportMove,
                               validate: @escaping @Sendable () throws -> Void,
                               check: @Sendable () async throws -> Void,
                               beforeCommit: @escaping @Sendable () async throws -> Void,
                               progress: @Sendable (Int64) async -> Void,
                               isolation: isolated (any Actor)? = #isolation) async throws -> Bool {
        let filename = finalURL.lastPathComponent
        try validate()
        let copyURL = try publication.create(filename)
        let target = try publication.retainedArtifact(named: filename)
        func compareCopy(_ byteCount: Int64) async throws -> Bool {
            var buffer = [UInt8](repeating: 0, count: 262_144)
            var comparison = buffer
            var offset: Int64 = 0
            while offset < byteCount {
                try await check()
                try validate()
                try publication.validateDirectory()
                let count = Int(min(Int64(buffer.count), byteCount - offset))
                try Self.read(source, into: &buffer, count: count, offset: offset)
                try Self.read(target.descriptor, into: &comparison, count: count, offset: offset)
                guard buffer.prefix(count).elementsEqual(comparison.prefix(count)) else { return false }
                try validate()
                offset += Int64(count)
                if byteCount == file.byteCount { await progress(file.byteCount + offset) }
            }
            return true
        }
        func validateTarget(verifyBytes: Bool = false) async throws {
            try publication.validateDirectory()
            try await target.validateDestinationCopy(in: publication.descriptor, verifyBytes: verifyBytes,
                                                       compare: compareCopy)
        }
        var buffer = [UInt8](repeating: 0, count: 262_144)
        var offset: Int64 = 0
        while offset < file.byteCount {
            try await check()
            try validate()
            try await validateTarget()
            let count = Int(min(Int64(buffer.count), file.byteCount - offset))
            try Self.read(source, into: &buffer, count: count, offset: offset)
            var written = 0
            while written < count {
                try await validateTarget()
                let result = buffer.withUnsafeBytes {
                    pwrite(target.descriptor, $0.baseAddress!.advanced(by: written), count - written, off_t(offset))
                }
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw Self.failure("Copy verified export") }
                written += result
                offset += Int64(result)
                try await target.checkpointDestinationCopy(in: publication.descriptor, expectedBytes: offset,
                                                           compare: compareCopy)
            }
            try validate()
            await progress(offset)
        }
        try await validateTarget()
        guard fsync(target.descriptor) == 0 else { throw Self.failure("Synchronize destination export") }
        // Byte-for-byte verification transfers the local decode verification to this exact copy.
        try await validateTarget(verifyBytes: true)
        for _ in 0..<3 {
            try await validateTarget()
            let checkDirectory = publication.identityCheck
            let checkCopy = target.commitCheck(in: publication.descriptor)
            let result = try await move.perform(from: copyURL, to: finalURL, sourceFD: publication.descriptor,
                                                destinationFD: descriptor, admit: beforeCommit) {
                try validate()
                try checkDirectory()
                return try checkCopy()
            }
            if result == .published { return true }
            if result == .needsCopy { return false }
        }
        throw ExportFailure.destination("Destination metadata kept changing before publication: \(filename). Its bytes were preserved.")
    }

    func cleanupPublication() throws {
        try publication?.validateArtifacts(missingAllowed: true)
        try publication?.cleanup()
    }

    func cleanup() throws { try staging.cleanup() }

    private static func read(_ descriptor: Int32, into buffer: inout [UInt8], count: Int, offset: Int64) throws {
        var read = 0
        while read < count {
            let result = buffer.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress!.advanced(by: read), count - read, off_t(offset + Int64(read)))
            }
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { throw Self.failure("Read export copy for verification") }
            read += result
        }
    }

    private static func checkCapacity(_ descriptor: Int32, bytes: Int64, location: String) throws {
        var filesystem = statvfs()
        guard fstatvfs(descriptor, &filesystem) == 0 else { throw failure("Check \(location) disk capacity") }
        let available = Double(filesystem.f_bavail) * Double(filesystem.f_frsize)
        guard available >= Double(bytes) else {
            throw ExportFailure.destination("Insufficient \(location) disk space; export needs at least \(bytes) available bytes")
        }
    }

    private static func failure(_ operation: String) -> ExportFailure {
        .destination("\(operation): \(String(cString: strerror(errno)))")
    }
}
