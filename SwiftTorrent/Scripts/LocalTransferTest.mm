#import "TorrentBridge.h"
#include <libtorrent/session.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>
#include <fstream>
#include <thread>

@interface TorrentBridge (IntegrationTesting)
- (void)connectLocalPeer:(NSString *)identifier port:(int)port;
- (NSData *)snapshotsAt:(std::chrono::steady_clock::time_point)now;
@end

static NSDictionary *snapshot(TorrentBridge *bridge, std::chrono::steady_clock::time_point now) {
    NSArray *rows = [NSJSONSerialization JSONObjectWithData:[bridge snapshotsAt:now] options:0 error:nil];
    return rows.firstObject;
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
        NSString *identifier = [bridge add:[NSData dataWithBytes:encoded.data() length:encoded.size()]
            destination:download resumePath:[root stringByAppendingPathComponent:@"resume"]
            paused:NO uploaded:0 downloaded:0 error:&error];
        bool stallChecked = identifier && checkStall(bridge, identifier);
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
        [bridge shutdown];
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

        NSString *unrelated = [download stringByAppendingPathComponent:@"keep.txt"];
        BOOL wroteUnrelatedFile = [expected writeToFile:unrelated atomically:YES];
        if (identifier) [bridge remove:identifier deleteFiles:YES];
        for (int i = 0; i < 100 && [files fileExistsAtPath:downloadedFile]; ++i)
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        NSArray *removedRows = [NSJSONSerialization JSONObjectWithData:bridge.snapshots options:0 error:nil];
        passed = passed && wroteUnrelatedFile && removedRows.count == 0
            && ![files fileExistsAtPath:downloadedFile] && [files fileExistsAtPath:unrelated];
        [bridge shutdown];
        [files removeItemAtPath:root error:nil];
        if (!passed) { NSLog(@"Local transfer failed: %@", error); return 1; }
        NSLog(@"Local transfer passed: stall and missing piece warnings, payload, ratio stop and both removal options checked.");
    }
    return 0;
}
