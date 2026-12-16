import Darwin
import Foundation
import Testing
import WWCore
import WWSources
@testable import WWDecode

// Test-only shape of the missing confirmed, device-local raw identity. This does not issue access
// authority: no caller-supplied value may authorize a selected Primary in production.
private struct ExpectedRawIdentity: Decodable, Equatable {
    let version: Int
    let volumeUUID: String
    let device: Int64
    let inode: UInt64
    let sizeBytes: Int64
    let mode: UInt16
    let dataless: Bool
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    var modificationSeconds: Int64
    var modificationNanoseconds: Int64

    init(_ info: stat, volumeUUID: String) {
        version = 2
        self.volumeUUID = volumeUUID.lowercased()
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        sizeBytes = Int64(info.st_size)
        mode = UInt16(info.st_mode)
        dataless = info.st_flags & UInt32(SF_DATALESS) != 0
        birthSeconds = Int64(info.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        modificationSeconds = Int64(info.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(info.st_mtimespec.tv_nsec)
    }

    func movingModification(by nanoseconds: Int64) -> Self {
        var changed = self
        let sum = modificationNanoseconds + nanoseconds
        changed.modificationSeconds += sum / 1_000_000_000
        changed.modificationNanoseconds = sum % 1_000_000_000
        return changed
    }
}

private struct ExpectedConfirmedRecord: Decodable {
    struct Identity: Decodable {
        let rawWitness: ExpectedRawIdentity
    }
    let recordedIdentity: Identity
}

private func rawIdentity(at url: URL, volumeUUID: String) throws -> ExpectedRawIdentity {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    return ExpectedRawIdentity(info, volumeUUID: volumeUUID)
}

private func capturedWitness(at url: URL) async throws -> RawSourceIdentity {
    let io = SystemSourceIO()
    guard case let .success(metadata) = io.metadata(at: url) else { throw POSIXError(.EIO) }
    return try await SourceDecoder(access: SourceAccessContext(io: io))
        .captureRawIdentity(url, matching: metadata.fingerprint)
}

@Suite("Selected Primary raw source identity (mechanical checks, not issuance)")
struct RawSelectedPrimaryWitnessTests {
    @Test func playbackObservationDetectsReplacementAndRechecksWithoutAnEvent() async throws {
        let directory = try FixtureDirectory("playback-watch")
        let spec = FixtureSpec(container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
                               sampleRate: 48_000, channelCount: 1)
        let file = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 417))
        let witness = try await capturedWitness(at: file)
        let decoder = SourceDecoder(access: SourceAccessContext())
        let events = Counter()
        let observation = try #require(try await decoder.checkPlaybackIdentity(file, matching: witness) {
            events.increment()
        })
        defer { observation.cancel() }
        let bytes = try Data(contentsOf: file)
        try bytes.write(to: file, options: .atomic)
        await #expect(throws: DecodeFailure.sourceIdentityMismatch) {
            _ = try await decoder.checkPlaybackIdentity(file, matching: witness)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while events.count == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(events.count > 0)
        #expect(decoder.access.ledger.snapshot.openScopes == 0)
    }

    @Test("Explicit capture observes an exact synthetic source without parsing or reading it")
    func captureExactRawWitnessBeforeAnyContentRead() async throws {
        let directory = try FixtureDirectory("raw-capture")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 417))
        let io = SystemSourceIO()
        guard case let .success(metadata) = io.metadata(at: primary) else { throw POSIXError(.EIO) }
        let fingerprint = metadata.fingerprint
        let before = try FileSnapshot(primary)
        let witness = try await SourceDecoder(access: SourceAccessContext(io: io))
            .captureRawIdentity(primary, matching: fingerprint)
        #expect(witness.isUsable)
        #expect(witness.inode == fingerprint.fileIdentifier.value)
        #expect(witness.volumeUUID == fingerprint.volumeUUID.value?.lowercased())
        let reads = Counter()
        var gateway = SystemSourceContentIO()
        gateway.readPolicyObserver = { _ in reads.increment() }
        #expect(try gateway.captureRawIdentity(primary, matching: metadata, io: io) == witness)
        #expect(reads.count == 0)
        #expect(try FileSnapshot(primary) == before)

        var wrong = fingerprint
        wrong.fileIdentifier = .unknown
        await #expect(throws: DecodeFailure.sourceIdentityMismatch) {
            _ = try await SourceDecoder(access: SourceAccessContext(io: io)).captureRawIdentity(primary, matching: wrong)
        }
        let wrongRoot = Darwin.open("/dev", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
        guard wrongRoot >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { _ = Darwin.close(wrongRoot) }
        gateway.volumeRootDescriptor = wrongRoot
        #expect(throws: DecodeFailure.sourceIdentityMismatch) {
            _ = try gateway.captureRawIdentity(primary, matching: metadata, io: io)
        }
        #expect(reads.count == 0)
    }

    @Test("A known nonlocal volume refuses witness capture before the source descriptor opens")
    func knownNonlocalRefusesBeforeOpen() async throws {
        let directory = try FixtureDirectory("raw-nonlocal-refusal")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 418))
        let before = try FileSnapshot(primary)
        let io = AdjustableIO { result, _ in result.modify { $0.volumeIsLocal = .known(false) } }
        guard case let .success(metadata) = io.metadata(at: primary) else { throw POSIXError(.EIO) }
        #expect(metadata.volumeIsLocal == .known(false))
        let opens = Counter()
        let reads = Counter()
        var gateway = SystemSourceContentIO()
        gateway.descriptorOpener = { path in
            opens.increment()
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        gateway.readPolicyObserver = { _ in reads.increment() }
        #expect(throws: DecodeFailure.notMaterialized) {
            _ = try gateway.captureRawIdentity(primary, matching: metadata, io: io)
        }
        #expect(opens.count == 0)
        #expect(reads.count == 0)
        await #expect(throws: DecodeFailure.notMaterialized) {
            _ = try await SourceDecoder(access: SourceAccessContext(io: io))
                .captureRawIdentity(primary, matching: metadata.fingerprint)
        }
        #expect(try FileSnapshot(primary) == before)
    }

    @Test("Unknown local-volume evidence refuses witness capture without opening a descriptor")
    func unknownLocalityRefusesBeforeOpen() async throws {
        let directory = try FixtureDirectory("raw-unknown-volume")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 419))
        let before = try FileSnapshot(primary)
        let io = AdjustableIO { result, _ in result.modify { $0.volumeIsLocal = .unknown } }
        guard case let .success(metadata) = io.metadata(at: primary) else { throw POSIXError(.EIO) }
        let opens = Counter()
        let reads = Counter()
        var gateway = SystemSourceContentIO()
        gateway.descriptorOpener = { path in
            opens.increment()
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        gateway.readPolicyObserver = { _ in reads.increment() }
        #expect(throws: DecodeFailure.residencyUnknown) {
            _ = try gateway.captureRawIdentity(primary, matching: metadata, io: io)
        }
        #expect(opens.count == 0)
        #expect(reads.count == 0)
        await #expect(throws: DecodeFailure.residencyUnknown) {
            _ = try await SourceDecoder(access: SourceAccessContext(io: io))
                .captureRawIdentity(primary, matching: metadata.fingerprint)
        }
        #expect(try FileSnapshot(primary) == before)
    }

    @Test("Unchanged copied Primary decodes exactly 32000 frames; Backup stays unopened; synthetic witness round-trips")
    func copiedPrimaryNeedsRawConfirmation() async throws {
        let directory = try FixtureDirectory("raw-primary")
        let signal = LandmarkSignal(frames: 32_000, channelCount: 1, seed: 413)
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let original = try directory.write(spec, signal: signal, name: "original.wav")
        let primary = try directory.copy(original, as: "selected-primary.wav")
        let backup = try directory.writeBytes(Data(repeating: 0x5A, count: 128), as: "unselected-backup.wav")
        let primaryBefore = try FileSnapshot(primary)
        var backupBefore = stat()
        guard lstat(backup.path, &backupBefore) == 0 else { throw POSIXError(.EIO) }
        let io = SystemSourceIO()
        guard case let .success(metadata) = io.metadata(at: primary),
              let volume = metadata.fingerprint.volumeUUID.value
        else { throw POSIXError(.EIO) }
        let provisional = DeviceAccessRecord(
            showID: ShowID(), sourceID: SourceID(), lastKnownPath: primary.path,
            recordedIdentity: RecordedIdentity(
                fingerprint: metadata.fingerprint, confirmation: .provisional, recordedAt: Date()
            ), createdAt: Date()
        )
        let relink = RelinkEvaluator(context: SourceAccessContext(io: io))
        let proposal = relink.evaluate(candidate: primary, for: provisional.key, record: provisional)
        #expect(throws: RelinkError.sourceMismatch) {
            _ = try relink.apply(proposal, to: provisional, userConfirmed: true)
        }
        let captured = try await capturedWitness(at: primary)
        var confirmed = provisional
        confirmed.recordedIdentity?.confirmation = .userConfirmed
        confirmed.recordedIdentity?.rawWitness = captured
        let expected = try rawIdentity(at: primary, volumeUUID: volume)
        let backupOpens = Counter()
        var gateway = SystemSourceContentIO()
        gateway.descriptorOpener = { path in
            if String(cString: path) == backup.path { backupOpens.increment() }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        let result = try await decodeAll(primary, chunkFrames: 4096, content: gateway)
        #expect(result.interpretation.frames.validFrames == 32_000)
        #expect(result.product.channels == signal.channels)
        #expect(backupOpens.count == 0)
        #expect(try FileSnapshot(primary) == primaryBefore)
        var backupAfter = stat()
        guard lstat(backup.path, &backupAfter) == 0 else { throw POSIXError(.EIO) }
        #expect(backupAfter.st_dev == backupBefore.st_dev && backupAfter.st_ino == backupBefore.st_ino)
        #expect(backupAfter.st_size == backupBefore.st_size)
        #expect(backupAfter.st_mtimespec.tv_sec == backupBefore.st_mtimespec.tv_sec)
        #expect(backupAfter.st_mtimespec.tv_nsec == backupBefore.st_mtimespec.tv_nsec)
        #expect(backupAfter.st_ctimespec.tv_sec == backupBefore.st_ctimespec.tv_sec)
        #expect(backupAfter.st_ctimespec.tv_nsec == backupBefore.st_ctimespec.tv_nsec)
        #expect(expected.mode & UInt16(S_IFMT) == UInt16(S_IFREG) && !expected.dataless)

        // This test-only constructed record and the ordinary decode above issue no read authority.
        let persisted = try JSONEncoder().encode(confirmed)
        let recovered = try JSONDecoder().decode(ExpectedConfirmedRecord.self, from: persisted)
        #expect(recovered.recordedIdentity.rawWitness == expected)
        #expect(confirmed.recordedIdentity?.rawWitness?.fileSystemID0 != nil)
        #expect(confirmed.recordedIdentity?.rawWitness?.fileSystemID1 != nil)
        #expect(DeviceAccessRecord.schemaVersion > 1)
    }

    @Test("A real descriptor refuses a 211ns challenged mtime before any header byte")
    func sub500NanosecondPreOpenDrift() async throws {
        let directory = try FixtureDirectory("raw-pre-header")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 413))
        let io = SystemSourceIO()
        guard case let .success(metadata) = io.metadata(at: primary),
              let volume = metadata.fingerprint.volumeUUID.value
        else { throw POSIXError(.EIO) }
        let confirmedRaw = try await capturedWitness(at: primary)
        var info = stat()
        guard lstat(primary.path, &info) == 0 else { throw POSIXError(.EIO) }
        let delta = info.st_mtimespec.tv_nsec < 1_000_000_000 - 211 ? 211 : -211
        info.st_mtimespec.tv_nsec += delta
        let fsid = (try #require(confirmedRaw.fileSystemID0), try #require(confirmedRaw.fileSystemID1))
        let challenged = RawSourceIdentity(info, volumeUUID: volume, fileSystemID: fsid)
        #expect(challenged.version == 2 && challenged.isUsable)
        #expect(challenged.fileSystemID0 == confirmedRaw.fileSystemID0)
        #expect(challenged.fileSystemID1 == confirmedRaw.fileSystemID1)
        #expect(challenged.birthSeconds == confirmedRaw.birthSeconds)
        #expect(abs(challenged.modificationNanoseconds - confirmedRaw.modificationNanoseconds) == 211)
        #expect(challenged.modificationSeconds == confirmedRaw.modificationSeconds)
        #expect(challenged.birthNanoseconds == confirmedRaw.birthNanoseconds)
        #expect(challenged.sizeBytes == confirmedRaw.sizeBytes)
        let reads = Counter()
        var gateway = SystemSourceContentIO()
        gateway.readPolicyObserver = { _ in reads.increment() }
        gateway.rawIdentityChallenge = { _ in challenged }
        #expect(throws: DecodeFailure.sourceIdentityMismatch) {
            _ = try gateway.openForDecoding(primary, matching: confirmedRaw)
        }
        #expect(reads.count == 0)
    }

    @Test("A mismatched or invalid mount-root descriptor refuses before any header byte")
    func unusableVolumeRootRefusesBeforeHeader() async throws {
        let directory = try FixtureDirectory("raw-root-refusal")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 415))
        let witness = try await capturedWitness(at: primary)
        let wrongRoot = Darwin.open("/dev", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
        guard wrongRoot >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { _ = Darwin.close(wrongRoot) }
        let notARoot = Darwin.open(primary.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard notARoot >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { _ = Darwin.close(notARoot) }
        for rootDescriptor in [wrongRoot, notARoot] {
            let reads = Counter()
            var gateway = SystemSourceContentIO()
            gateway.volumeRootDescriptor = rootDescriptor
            gateway.readPolicyObserver = { _ in reads.increment() }
            #expect(throws: DecodeFailure.sourceIdentityMismatch) {
                _ = try gateway.openForDecoding(primary, matching: witness)
            }
            #expect(reads.count == 0)
        }
    }

    @Test("A post-open birth-only challenge on the same descriptor refuses publication")
    func birthOnlyPostOpenDrift() async throws {
        let directory = try FixtureDirectory("raw-birth-after-open")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 414))
        let io = SystemSourceIO()
        guard case let .success(metadata) = io.metadata(at: primary),
              let volume = metadata.fingerprint.volumeUUID.value
        else { throw POSIXError(.EIO) }
        let confirmedRaw = try await capturedWitness(at: primary)
        var info = stat()
        guard lstat(primary.path, &info) == 0 else { throw POSIXError(.EIO) }
        info.st_birthtimespec.tv_nsec += info.st_birthtimespec.tv_nsec < 1_000_000_000 - 1 ? 1 : -1
        let fsid = (try #require(confirmedRaw.fileSystemID0), try #require(confirmedRaw.fileSystemID1))
        let challenged = RawSourceIdentity(info, volumeUUID: volume, fileSystemID: fsid)
        #expect(challenged.version == 2 && challenged.isUsable)
        #expect(challenged.fileSystemID0 == confirmedRaw.fileSystemID0)
        #expect(challenged.fileSystemID1 == confirmedRaw.fileSystemID1)
        #expect(challenged.birthSeconds == confirmedRaw.birthSeconds)
        #expect(abs(challenged.birthNanoseconds - confirmedRaw.birthNanoseconds) == 1)
        #expect(challenged.modificationSeconds == confirmedRaw.modificationSeconds)
        #expect(challenged.modificationNanoseconds == confirmedRaw.modificationNanoseconds)
        #expect(challenged.sizeBytes == confirmedRaw.sizeBytes)
        let checks = Counter()
        var gateway = SystemSourceContentIO()
        gateway.rawIdentityChallenge = { observed in
            checks.increment()
            return checks.count == 1 ? observed : challenged
        }
        let reader = try gateway.openForDecoding(primary, matching: confirmedRaw)
        defer { reader.close() }
        #expect(throws: DecodeFailure.sourceChangedDuringDecode) {
            _ = try reader.currentOpenedFileState()
        }
        #expect(checks.count == 2)
    }

    @Test("Old Date-only confirmations remain without an exact witness")
    func dateOnlyRecordDoesNotMintRawIdentity() throws {
        let record = DeviceAccessRecord(
            showID: ShowID(), sourceID: SourceID(),
            recordedIdentity: RecordedIdentity(fingerprint: FileSystemFingerprint(), confirmation: .userConfirmed, recordedAt: .now),
            createdAt: .now
        )
        let data = try JSONEncoder().encode(record)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var identity = try #require(json["recordedIdentity"] as? [String: Any])
        identity.removeValue(forKey: "rawWitness")
        json["recordedIdentity"] = identity
        let legacy = try JSONDecoder().decode(DeviceAccessRecord.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.recordedIdentity?.rawWitness == nil)
    }

    @Test("A version-one raw witness cannot open a selected Primary")
    func versionOneWitnessRefusedBeforeHeader() throws {
        let directory = try FixtureDirectory("raw-v1-refusal")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 416))
        guard case let .success(metadata) = SystemSourceIO().metadata(at: primary) else { throw POSIXError(.EIO) }
        let volume = try #require(metadata.fingerprint.volumeUUID.value)
        var info = stat()
        guard lstat(primary.path, &info) == 0 else { throw POSIXError(.EIO) }
        let old = RawSourceIdentity(info, volumeUUID: volume)
        let legacy = try JSONDecoder().decode(RawSourceIdentity.self, from: JSONEncoder().encode(old))
        #expect(legacy.version == 1 && !legacy.isUsable)
        let reads = Counter()
        var gateway = SystemSourceContentIO()
        gateway.readPolicyObserver = { _ in reads.increment() }
        #expect(throws: DecodeFailure.sourceIdentityMismatch) {
            _ = try gateway.openForDecoding(primary, matching: legacy)
        }
        #expect(reads.count == 0)
    }

    @Test("Appending to an open synthetic Primary changes raw same-file state and cannot finish")
    func postAppendSameFileDriftAbandons() async throws {
        let directory = try FixtureDirectory("raw-post-append")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let original = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 42))
        let primary = try directory.copy(original, as: "selected-primary.wav")
        let fd = Darwin.open(primary.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var beforeInfo = stat()
        guard fstat(fd, &beforeInfo) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let accessSeconds = beforeInfo.st_atimespec.tv_sec
        let accessNanoseconds = beforeInfo.st_atimespec.tv_nsec
        let modifiedSeconds = beforeInfo.st_mtimespec.tv_sec + 2
        let modifiedNanoseconds = beforeInfo.st_mtimespec.tv_nsec
        let appended = Counter()
        let attempt = await runAttempt(
            primary, content: SystemSourceContentIO(), io: SystemSourceIO(), chunkFrames: 4096,
            onAppend: { index in
                guard index == 1 else { return }
                let writer = Darwin.open(primary.path, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
                guard writer >= 0 else { Issue.record("synthetic append open failed: \(errno)"); return }
                defer { Darwin.close(writer) }
                var byte: UInt8 = 0
                guard Darwin.write(writer, &byte, 1) == 1 else { Issue.record("synthetic append failed: \(errno)"); return }
                var times = [
                    timespec(tv_sec: accessSeconds, tv_nsec: accessNanoseconds),
                    timespec(tv_sec: modifiedSeconds, tv_nsec: modifiedNanoseconds),
                ]
                guard utimensat(AT_FDCWD, primary.path, &times, 0) == 0 else {
                    Issue.record("synthetic mtime change failed: \(errno)")
                    return
                }
                appended.increment()
            }
        )
        var afterInfo = stat()
        guard fstat(fd, &afterInfo) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        #expect(appended.count == 1)
        #expect(afterInfo.st_dev == beforeInfo.st_dev && afterInfo.st_ino == beforeInfo.st_ino)
        #expect(afterInfo.st_size == beforeInfo.st_size + 1)
        #expect(afterInfo.st_mtimespec.tv_sec == modifiedSeconds)
        #expect(afterInfo.st_mtimespec.tv_nsec == modifiedNanoseconds)
        #expect(attempt.events.contains("append"))
        #expect(attempt.failure == .sourceChangedDuringDecode)
        expectNothingPublished(attempt)
    }

    @Test("Witness-bound cursor refuses a path replacement before any parser read")
    func cursorRefusesReplacementBeforeParser() async throws {
        let directory = try FixtureDirectory("raw-cursor-swap")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 2
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 2, seed: 420))
        let replacement = try directory.copy(primary, as: "replacement.wav")
        let witness = try await capturedWitness(at: primary)
        let reads = Counter()
        let opens = Counter()
        let bodyCalls = Counter()
        var gateway = SystemSourceContentIO()
        gateway.descriptorOpener = { path in
            opens.increment()
            if Darwin.rename(replacement.path, primary.path) != 0 {
                Issue.record("synthetic replacement failed: \(errno)")
                return -1
            }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        gateway.readPolicyObserver = { _ in reads.increment() }
        let failure = await DecodingCursorTests.failure {
            _ = try await makeDecoder(content: gateway).withWitnessBoundDecodingCursor(
                primary, source: SourceID(), matching: witness
            ) { _ in bodyCalls.increment() }
        }
        #expect(failure == .sourceIdentityMismatch)
        #expect(opens.count == 1)
        #expect(reads.count == 0, "AudioFileOpenWithCallbacks must not get parser bytes")
        #expect(bodyCalls.count == 0)
    }

    @Test("Witness-bound cursor cannot fall back to a gateway without descriptor binding")
    func cursorRefusesUnboundGateway() async throws {
        let directory = try FixtureDirectory("raw-cursor-gateway")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 424))
        let witness = try await capturedWitness(at: primary)
        let script = try ScriptedSource()
        let unbound = ScriptedContentIO(script.script())
        let bodyCalls = Counter()
        let failure = await DecodingCursorTests.failure {
            _ = try await makeDecoder(content: unbound).withWitnessBoundDecodingCursor(
                primary, source: SourceID(), matching: witness
            ) { _ in bodyCalls.increment() }
        }
        #expect(failure == .sourceIdentityMismatch)
        #expect(unbound.record.opens == 0 && unbound.record.reads == 0)
        #expect(bodyCalls.count == 0)
    }

    @Test("Unchanged witness-bound PCM cursor preserves source, channel order and frame bounds")
    func cursorPreservesStereoWindow() async throws {
        let directory = try FixtureDirectory("raw-cursor-stereo")
        let signal = LandmarkSignal(frames: 32_000, channelCount: 2, seed: 421)
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 2
        )
        let primary = try directory.write(spec, signal: signal)
        let witness = try await capturedWitness(at: primary)
        let ledger = SecurityScopeLedger()
        let decoder = makeDecoder(chunkFrames: 4096, ledger: ledger)
        let sourceID = SourceID()
        let (source, channels, audio, position) = try await decoder.withWitnessBoundDecodingCursor(
            primary, source: sourceID, matching: witness
        ) { cursor in
            let audio = try await DecodingCursorTests.collect(cursor)
            return (cursor.interpretation.source, cursor.interpretation.channelCount, audio, await cursor.position)
        }
        #expect(source == sourceID)
        #expect(channels == 2)
        #expect(position == 32_000)
        #expect(audio.channels == signal.channels)
        for channel in 0..<channels {
            #expect(Array(audio.channels[channel][1000..<3000]) == Array(signal.channels[channel][1000..<3000]))
        }
        #expect(ledger.snapshot.openScopes == 0)
    }

    @Test("A same-descriptor mutation after a witness-bound read cannot publish the body result")
    func cursorRejectsPostReadMutation() async throws {
        let directory = try FixtureDirectory("raw-cursor-mutation")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 422))
        chmod(primary.path, 0o644)
        let witness = try await capturedWitness(at: primary)
        let bodyReturned = Counter()
        let failure = await DecodingCursorTests.failure {
            _ = try await makeDecoder().withWitnessBoundDecodingCursor(
                primary, source: SourceID(), matching: witness
            ) { cursor in
                _ = try await cursor.next()
                let fd = Darwin.open(primary.path, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                defer { Darwin.close(fd) }
                var byte: UInt8 = 0
                guard Darwin.write(fd, &byte, 1) == 1 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                bodyReturned.increment()
                return 0
            }
        }
        #expect(failure == .sourceChangedDuringDecode)
        #expect(bodyReturned.count == 1)
    }

    @Test("Cancellation after a witness-bound read cannot publish the body result")
    func cursorRejectsCancellation() async throws {
        let directory = try FixtureDirectory("raw-cursor-cancel")
        let spec = FixtureSpec(
            container: .wave, codec: .linearPCM, sampleFormat: .int(16, bigEndian: false),
            sampleRate: 48_000, channelCount: 1
        )
        let primary = try directory.write(spec, signal: LandmarkSignal(frames: 32_000, channelCount: 1, seed: 423))
        let witness = try await capturedWitness(at: primary)
        let returned = Counter()
        let task = Task {
            await DecodingCursorTests.failure {
                _ = try await makeDecoder().withWitnessBoundDecodingCursor(
                    primary, source: SourceID(), matching: witness
                ) { cursor in
                    _ = try await cursor.next()
                    withUnsafeCurrentTask { $0?.cancel() }
                    returned.increment()
                    return 0
                }
            }
        }
        #expect(await task.value == .canceled)
        #expect(returned.count == 1)
    }
}
