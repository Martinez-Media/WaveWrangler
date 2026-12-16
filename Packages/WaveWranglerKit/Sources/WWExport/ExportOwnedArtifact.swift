import Darwin
import Foundation

/// Retains the original inode and latches lost ownership so later errors cannot adopt external edits.
final class ExportOwnedArtifact {
    let descriptor: Int32
    let name: String
    private var witness: ExportOutputWitness
    private var changed = false

    init(descriptor: Int32, name: String) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw ExportFailure.destination("Cannot establish exclusive ownership of \(name)")
        }
        self.descriptor = descriptor
        self.name = name
        witness = ExportOutputWitness(metadata)
    }

    deinit { Darwin.close(descriptor) }

    @discardableResult
    func validate(in directory: Int32, missingAllowed: Bool = false) throws -> Bool {
        guard !changed else { throw failure() }
        var current = stat()
        if fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT, missingAllowed { return false }
            changed = true
            throw failure()
        }
        var retained = stat()
        guard current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1,
              fstat(descriptor, &retained) == 0,
              ExportOutputWitness(current) == witness,
              ExportOutputWitness(retained) == witness else {
            changed = true
            throw failure()
        }
        return true
    }

    /// Only a destination copy can reconcile timestamp changes against independent, verified bytes.
    func validateDestinationCopy(in directory: Int32, verifyBytes: Bool = false,
                                 compare: (Int64) async throws -> Bool,
                                 isolation: isolated (any Actor)? = #isolation) async throws {
        if !verifyBytes, try destinationCopyIsCurrent(in: directory) { return }
        try await verifyDestinationBytes(in: directory, bytes: witness.bytes, compare: compare)
    }

    private func verifyDestinationBytes(in directory: Int32, bytes: Int64,
                                        compare: (Int64) async throws -> Bool,
                                        isolation: isolated (any Actor)? = #isolation) async throws {
        for _ in 0..<3 {
            guard let candidate = try destinationCopyWitness(in: directory, bytes: bytes) else { continue }
            guard try await compare(bytes) else {
                changed = true
                throw ExportFailure.verification("Destination copy differs from the verified local output: \(name). Its bytes were preserved.")
            }
            if try destinationCopyWitness(in: directory, bytes: bytes) == candidate {
                witness = candidate
                return
            }
        }
        changed = true
        throw ExportFailure.destination("Destination metadata kept changing during byte verification: \(name). Its bytes were preserved.")
    }

    func destinationCopyIsCurrent(in directory: Int32) throws -> Bool {
        try destinationCopyWitness(in: directory, bytes: witness.bytes) == witness
    }

    func commitCheck(in directory: Int32) -> @Sendable () throws -> Bool {
        { [name, descriptor, witness] in
            var current = stat(), retained = stat()
            return fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
                && fstat(descriptor, &retained) == 0 && current.st_nlink == 1 && retained.st_nlink == 1
                && current.st_mode & S_IFMT == S_IFREG && retained.st_mode & S_IFMT == S_IFREG
                && ExportOutputWitness(current) == witness && ExportOutputWitness(retained) == witness
        }
    }

    /// Immediately after pwrite, a provider can touch metadata between the two stat calls.
    /// Never checkpoint a torn observation or accept an unexpected length or identity.
    func checkpointDestinationCopy(in directory: Int32, expectedBytes: Int64,
                                   compare: (Int64) async throws -> Bool,
                                   isolation: isolated (any Actor)? = #isolation) async throws {
        if let written = try destinationCopyWitness(in: directory, bytes: expectedBytes) {
            witness = written
            return
        }
        try await verifyDestinationBytes(in: directory, bytes: expectedBytes, compare: compare)
    }

    private func destinationCopyWitness(in directory: Int32, bytes: Int64) throws -> ExportOutputWitness? {
        guard !changed else { throw failure() }
        var current = stat(), retained = stat()
        guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              fstat(descriptor, &retained) == 0 else {
            changed = true
            throw failure()
        }
        for metadata in [current, retained] {
            let value = ExportOutputWitness(metadata)
            guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
                  value.device == witness.device, value.inode == witness.inode,
                  value.bytes == bytes else {
                changed = true
                throw failure()
            }
        }
        let observed = ExportOutputWitness(retained)
        return observed == ExportOutputWitness(current) ? observed : nil
    }

    /// Only after a validated, synchronous owned write; expected size bounds partial PCM writes.
    func checkpoint(in directory: Int32, missingAllowed: Bool = false, expectedBytes: Int64? = nil) throws {
        guard !changed else { throw failure() }
        var current = stat()
        if fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT, missingAllowed { return }
            changed = true
            throw failure()
        }
        var retained = stat()
        guard fstat(descriptor, &retained) == 0,
              current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1,
              current.st_dev == witness.device, current.st_ino == witness.inode,
              ExportOutputWitness(current) == ExportOutputWitness(retained),
              expectedBytes == nil || retained.st_size == expectedBytes else {
            changed = true
            throw failure()
        }
        witness = ExportOutputWitness(retained)
    }

    func remove(in directory: Int32, missingAllowed: Bool = true) throws {
        if try validate(in: directory, missingAllowed: missingAllowed) {
            guard unlinkat(directory, name, 0) == 0 else {
                throw ExportFailure.destination("Remove owned \(name): \(String(cString: strerror(errno)))")
            }
        }
    }

    private func failure() -> ExportFailure {
        .destination("Private export artifact changed: \(name). Its bytes were preserved; restart export and inspect retained staging.")
    }
}
