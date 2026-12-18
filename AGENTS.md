# Swift Torrent

This guide applies to the whole repository. Swift Torrent is a sandboxed macOS
app for Apple silicon. The Xcode scheme and Swift module are both `SwiftTorrent`.
The app target uses Swift 6 with strict concurrency checking.

## Versioning and commits

**Never create or amend a commit without the user's explicit approval for
that commit.** Requests to implement, fix, review, or test changes do not
authorize a commit. Leave changes uncommitted until the user decides.

Bump the version and build number exactly once per Git commit that changes
the app. Include both values in the same commit as the app changes. Never
create a separate version-only commit. Skip the bump for commits that only
change documentation, instructions, tests, or development tooling.

Use the commit's parent as the baseline. Multiple fixes, follow-up requests,
and amendments to the same commit share one bump. If the bump is already
present, reuse it. If the scope changes, recompute it from the same baseline.
Edit only the `SwiftTorrent` app target in
`SwiftTorrent/SwiftTorrent.xcodeproj/project.xcproj`. Leave the test targets'
versions unchanged.

- **New features** increment the minor component of `MARKETING_VERSION` and
  drop any patch component (`1.1` → `1.2`, `1.1.2` → `1.2`). Use this rule
  when a change includes both features and fixes.
- **Bug fixes and tweaks** increment the patch component of `MARKETING_VERSION`,
  starting at 1 if absent (`1.1` → `1.1.1`, `1.1.1` → `1.1.2`).
- **Every new version** increments `CURRENT_PROJECT_VERSION` by exactly 1.
  Never reset the build number when the minor version changes.

Verify both values in the diff against the parent before committing. Describe
the app changes and include the version and build number in the commit
message, for example `Fix transfer recovery in 1.3.2 (build 6)`.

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

Review code from the perspective of a senior
Apple platform engineer.

### Workflow

1. Identify the files and changes under review.
2. Read surrounding code to understand context.
3. Identify concrete defects and regression risks.
4. Categorize findings by severity.
5. Suggest minimal corrections.

### Memory Management

- Identify retain cycles.
- Trace closure ownership before recommending weak self.
- Check notification observer lifetimes.
- Check task and subscription lifetimes.

### Concurrency

- Check actor isolation.
- Identify potential data races.
- Verify Sendable requirements.
- Check cancellation handling.
- Identify blocking operations on the main actor.

### Architecture

- Respect the existing architectural pattern.
- Identify unnecessary coupling.
- Check separation of responsibilities.
- Identify unnecessary abstractions.

### Output Format

For each finding provide:

- Severity (Critical, High, Medium, Low)
- File and line number
- Description
- Potential consequence
- Suggested correction
- Corrected code when appropriate

### Constraints

- Do not modify source code unless explicitly requested.
- Avoid reporting personal stylistic preferences as defects.
- Distinguish confirmed bugs from potential risks.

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
