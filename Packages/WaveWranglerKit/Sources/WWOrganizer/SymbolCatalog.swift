import Foundation

/// Every SF Symbol name the organizer UI uses, for the A-01 symbol-resolution check.
public enum SymbolCatalog {
    public static var all: Set<String> {
        var names: Set<String> = [
            // Library sidebar and window
            "books.vertical", "clock", "exclamationmark.triangle", "rectangle.stack", "plus",
            // Show window
            "music.mic", "info.circle", "lock.fill", "sidebar.left", "sidebar.right", "waveform.path", "folder",
            // Alignment states
            "flag.checkered", "checkmark.seal", "waveform.circle", "hand.point.up.braille",
            "antenna.radiowaves.left.and.right", "arrow.triangle.branch", "bolt.slash",
            "questionmark.circle", "arrow.up.and.down.and.arrow.left.and.right", "xmark.octagon",
            "arrow.right.circle",
            // Settings
            "gearshape",
        ]
        names.formUnion(SettingsPane.allCases.map(\.symbolName))
        let date = Date(timeIntervalSince1970: 0)
        let saveStates: [DocumentSaveState] = [
            .checking, .unknown(reason: "x"), .saved(at: date, folderDisplayName: nil), .edited, .saving(cancellable: true),
            .notConfirmed, .conflict(changedAt: nil), .locationUnavailable, .diskFull(volumeName: "x"),
            .failed(reason: "x"), .canceled, .recovered(incompleteSaveAt: nil, openedVersionAt: nil),
            .readOnlyNewerFormat, .readOnlyDamaged, .updateNeeded, .updatingFormat, .updateFailed, .readOnlyLocation,
            .readOnly(reason: "x"),
        ]
        for state in saveStates {
            for autosave in [true, false] {
                let presentation = SaveStatusPresentation(DocumentSaveStatus(state: state, autosaveEnabled: autosave), showName: "x")
                if let symbol = presentation.symbolName { names.insert(symbol) }
            }
        }
        let entryStates: [LibraryEntryState] = [
            .checking, .available, .notFound(folderDisplayName: nil), .needsPermission, .locationUnavailable,
            .newerFormat, .damaged, .outOfDate, .recordedUnavailable(note: "x"), .identityCollision(otherLocationDisplayName: nil), .locationUnknown,
        ]
        for state in entryStates {
            if let symbol = LibraryEntryStatePresentation(state, showName: "x").symbolName { names.insert(symbol) }
        }
        for state in [LibraryLevelState.unreachable(folderDisplayName: "x", pendingChanges: 1), .needsPermission(pendingChanges: 0), .conflict, .newerFormat(folderDisplayName: "x"), .damaged] {
            if let presentation = LibraryLevelPresentation(state) { names.insert(presentation.symbolName) }
        }
        for state in [EditCheckpointOfferState.restore(createdAt: date), .olderRevision(createdAt: date), .anotherSession(createdAt: date),
                      .unscoped(createdAt: date), .unusable(damaged: 1, newerFormat: 1)] {
            names.insert(EditCheckpointOfferPresentation(state, showName: "x").symbolName)
        }
        return names
    }
}
