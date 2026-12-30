# Persistence and source access

The portable show records user work, not permission to read recordings.
Device-local grants and observations are separate; derived assets are
rebuildable. Originals remain immutable throughout import, editing and export.

## Canonical formats and migration

The current show schema is **18**, library schema **2**
(`WWCore/ShowDocumentModel.swift`). Show additions include the mixer (9),
supplemental audio (10), production bounds (11), rack positions (12),
speaker mutes (13), publication metadata/artwork (14), and scoped filler-word
configuration with captured detection vocabulary (15), and show-owned mixer
preset banks and defaults (16), filler phrase vocabularies and provenance (17),
and flexible phrase detections with intervening punctuation (18).
Schema 14–17 packages require a consented
upgrade with an exact-byte backup; upgrading does not invent presets or defaults.
Embedded time-map format changes require a show schema bump too.

Library envelopes contain `checksum`, `format`, `payload`, `publicationID`,
`revision` and `schemaVersion`. SHA-256 covers canonical sorted payload bytes;
it detects integrity failure, not authenticity. A revision orders publications
but does not prove identity: conflict detection compares the exact opened base,
publication ID and checksum.
Supported library envelopes refuse unrecognized root fields instead of silently
dropping them on publication; this includes the supported schema-1 migration.
Unknown-newer admission still precedes this shape check.

Unknown-newer envelope and embedded schemas are refused before version-specific
payload/checksum interpretation. Do not treat them as damaged files, downsave
them, or rewrite recovery/derived state on refusal.

Show model schema 14 is the supported container baseline. Pre-container JSON
shows and their schema 1-13 migrations are retired; they are not decoded or
offered for conversion. The library's independent schema migration remains.
Schema-14 packages open as read-only previews and require explicit **Update**
before editing. Migration preserves existing reviews and leaves show/speaker
word overrides absent (inheriting app defaults); it never rescans transcripts.
Both supported package storage versions retain exact original backup bytes.
Older supported recovery checkpoints remain available through the same strict,
read-only migration preview; unknown fields or newer schemas still refuse.

For every future package/model schema bump, register an explicit step in
`ShowCatalogMigration` and update version admission in `ShowPackage`. Refuse
unknown-newer versions before interpreting their content. Retain exact-byte,
nonoverwriting backups, recheck the consented base and publish through
`DocumentMigrator` and the ordinary verified protocol. Test against independent
previous-version fixtures and expectations, including cancellation, failures,
recovery and unsupported-version refusal. Never invent user decisions or grants.

### Show packages

New `.wwshow` documents use `com.brandonmartinez.wavewrangler.show-package`,
conforming to `com.apple.package`, not JSON. This is the only registered/openable
show type; the retired JSON UTI is no longer declared. Native package storage version **2** is independent of model schema
15. `Manifest.json` indexes `Components/<SHA256>` files: a catalog without
episodes, one component per episode, and original binary artwork. JSON
components use bounded LZFSE only when smaller; artwork stays uncompressed.
Historical transcripts, individual word IDs and review provenance remain intact.
The indexed catalog contains complete ordered episode summaries and global identity/reference
inventories. Native open does not decode episode transcripts. Editors pin shared episode
revisions; loading, failure and deletion are distinct states. An explicit load validates
strict episode JSON, summary parity, domain values and embedded maps before use.

The manifest records model/package versions, publication identity, canonical
index checksum and component encodings/uncompressed lengths. Readers inspect
the frozen version header before opening any components, reject unknown content,
verify all stored component digests/bounds and the complete index, then validate
episode semantics on demand. Untouched components are preserved exactly, not
replaced with empty values; an opaque, hash-valid but semantically invalid episode
fails visibly when opened. Catalog-only save does not certify its deferred semantics.
Known recording media observations must have valid duration, channel count and
sample rate, just like supplemental media. Unknown facts remain valid. Invalid
previously accepted facts now refuse canonical encoding or explicit episode load;
the reader does not repair measurements or open audio to invent replacements.
Version-1 compatibility readers validate the complete reconstructed model/checksum.
Reads reject links and nonregular children through read-only,
directory-relative descriptors. Limits are 64 MiB per component, 10,000 episodes
and 512 MiB for either the framed snapshot or total expanded content.

`ShowCatalog` owns immutable device-local backing files. Captured drafts retain
all slots and serialize only changed resident episodes; routine catalog or
single-episode edits never decode/re-encode unvisited episodes. Undo retains
logical revision handles, not permanently resident transcript graphs. Unpinned
revisions are archived on the shared serial persistence lane and evicted;
at most four unarchived historical/unpinned revisions are admitted before
edits visibly wait for archival. Current pinned episodes remain resident across
windows. Backing storage has a shared process-wide 1 GiB admission limit.
Closing cancels residency work and drains the shared persistence lane.
Cleanup readiness invalidation clears both its live plan/identities and its
verified-input cache marker. Re-admitting the same episode after migration,
reload or Undo must rebuild the plan and reverify current source access; equal
persisted inputs alone never restore a live verification grant.

These are decoded-working-set bounds, not constant total process memory:
summaries scale with episode/source counts, each open editor demands its episode,
and active jobs may retain their admitted snapshots. Reads/publications still
materialize complete encoded snapshots; native `FileWrapper` caches and exact
recovery checkpoints also scale with stored package size. Explicit migrations
and exceptional damaged-document recovery can materialize the complete model.
Restoring an unsaved checkpoint is a complete-catalog replacement: its episode
membership and order are authoritative, including deletion of unloaded episodes.
It remains one named Undo/Redo step with the ordinary native replacement barriers;
resident-scoped edits still preserve every untouched stored slot.

Publication/recovery uses a deterministic internal snapshot containing the exact
manifest and stored component bytes. Its fingerprint distinguishes even
semantically identical but externally rewritten manifests. Recovery snapshots
remain single device-local files; they are not user-facing show packages.
Native saves retain unchanged `FileWrapper` children while using stock AppKit
safe replacement and the same independent read-back check. Wrapper reuse keeps
unchanged components distinguishable, but atomic writes may still replace their
inodes. It does not establish reduced physical writes or network transfer.

Version-1 package shows require the existing explicit **Update** consent.
The storage-only migration preserves the complete payload, keeps exact original
bytes locally, rechecks the originally opened base, and publishes a package at
the same URL with the next revision. Flat files are refused unchanged, with no
pre-container migration step or backup publication.

### Provider evaluation

A local verified save is not proof of remote recovery, cross-device integrity,
efficient network transfer or distributed conflict safety. Apple's archived
[iCloud document guidance](https://developer.apple.com/library/archive/documentation/General/Conceptual/iCloudDesignGuide/Chapters/DesigningForDocumentsIniCloud.html)
recommends package factoring and changed-element transfer.
[OneDrive's macOS File Provider design](https://techcommunity.microsoft.com/blog/onedriveblog/inside-the-new-files-on-demand-experience-on-macos/3058922)
describes recognized packages as one cloud file with hidden `.pkgf` storage;
do not infer independently synced children or transactional remote edits.
[Dropbox packages](https://help.dropbox.com/create-upload/package-files) have
File Provider flattening, compatible-client and web-download limitations.
Dropbox and Google Drive are potentially supported, untested; Google's
[File Provider guidance](https://support.google.com/drive/answer/12178485?hl=en)
does not establish a package-specific contract.

The headless probe supports explicitly authorized, generated-only trials:

```sh
wwpersist-probe package-trial --file /authorized/test/NEW_DIRECTORY \
  --recovery /local/private/recovery
```

It refuses an existing trial directory, creates generated transcripts/history
and artwork, verifies a package roundtrip and a catalog-only FileWrapper save,
and reports sizes, unchanged bytes/wrapper identity/inodes and optional provider
metadata separately. `isUploaded` is provider-reported status, not a remote
read-back. Verify `isUbiquitousItem` rather than assuming a Documents folder is
iCloud-managed. Do not run these commands against unapproved cloud locations.

The pre-container `package-convert` command is retired. Keep private trial
evidence and document contents outside Git; generated local trials do not
authorize hosted/UI execution on a physical host.

## Verified publication and recovery

Publication validates the candidate and retained prior, coordinates against the
exact base, stages/flushes/verifies bytes, replaces the destination, then
independently reads it back. Library acknowledgment and rebuildable indexes
follow successful document publication. A postreplacement failure or uncertain
acknowledgment is not a verified Saved state.

For an opened, writable show still at its last read or verified URL, native Save
enters AppKit's delegate-based URL save directly. That entry still commits registered editors,
serializes native activities, presents errors and replies to the original
delegate, then uses the existing capture barrier and verified publisher.
The publisher's coordinated exact-byte check replaces the higher-level
timestamp/delete preflight: provider metadata touches and identical-byte
replacements are not conflicts; different or missing destination bytes are
refused, with the draft still dirty; conflicts detected by the publisher also
retain the encoded candidate. Presenter moves,
including moves into the Trash, retain the stock native entry when the URL
changes; relocation never changes the expected saved bytes. Untitled, locked,
viewing-mode and baseless documents also retain the stock native entry.
With autosave in place enabled, AppKit also performs a native versioning
preflight inside the URL save. Immediately before that entry, an in-place save
at the same verified URL refreshes `fileModificationDate` from filesystem
metadata, never from the wall clock. This native heuristic is not publication
authority: it does not change the captured expected fingerprint, adopt bytes or
mark the document Saved. Metadata lookup failures are reported through the
ordinary failed-save path. On failure, the prior native date is restored only
if the document still has that URL and the date still matches this attempt.
Save As, relocation and autosave-off behavior do not use this refresh.
Native version preservation and the synchronous pre-captured autosave entry
remain intact. No overwrite override or extra main-thread package-content read
is used.

The document retains its latest save failure for the save-status **Details**
action, including typed publication diagnostics and a bounded NSError cause
chain. All windows use that same owner; a verified adopted save clears the
failure. Showing diagnostics neither retries publication nor overrides saving
safety or exact-base conflict checks.

Recovery is device-local: validated prior publications (last three),
unpublished edit checkpoints, conflicts and migration backups have distinct
roles. Native edit checkpoints are scoped by logical ID and local file identity
(volume, file identifier, and creation time), so a same-volume rename preserves
recovery. When a file is replaced at the same location, its predecessor's
checkpoints can still be opened as separate copies. Without file identity,
matching uses the resolved location and cannot track a move; untitled shows use
their unique logical ID. Saving or discarding a Finder copy cannot remove
another copy's active checkpoints. Unscoped legacy checkpoints also remain
available as separate-copy offers; they are not restored in place.
These records are not cross-device backup guarantees. A damaged
document may offer a complete validated untitled recovery copy; do not merge
fragments, silently overwrite the original, or discard unknown-newer bytes.
An edit checkpoint cannot claim the document's URL was saved.

A Duplicate gets a new `ShowID` and keeps every ordered catalog slot without
sharing mutable residency. A Finder copy keeps the ID and must expose the
collision rather than silently merging histories or grants. Library Locate
verifies identity before displaying or linking the chosen show. Library location
changes use the pending journal and copy/verify/switch protocol, not a path
preference change before the new copy is known durable.

## Shared document, Undo and native state

`ShowDocumentStore.apply(_:coalescing:_:)` is the canonical edit boundary.
Apply a validated transformation to the live value, with a named Undo action;
do not replace unrelated later edits with a captured old model.
All windows for a show share the store, dirty/save state and Undo manager.
Episode-bound windows do not retarget on deletion or failed restoration.

Native Audio Units are not ordinary value properties. Before Save/autosave,
Undo/Redo, close or incompatible replacement, capture authoritative full state
from the current loaded chain. A stale/failed capture aborts visibly, rather
than saving defaults or dropping edits. Undo/close suspend and drain native
observers and dismiss stale parameter editors. State observers may cache a
candidate, but a document barrier always obtains a fresh capture.

Capture before entering AppKit's autosave file-access context. Nested saves
reuse that capture; idle pre-captured saves start synchronously. Native capture
and overlapping publication defer correctly, busy implicit autosaves reschedule
instead of accumulating a backlog, and the save queue must not retain a mixer
edit transaction while awaiting publication. Later edits remain dirty even when
an older captured candidate verifies.

### Responsive saving

Balance user experience, actual and perceived performance, and write safety.
Routine saving must not interrupt repeated cuts or other edits; even a
one-second UI stall impedes editing. Prefer non-UI-bound work, not a longer
autosave delay or a premature Saved indicator. Narrowly scoped blocking remains
appropriate when needed to preserve native state, safely replace document
identity or finish recovery cleanup before closing.

After native capture, `ShowDocument` takes an immutable value snapshot and
enters `super.save` synchronously. AppKit's writing callback explicitly calls
`unblockUserInteraction()` **before** encoding or waiting for the app-wide
persistence lane. Merely enabling asynchronous writing does not release the
UI. Worker code uses captured inputs and synchronized candidate/receipt storage,
never live main-actor model or status. Both `data(ofType:)` and
`fileWrapper(ofType:)` are explicitly nonisolated because AppKit invokes them on
its writing worker. They use only the encoded captured candidate and synchronized
wrapper cache there; without a snapshot, background calls throw
instead of reading the live model. Direct main-actor serialization remains
available outside a save. Keep stock `super.writeSafely`,
`AlreadyCoordinated`, exact-base conflict checks and independent read-back.
AppKit's external-change sheet keeps its native Save/Don't Save choices; Save
does not bypass the exact-base refusal. A wrapped native error can take the
explicit Not saved/Couldn't save presentation rather than the typed Conflict
state. Failed-save close retains the copy/Don't Save/Cancel policy; Cancel
publishes nothing and Save As must leave the other writer's bytes/model intact.
Capture AppKit's change-count token with the model snapshot. With autosave off,
AppKit may clear all changes at completion rather than apply its asynchronous
token; apply the captured token instead when later edits remain. Preserve the
individual Undo/Redo steps, not just an extra dirty flag. A verified older
snapshot must not clear those edits or acknowledge their title as saved.
Keep test viewing-mode overrides in the app-owned editing policy, not an
actor-isolated override of AppKit's getter: its versioning workers call that
getter off the main thread.

Presentation uses the captured location and conservatively unsaved model state
during writing, rather than AppKit file-relative getters that may wait for file
access. Those display values are not source-binding or publication authority.
Save a Copy Elsewhere remains synchronous while adopting a new logical show
identity and replacing Undo history, so late edits cannot be overwritten.

One shared lane serializes publication, background checkpoint encoding/writing,
setting records aside on open, and automatic recovery cleanup. Checkpoints allow
at most one in-flight snapshot per document and defer during publication; late
status updates check model generation, base, ownership and close state.
Close drains queued recovery work before returning. Don't Save then finishes
discarding checkpoints, preventing a late write or immediate termination from
resurrecting discarded recovery; a cleanup failure visibly refuses close.
Explicit recovery review and uncertain-save reconciliation retain their safety
checks.
Confirmed checkpoint Discard captures only the offered record and runs on that
lane. Deletion failure is presented before reassessing the current offer; a later
offer is not included in the original deletion.

Do not open an Undo group across an await. Async work needs exact generations
and identity/slot currency, including equal-byte Undo/restore ABA. Auxiliary
mixer/review windows reuse the same native owner and document history.

## Metadata, permission and content

Supplemental clip reuse and playback ignore historical creation-date changes
when the other saved identity fields match. A valid bookmark can follow that
file to its current location. This does not relax recording alignment or
transcript identity, cloud residency, exact live descriptor witnesses, or
format and clip-frame checks. A historical fingerprint is never used in place
of a current witness.

Source state distinguishes unknown, missing, changed, denied, unverified,
residency, transfer and physical identity. A path, filename, bookmark, sample
geometry or saved witness is never sufficient authorization.

Metadata-only review performs no content/header/hash/decode/preview work and
does not download a dataless file. Explicit Import Review confirms identities
and captures the raw witness before permission publication. Open, restore,
background validation and derived-cache hits must not upgrade permission.
Availability OFF must remain a zero-content-work path.

`WWSources.SourceIO` owns metadata/bookmarks/scopes and an explicit provider
request seam. Every sample/header read goes through `WWDecode.SourceDecoder`.
Only package-access `WWDecode/SystemSourceContentIO.swift` opens original
content: `O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK`, verified with
`fcntl(F_GETFL)`. AudioFile callbacks use witnessed `pread`, with no write or
set-size callbacks. Reject dataless content and disable materialization around
open and each content read; do not use a check-then-decode alternate API.

The gateway keeps complete current raw witnesses, measured format and access/
source mutation generations. Revalidate them on reads and cache hits.
Persistent cleanup identity can reuse a confirmed recorded witness where every
persistent identity field matches even after a remount changes device/fsid;
this narrow continuity rule never weakens the live gateway's exact witness.

Never write, rename, move, replace or delete an original. Never substitute a
same-name file or infer an unknown channel. Device access records are keyed by
`(ShowID, SourceID)` and are not portable document content.

Built-in access stores expose `DeviceAccessRevisionStore` for cheap mutation
detection without decoding permission JSON. A revision is not a grant or an
admission cache. Export compares frozen relevant `DeviceAccessSnapshot` values
when the shared revision changes, preserving unrelated-show edits while refusing
revoke/restore ABA. Actual source reads and export publication still require
full current admission checks; see [export](export-codecs.md#frozen-production-jobs).

The file store rereads the local ledger for every lookup. It retains at most
one decoded snapshot for a ledger of up to 16 MiB and reuses it only for
byte-identical reads, not timestamps or a timeout. A write invalidates the
snapshot; missing, unreadable, corrupt and newer ledgers still refuse as before.

Playback batches relevant snapshots into one ledger read per check. An
explicit Play admits sources afresh; a new window checks access and the
current path against its raw witness, including when reusing aligned audio.
The startup reserve is checked again before output. Export does not inherit
playback admission.

During playback `WWDecode` can watch up to 128 read-only descriptors across
the process. File changes, access-store mutations, app activation and wake
request a full recheck. Notifications may coalesce or be lost; they never
prove identity. A 250 ms tick checks access generations and applicable timing,
plus current path witnesses for inputs without a watcher. A 15-second sweep
rechecks bookmarks, paths and formats even during a fully cached loop.
Stop, completion and failure retire the session and its observers. No file
observation or source access starts merely because a show opened.

Bookmark refresh and relink inverse use `DeviceAccessConditionalStore` snapshots.
Both built-in stores compare exact record/generation and store identity atomically
within their actor; this is not cross-process compare-and-swap. Legacy nil
generations compare exact records, and every new write issues a generation to
reject write/remove/restore ABA. Unsupported stores refuse these writes.
Per-source refresh tokens prevent superseded evaluations from publishing either
observations or failures. None of this authorizes source-content reads.

A failed relink inverse retains its receipt, reports that the relink remains
applied, removes invalid Redo and reoffers named Undo. Registering that retry can
clear existing Redo history. An intervening grant mutation refuses rather than
overwriting it; retry is useful for a cleared store fault, not authority to restore
over a newer relink. Missing-key insertion guarantees current absence, not
absence-key ABA protection.

`ForbiddenAPITests` recursively scans package modules and app code for alternate
content readers. Memory-only PCM conversion in `WWDecode/PCMResampling.swift`
and `WWSpeech/LocalWhisper.swift` is not an alternate file-opening entitlement.
Preserve the scan when adding a module.

## Import and derived lifecycle

Recording algorithms use `Episode.alignmentSources`; `Episode.sources` also
contains supplemental assets. Assets cannot silently acquire recorder groups,
Primary/Backup assignments, ASR or recording-input-gain roles.

Supplemental imports first qualify all candidates, then make one canonical
transaction. Pending authority is opaque and engine-bound; canonical publication
precedes conditional atomic adoption of owned access records. Failure after
publication leaves blocked, repairable references and a visible error, not a
claimed rollback or successful import. Physical matches with recording-purpose
sources block asset reuse. See [program timeline](program-timeline.md).

Derived cache roots must not be in/contain source folders or cloud-backed
locations. Keys include every applicable source identity, format interpretation,
map content/revision and recipe dependency. Publish only after a same-turn
currency check. Shut down and join `DerivedJobCoordinator`/pipeline work before
releasing source access; late results must not resurrect access or state.
Cache corruption may trigger a visible rebuild, never source substitution.

Changing the interpretation of identical source bytes requires
`formatInterpretationVersion` and dependent recipe/key updates.
Maintained decoder pins do not inherit historical freeze qualification;
see [test support](../../test-support/README.md).

## Public metadata and artwork

Show defaults and episode per-field overrides are canonical. `nil` inherits,
empty text omits, and `false` is an explicit Boolean override.
`PublicationArtworkSelection.none` means omit, unlike `Optional.none`.
Public descriptions never come from private Notes or file paths.

Portable artwork retains original verified JPEG/PNG bytes, schema 1, at most
10 MiB and dimensions 1-4096 pixels, one complete image. The native artwork
picker is a separate grant; audio authorization does not cover it and no
network fetch is implied. Export has a smaller artwork limit and per-format
omission consent; see [export codecs](export-codecs.md).
