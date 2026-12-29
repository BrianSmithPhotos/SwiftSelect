import Foundation

/// Which photos a process/move action should act on — see docs/SPEC.md §5's four scopes.
public enum ProcessMoveScope {
    case singleAsset(PhotoAsset)
    case captureSet(CaptureSet)
    /// The grid's manual multi-selection (docs/SPEC.md §1), expanded to full capture-group
    /// membership — see `SourceBrowserViewModel.manualSelectionAssets`/`SelectionScope`.
    case manualSelection([PhotoAsset])
    /// `excludingPaths` holds files already processed, so running a session again after adding shots
    /// copies only the new ones rather than writing `_1` duplicates. Per file, not per set: a set
    /// that is only partly processed still gets its remaining members.
    case session([CaptureSet], excludingPaths: Set<String> = [])

    /// Flattens the scope to the concrete list of assets a process/move action should copy.
    public var assets: [PhotoAsset] {
        switch self {
        case .singleAsset(let asset):
            return [asset]
        case .captureSet(let captureSet):
            return captureSet.members
        case .manualSelection(let assets):
            return assets
        case .session(let captureSets, let excludedPaths):
            return captureSets.flatMap(\.members).filter { !excludedPaths.contains($0.url.path) }
        }
    }
}
