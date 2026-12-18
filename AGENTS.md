# Swift Torrent

This guide applies to the whole repository. Swift Torrent is a sandboxed macOS
app for Apple silicon. The Xcode scheme and Swift module are both `SwiftTorrent`.
The app target uses Swift 6 with strict concurrency checking.

## Versioning and commits

Automatically bump the version once per completed set of app changes. Edit
only the `SwiftTorrent` app target in `SwiftTorrent/SwiftTorrent.xcodeproj/project.xcproj`.
Leave the test targets' versions unchanged.

- **New features** increment the minor component of `MARKETING_VERSION` and
  drop any patch component (`1.1` → `1.2`, `1.1.2` → `1.2`). Use this rule
  when a change includes both features and fixes.
- **Bug fixes and tweaks** increment the patch component of `MARKETING_VERSION`,
  starting at 1 if absent (`1.1` → `1.1.1`, `1.1.1` → `1.1.2`).
- **Every new version** increments `CURRENT_PROJECT_VERSION` by exactly 1.
  Never reset the build number when the minor version changes.

Verify both values in the diff and commit them together in a dedicated Git
commit before finishing the task. Include the new version and build number
in the commit message, for example `Bump version to 1.4 (build 6)`.

## Build and test

Run these commands from the repository root with Xcode selected. The project
includes the native headers and static libraries needed for normal builds.

```sh
xcodebuild -project SwiftTorrent/SwiftTorrent.xcodeproj -scheme SwiftTorrent \
  -configuration Debug -destination 'platform=macOS,arch=arm64' build

xcodebuild -project SwiftTorrent/SwiftTorrent.xcodeproj -scheme SwiftTorrent \
  -destination 'platform=macOS,arch=arm64' test -only-testing:SwiftTorrentTests

python3 SwiftTorrent/Scripts/build_native.py --test-only
```

- Add Swift Testing coverage in `SwiftTorrent/SwiftTorrentTests/` for engine,
  persistence, store, and policy changes. Use temporary state and download
  directories with `localOnly: true` when constructing a test engine.
- For UI changes, omit `-only-testing:SwiftTorrentTests` to include
  `SwiftTorrentUITests` in an interactive macOS session. Keep the
  `-SwiftTorrentUITesting YES` launch argument to isolate transfers.
- For bridge or transfer changes, run the Python command above. It compiles
  and runs `Scripts/LocalTransferTest.mm` against the vendored libraries using
  loopback peers.

## Review guidelines

Review the full diff against the intended base, including tests and project
settings. Trace changed behavior through callers and error paths. For a
review-only request, report findings without editing files or bumping versions.

- Prioritize data loss, crashes, privacy leaks, and transfer regressions.
  Check that untrusted torrent paths cannot escape the destination, cleanup
  never follows symlinks, and deletion failures reach the UI.
- Check actor isolation and task cancellation during restore, polling, and
  shutdown. Verify that checkpoint errors leave polling and ratio enforcement
  active. Check that bridge JSON still decodes into `TransferSnapshot`.
- Check the transfer behavior below and the versioning rules above. Look for
  regression tests that would fail before a fix. Run the relevant checks
  from **Build and test** when feasible.

List findings in descending order of severity. For each, cite the changed
file and line, describe the triggering scenario and impact, and suggest a
fix or regression test. Skip speculative issues and style preferences.
If there are no actionable findings, say so. Summarize checks run and any
remaining coverage gaps.

## Where to make changes

App sources live in `SwiftTorrent/SwiftTorrent/`. Match the existing four-space
indentation and keep responsibilities separated.

- `SwiftTorrentApp.swift` handles app lifecycle and Finder opens.
  `ContentView.swift` renders the UI. Keep observable UI state in the
  `@MainActor` class `TransferStore`.
- `TorrentEngine.swift` defines the `TorrentEngine` protocol and the
  `LibtorrentEngine` actor. Keep bridge access and persistence in the actor.
  Preserve compatibility with existing `transfers.json` records and resume data.
- `TorrentBridge.h` and `TorrentBridge.mm` expose libtorrent to Swift through
  Objective-C++. Keep the ratio decision in the bridge. `RatioPolicy.swift`
  delegates to it.

## Transfer behavior to preserve

- Closing the window keeps transfers running. Quitting checkpoints state.
  Paused and ratio-stopped transfers must stay stopped after relaunch.
- Apply the 1:1 limit only after completion, using lifetime payload bytes.
  Stalled and missing-piece warnings must leave downloads running.
- Give each transfer a unique destination. **Remove Transfer** keeps files.
  **Remove and Delete Files** requires confirmation. Preserve unrelated files,
  folders, and symlinks. Only remove torrent directories that are empty or
  contain just `.DS_Store` after payload deletion.

## Native dependencies

Treat `SwiftTorrent/Vendor/` as generated. Running the Python script without
`--test-only` rebuilds pinned dependencies and replaces vendored files. Follow
`SwiftTorrent/README.txt` for prerequisites and rebuild steps. Keep the script's
`DEFINITIONS` aligned with `GCC_PREPROCESSOR_DEFINITIONS` in
`SwiftTorrent/SwiftTorrent.xcodeproj/project.xcproj`. Review licenses and
`ThirdPartyNotices.txt` when updating dependencies.
