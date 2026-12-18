#import "TorrentBridge.h"
#include <libtorrent/session.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/hex.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>
#include <fstream>
#include <thread>

@interface TorrentBridge (IntegrationTesting)
- (void)connectLocalPeer:(NSString *)identifier port:(int)port;
- (void)requestUnchangedCheckpoint:(NSString *)identifier;
- (NSData *)snapshotsAt:(std::chrono::steady_clock::time_point)now;
@end

static NSDictionary *snapshot(TorrentBridge *bridge, std::chrono::steady_clock::time_point now) {
    NSArray *rows = [NSJSONSerialization JSONObjectWithData:[bridge snapshotsAt:now] options:0 error:nil];
    return rows.firstObject;
}

static bool shutdownBridge(TorrentBridge *bridge) {
    NSString *failure = [bridge checkpointForShutdown];
    [bridge close];
    if (failure) NSLog(@"Checkpoint failed: %@", failure);
    return failure == nil;
}

static bool checkStall(TorrentBridge *bridge, NSString *identifier) {
    // Advance the polling clock while the torrent has no peers.
    auto start = std::chrono::steady_clock::now() - std::chrono::seconds(210);
    auto statusAt = [&](int seconds) -> NSString * {
        return snapshot(bridge, start + std::chrono::seconds(seconds))[@"status"];
    };
    for (int i = 0; i < 100 && ![statusAt(0) isEqual:@"Downloading"]; ++i)
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    if (![statusAt(29) isEqual:@"Downloading"] || ![statusAt(30) isEqual:@"Stalled"]) return false;
    [bridge setPaused:YES identifier:identifier];
    if (![statusAt(60) isEqual:@"Paused"]) return false;
    [bridge setPaused:NO identifier:identifier];
    return [statusAt(90) isEqual:@"Downloading"] && [statusAt(119) isEqual:@"Downloading"]
        && [statusAt(120) isEqual:@"Stalled"]
        && [snapshot(bridge, start + std::chrono::seconds(150))[@"unavailablePieces"] intValue] == 0;
}

static bool checkMagnet(libtorrent::session &seedSession, NSString *root, bool withLink) {
    namespace lt = libtorrent;
    auto files = NSFileManager.defaultManager;
    NSString *base = [root stringByAppendingPathComponent:withLink ? @"linked" : @"regular"];
    NSString *seed = [base stringByAppendingPathComponent:@"seed"];
    NSString *download = [base stringByAppendingPathComponent:@"download"];
    NSString *resume = [base stringByAppendingPathComponent:@"resume"];
    [files createDirectoryAtPath:[seed stringByAppendingPathComponent:@"book"]
        withIntermediateDirectories:YES attributes:nil error:nil];
    [files createDirectoryAtPath:download withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *payload = [NSMutableData dataWithLength:65536];
    [payload writeToFile:[seed stringByAppendingPathComponent:@"book/file"] atomically:YES];
    std::vector<lt::create_file_entry> entries{lt::create_file_entry("book/file", payload.length)};
    if (withLink) entries.emplace_back("book/link", 0, lt::file_storage::flag_symlink, 0, "file");
    // The valid magnet supplies only the v1 hash of a hybrid torrent.
    lt::create_torrent torrent(entries, 16384, withLink
        ? lt::create_torrent::symlinks | lt::create_torrent::v1_only : lt::create_flags_t{});
    lt::set_piece_hashes(torrent, seed.UTF8String);
    std::vector<char> encoded;
    lt::bencode(std::back_inserter(encoded), torrent.generate());
    auto params = lt::load_torrent_buffer(encoded);
    params.save_path = seed.UTF8String;
    params.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::auto_managed);
    auto seedHandle = seedSession.add_torrent(params);
    auto hash = params.ti->info_hashes().v1;
    auto uri = "magnet:?xt=urn:btih:" + lt::aux::to_hex({hash.data(), hash.size()});
    NSData *magnet = [NSData dataWithBytes:uri.data() length:uri.size()];
    TorrentBridge *bridge = [[TorrentBridge alloc] initWithLocalOnly:YES];
    NSError *error = nil;
    NSString *identifier = [bridge add:magnet destination:download resumePath:resume
        paused:NO uploaded:0 downloaded:0 error:&error];
    NSDictionary *row = nil;
    for (int i = 0; identifier && i < 200; ++i) {
        if (i % 20 == 0) [bridge connectLocalPeer:identifier port:seedSession.listen_port()];
        row = snapshot(bridge, std::chrono::steady_clock::now());
        if ([row[@"error"] length] || [row[@"status"] isEqual:@"Seeding"]) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    // Quit on the first completed snapshot, before the next lifetime stats tick.
    if (!shutdownBridge(bridge)) return false;
    seedSession.remove_torrent(seedHandle);
    bridge = [[TorrentBridge alloc] initWithLocalOnly:YES];
    bool passed;
    if (withLink) {
        // A resume file from an earlier version must undergo the same checks.
        params.info_hashes = params.ti->info_hashes();
        auto bytes = lt::write_resume_data_buf(params);
        [[NSData dataWithBytes:bytes.data() length:bytes.size()] writeToFile:resume atomically:YES];
        auto restored = [bridge add:magnet destination:download resumePath:resume
            paused:NO uploaded:0 downloaded:0 error:&error];
        passed = [row[@"error"] containsString:@"Symbolic links"] && ![row[@"canDeleteFiles"] boolValue] && !restored
            && [error.localizedDescription containsString:@"Symbolic links"]
            && ![files fileExistsAtPath:[download stringByAppendingPathComponent:@"book"]];
    } else {
        if (!params.ti->info_hashes().has_v2()) return false;
        // The same v1 with a conflicting v2 must not load the saved data.
        auto mismatch = uri + "&xt=urn:btmh:1220" + std::string(64, '1');
        auto other = [bridge add:[NSData dataWithBytes:mismatch.data() length:mismatch.size()]
            destination:download resumePath:resume paused:YES uploaded:0 downloaded:0 error:&error];
        auto pending = snapshot(bridge, std::chrono::steady_clock::now());
        if (!other || [pending[@"canDeleteFiles"] boolValue] || [bridge canDeleteFilesForIdentifier:other]
                || [pending[@"downloaded"] longLongValue] != 0 || [pending[@"total"] longLongValue] != 0)
            return false;
        [bridge remove:other deleteFiles:NO];
        // Supply only the matching upload count. The download count must come from disk.
        auto restored = [bridge add:magnet destination:download resumePath:resume
            paused:NO uploaded:payload.length downloaded:0 error:&error];
        NSDictionary *current = nil;
        for (int i = 0; restored && i < 100; ++i) {
            current = snapshot(bridge, std::chrono::steady_clock::now());
            if ([current[@"ratioStopped"] boolValue]) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
        }
        passed = [restored isEqual:identifier] && [row[@"downloaded"] unsignedLongLongValue] == payload.length
            && [row[@"canDeleteFiles"] boolValue] && [current[@"canDeleteFiles"] boolValue]
            && [bridge canDeleteFilesForIdentifier:restored]
            && [current[@"downloaded"] unsignedLongLongValue] == payload.length
            && [current[@"ratioStopped"] boolValue]
            && [[NSData dataWithContentsOfFile:[download stringByAppendingPathComponent:@"book/file"]] isEqual:payload];
        if (!passed) NSLog(@"Restored magnet: %@", current);
        if (restored) [bridge remove:restored deleteFiles:YES];
    }
    if (!passed) NSLog(@"Magnet check failed (link=%d): %@, %@", withLink, row, error);
    return shutdownBridge(bridge) && passed && (withLink || ![files fileExistsAtPath:download]);
}

int main() {
    @autoreleasepool {
        namespace lt = libtorrent;
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *seed = [root stringByAppendingPathComponent:@"seed"];
        NSString *download = [root stringByAppendingPathComponent:@"download"];
        [files createDirectoryAtPath:seed withIntermediateDirectories:YES attributes:nil error:nil];
        [files createDirectoryAtPath:download withIntermediateDirectories:YES attributes:nil error:nil];
        std::string payload(65536, 'x');
        NSString *source = [seed stringByAppendingPathComponent:@"fixture.bin"];
        std::ofstream out(source.UTF8String, std::ios::binary);
        out.write(payload.data(), payload.size());
        out.close();
        lt::create_torrent torrent({lt::create_file_entry("fixture.bin", payload.size())}, 16384);
        torrent.set_priv(true);
        lt::set_piece_hashes(torrent, seed.UTF8String);
        std::vector<char> encoded;
        lt::bencode(std::back_inserter(encoded), torrent.generate());
        // The only peer initially has three of the four pieces.
        std::ofstream partial(source.UTF8String, std::ios::binary);
        partial.write(payload.data(), 3 * 16384);
        partial.close();
        lt::settings_pack settings;
        settings.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
        settings.set_bool(lt::settings_pack::enable_dht, false);
        settings.set_bool(lt::settings_pack::enable_lsd, false);
        settings.set_bool(lt::settings_pack::enable_upnp, false);
        settings.set_bool(lt::settings_pack::enable_natpmp, false);
        lt::session session(settings);
        auto params = lt::load_torrent_buffer(encoded);
        params.save_path = seed.UTF8String;
        params.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::auto_managed);
        auto handle = session.add_torrent(params);
        for (int i = 0; i < 100 && handle.status().num_pieces != 3; ++i)
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        TorrentBridge *bridge = [[TorrentBridge alloc] initWithLocalOnly:YES];
        NSError *error = nil;
        // A whole-torrent import must override selection saved by an older client.
        NSString *resume = [root stringByAppendingPathComponent:@"resume"];
        auto legacy = lt::load_torrent_buffer(encoded);
        legacy.info_hashes = legacy.ti->info_hashes();
        legacy.save_path = download.UTF8String;
        legacy.file_priorities = {lt::dont_download};
        legacy.piece_priorities.assign(4, lt::dont_download);
        legacy.flags |= lt::torrent_flags::default_dont_download;
        legacy.total_uploaded = 1;
        auto bytes = lt::write_resume_data_buf(legacy);
        if (![[NSData dataWithBytes:bytes.data() length:bytes.size()] writeToFile:resume atomically:YES]) return 1;
        NSString *identifier = [bridge add:[NSData dataWithBytes:encoded.data() length:encoded.size()]
            destination:download resumePath:resume
            paused:NO uploaded:0 downloaded:0 error:&error];
        bool stallChecked = identifier && checkStall(bridge, identifier)
            && [snapshot(bridge, std::chrono::steady_clock::now())[@"uploaded"] longLongValue] == 1;
        if (!stallChecked) NSLog(@"Stall detection or pause/resume reset failed.");
        bool complete = false;
        bool warned = false;
        auto connected = std::chrono::steady_clock::now() - std::chrono::seconds(60);
        for (int i = 0; identifier && i < 200; ++i) {
            if (i % 10 == 0) [bridge connectLocalPeer:identifier port:session.listen_port()];
            auto row = snapshot(bridge, warned ? std::chrono::steady_clock::now() : connected);
            if (!warned && [row[@"progress"] doubleValue] >= 0.75) {
                auto before = snapshot(bridge, connected + std::chrono::seconds(59));
                auto after = snapshot(bridge, connected + std::chrono::seconds(60));
                if ([row[@"status"] isEqual:@"Stalled"] || [before[@"unavailablePieces"] intValue] != 0 ||
                    [after[@"unavailablePieces"] intValue] != 1) {
                    NSLog(@"Unexpected status with partial peer: %@, %@, %@", row, before, after);
                    break;
                }
                warned = true;
                handle.add_piece(lt::piece_index_t{3}, payload.data() + 3 * 16384);
            }
            if ([row[@"progress"] doubleValue] >= 1) {
                complete = warned && [row[@"unavailablePieces"] intValue] == 0 && ![row[@"status"] isEqual:@"Stalled"];
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
        NSString *downloadedFile = [download stringByAppendingPathComponent:@"fixture.bin"];
        NSData *actual = [NSData dataWithContentsOfFile:downloadedFile];
        NSData *expected = [NSData dataWithBytes:payload.data() length:payload.size()];
        bool passed = stallChecked && complete && [actual isEqualToData:expected];
        if (identifier) [bridge remove:identifier deleteFiles:NO];
        passed &= shutdownBridge(bridge);
        passed = passed && [[NSData dataWithContentsOfFile:downloadedFile] isEqualToData:expected];
        // A verified download restored at 1:1 must pause even without resume data.
        bridge = [[TorrentBridge alloc] initWithLocalOnly:YES];
        identifier = [bridge add:[NSData dataWithBytes:encoded.data() length:encoded.size()]
            destination:download resumePath:[root stringByAppendingPathComponent:@"missing-resume"]
            paused:NO uploaded:65536 downloaded:65536 error:&error];
        bool ratioStopped = false;
        for (int i = 0; identifier && i < 100; ++i) {
            NSArray *rows = [NSJSONSerialization JSONObjectWithData:bridge.snapshots options:0 error:nil];
            if ([rows.firstObject[@"ratioStopped"] boolValue]) { ratioStopped = true; break; }
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
        [bridge setPaused:NO identifier:identifier];
        NSArray *stoppedRows = [NSJSONSerialization JSONObjectWithData:bridge.snapshots options:0 error:nil];
        passed = passed && ratioStopped && [stoppedRows.firstObject[@"ratioStopped"] boolValue];

        if (identifier) [bridge requestUnchangedCheckpoint:identifier];
        NSString *failure = nil;
        for (int i = 0; !failure && i < 100; ++i) {
            (void)bridge.snapshots;
            failure = [bridge takeCheckpointFailures];
            if (!failure) std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
        if (!failure) NSLog(@"Missing resume generation failure.");
        passed = passed && failure && ![bridge takeCheckpointFailures]
            && [snapshot(bridge, std::chrono::steady_clock::now())[@"ratioStopped"] boolValue];

        NSString *unrelated = [download stringByAppendingPathComponent:@"keep.txt"];
        BOOL wroteUnrelatedFile = [expected writeToFile:unrelated atomically:YES];
        if (identifier) [bridge remove:identifier deleteFiles:YES];
        for (int i = 0; i < 100 && [files fileExistsAtPath:downloadedFile]; ++i) {
            (void)bridge.snapshots;
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
        NSArray *removedRows = [NSJSONSerialization JSONObjectWithData:bridge.snapshots options:0 error:nil];
        passed = passed && wroteUnrelatedFile && removedRows.count == 0
            && ![files fileExistsAtPath:downloadedFile] && [files fileExistsAtPath:unrelated];
        passed &= shutdownBridge(bridge);
        passed &= checkMagnet(session, root, true);
        passed &= checkMagnet(session, root, false);
        [files removeItemAtPath:root error:nil];
        if (!passed) { NSLog(@"Local transfer failed: %@", error); return 1; }
        NSLog(@"Local transfer passed: warnings, removal, hybrid restore, magnet validation, checkpoint failures and ratio stop.");
    }
    return 0;
}
