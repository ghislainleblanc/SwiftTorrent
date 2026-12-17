Swift Torrent

Build and run the SwiftTorrent scheme in Xcode. Native static libraries and
their headers are included in Vendor; no Homebrew installation or separate
torrent service is needed to run the app. The existing macOS deployment target
and signing team are retained.

Drop one or more .torrent files onto the window, or choose Add Torrent (Cmd-O).
All payload files download into a unique Torrent-<hash> subfolder in Downloads.
The original .torrent can be moved or deleted after import. Remove Transfer
keeps downloaded files. Use Remove and Delete Files in the transfer menu to
permanently delete that torrent's downloaded files after confirming. Swift Torrent
removes the torrent's folder and its subfolders when they're empty or contain
only Finder's .DS_Store file. It keeps unrelated files and folders.

Closing the window keeps transfers running. Quitting stops them. Active
transfers resume on the next launch and paused transfers stay paused.

An active download shows Stalled after 30 seconds without receiving file data.
It keeps trying and the warning clears as soon as data starts arriving again.
If connected peers lack some of the pieces you need for a full minute, a
separate warning shows how many are missing. The download keeps running, and
the warning clears when peers can supply all remaining pieces or disconnect.

Each verified, completed torrent seeds until its lifetime uploaded payload
bytes reach its lifetime downloaded payload bytes. Protocol overhead is
excluded. Uploading during downloading is allowed; reaching 1:1 early never
interrupts downloading. The ratio is checked every second, so data already
in flight can cause a small overshoot. Ratio-stopped transfers cannot be
resumed past the fixed limit. Progress and counters are checkpointed every
10 seconds and on orderly quit; damaged resume data triggers a file recheck.

Supported: v1/v2/hybrid .torrent metadata, multi-file downloads, HTTP/HTTPS/UDP
trackers, DHT, and peer exchange, with private-torrent restrictions enforced by
libtorrent. Symbolic-link payload entries are rejected. Magnet links, selective
downloads, configurable destinations, and a background daemon are not included.

Tests

Use Product > Test in Xcode for Swift Testing unit tests and XCUIAutomation
tests. UI tests use isolated temporary state and local-only networking.
Run the real local transfer and ratio-stop fixture without public trackers:

    python3 Scripts/build_native.py --test-only

Rebuilding dependencies

Requires Xcode command-line tools, Python 3, Perl, make, and CMake 3.30 or newer.
The normal Xcode app build does not run this script or download dependencies.

    python3 Scripts/build_native.py

The script verifies pinned source SHA-256 checksums, builds arm64 and x86_64
static libraries, merges them with lipo, copies licenses, trims Boost headers
to the bridge's compiler dependencies, and runs the local integration fixture.
Override CMAKE for a nonstandard CMake path, SWIFTTORRENT_NATIVE_CACHE for the
temporary build/cache directory, and SWIFTTORRENT_BUILD_JOBS for parallelism.
Updating native includes requires rerunning the script if additional Boost
headers become necessary. Keep its compiler definitions in sync with the app's
GCC_PREPROCESSOR_DEFINITIONS build setting.

Pinned dependencies: libtorrent 2.1.3 (BSD), Boost 1.87.0 (Boost Software
License), OpenSSL 3.5.10 (Apache 2.0). Source URLs and checksums are in the build
script. License texts are in Vendor/licenses and bundled ThirdPartyNotices.txt.
