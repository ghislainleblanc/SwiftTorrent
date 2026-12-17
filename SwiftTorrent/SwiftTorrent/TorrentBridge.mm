#import "TorrentBridge.h"
#include <libtorrent/session.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/hex.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <filesystem>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <thread>
#include <unistd.h>

namespace lt = libtorrent;
using Clock = std::chrono::steady_clock;

struct DownloadHealth {
    bool stalled = false;
    int unavailablePieces = 0;
};

struct Transfer {
    lt::torrent_handle handle;
    std::string resumePath;
    std::string destination;
    bool ratioStopped = false;
    std::optional<Clock::time_point> idleSince;
    std::optional<Clock::time_point> incompleteSince;
    std::int64_t lastPayload = 0;

    void resetTimers() {
        idleSince.reset();
        incompleteSince.reset();
    }

    DownloadHealth health(const lt::torrent_status &s, Clock::time_point now) {
        if (ratioStopped || s.errc || (s.flags & lt::torrent_flags::paused) ||
            s.state != lt::torrent_status::downloading || !s.has_metadata || s.is_finished) {
            resetTimers();
            return {};
        }

        // Count even small payload arrivals that round down to 0 B/s.
        if (!idleSince || s.total_payload_download != lastPayload) {
            lastPayload = s.total_payload_download;
            idleSince = now;
        }
        DownloadHealth result;
        result.stalled = now - *idleSince >= std::chrono::seconds(30);

        // Peers can collectively provide a complete copy without any one seed.
        if (s.num_peers == 0 || s.num_seeds > 0 || s.distributed_full_copies != 0) {
            incompleteSince.reset();
            return result;
        }
        if (!incompleteSince) incompleteSince = now;
        if (now - *incompleteSince < std::chrono::minutes(1)) return result;

        // Only count pieces we still need, after allowing time for peer discovery.
        std::vector<int> availability;
        handle.piece_availability(availability);
        if (availability.size() != static_cast<std::size_t>(s.pieces.size())) return result;
        for (auto piece : s.pieces.range()) {
            if (!s.pieces[piece] && availability[static_cast<int>(piece)] == 0)
                ++result.unavailablePieces;
        }
        return result;
    }
};

static NSString *string(const std::string &value) {
    return [[NSString alloc] initWithBytes:value.data() length:value.size() encoding:NSUTF8StringEncoding] ?: @"Unknown";
}

static std::string identifier(const lt::add_torrent_params &params) {
    auto hash = params.ti ? params.ti->info_hashes() : params.info_hashes;
    return hash.has_v2() ? lt::aux::to_hex({hash.v2.data(), hash.v2.size()})
        : lt::aux::to_hex({hash.v1.data(), hash.v1.size()});
}

static lt::add_torrent_params parse(NSData *data) {
    // Magnet sources are UTF-8 URLs; file sources are bencoded metadata.
    std::string source((const char *)data.bytes, data.length);
    if (source.rfind("magnet:", 0) == 0) return lt::parse_magnet_uri(source);
    auto params = lt::load_torrent_buffer(lt::span<const char>((const char *)data.bytes, data.length));
    auto info = params.ti;
    // Payload paths must remain regular files beneath the destination.
    const auto &files = info->layout();
    for (auto i : files.file_range()) {
        if (files.file_flags(i) & lt::file_storage::flag_symlink)
            throw std::runtime_error("Symbolic links in torrents are not supported.");
    }
    return params;
}

static void report(NSError **error, const std::exception &exception) {
    if (error) *error = [NSError errorWithDomain:@"SwiftTorrent" code:1
        userInfo:@{NSLocalizedDescriptionKey: string(exception.what())}];
}

struct PendingDeletion {
    std::string destination;
    std::shared_ptr<const lt::torrent_info> info;

    // Reverse path order puts each child before its parent. Leave directories
    // that aren't part of the torrent alone, even if they're empty.
    auto payloadFolders() const {
        using Path = std::filesystem::path;
        std::set<Path, std::greater<>> folders;
        if (!info) return folders;

        const auto &files = info->layout();
        for (auto i : files.file_range()) {
            Path path = Path(files.file_path(i)).parent_path();
            if (path.is_absolute()) continue;
            while (!path.empty() && folders.insert(path).second) path = path.parent_path();
        }
        return folders;
    }
};

// Only discard Finder metadata when nothing else remains in this directory.
static int removeFinderMetadata(int root, const char *path) {
    int fd = ::openat(root, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH);
    if (fd < 0) return errno;
    std::unique_ptr<DIR, decltype(&closedir)> directory(::fdopendir(fd), closedir);
    if (!directory) {
        int reason = errno;
        ::close(fd);
        return reason;
    }

    bool found = false;
    errno = 0;
    while (auto *entry = ::readdir(directory.get())) {
        if (!std::strcmp(entry->d_name, ".") || !std::strcmp(entry->d_name, "..")) continue;
        if (entry->d_type != DT_REG || std::strcmp(entry->d_name, ".DS_Store")) return ENOTEMPTY;
        found = true;
    }
    if (errno) return errno;
    if (found && ::unlinkat(fd, ".DS_Store", 0) != 0 && errno != ENOENT) return errno;
    return 0;
}

static int removeEmptyFolders(const PendingDeletion &deletion) {
    const char *destination = deletion.destination.c_str();
    if (::rmdir(destination) == 0) return 0;
    if (errno != ENOTEMPTY) return errno;

    // Anchor all payload paths to the destination and never follow symlinks.
    auto folders = deletion.payloadFolders();
    int root = ::open(destination, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (root < 0) return errno;
    constexpr int flags = AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH;
    int reason = 0;
    for (const auto &folder : folders) {
        reason = removeFinderMetadata(root, folder.c_str());
        if (!reason && ::unlinkat(root, folder.c_str(), flags) != 0) reason = errno;
        if (reason == ENOENT || reason == ENOTEMPTY) reason = 0;
        if (reason) break;
    }
    if (!reason) reason = removeFinderMetadata(root, ".");
    ::close(root);
    if (!reason && ::rmdir(destination) != 0) return errno;
    return reason;
}

@implementation TorrentBridge {
    std::unique_ptr<lt::session> _session;
    std::map<std::string, Transfer> _transfers;
    std::map<lt::torrent_handle, PendingDeletion> _pendingFolderRemovals;
    NSMutableArray<NSString *> *_deletionFailures;
}

+ (BOOL)shouldStopComplete:(BOOL)complete uploaded:(int64_t)uploaded downloaded:(int64_t)downloaded {
    return complete && downloaded > 0 && uploaded >= downloaded;
}

- (instancetype)init { return [self initWithLocalOnly:NO]; }

- (instancetype)initWithLocalOnly:(BOOL)localOnly {
    if ((self = [super init])) {
        _deletionFailures = [NSMutableArray array];
        lt::settings_pack settings;
        settings.set_int(lt::settings_pack::alert_mask, lt::alert_category::error | lt::alert_category::storage | lt::alert_category::status);
        settings.set_str(lt::settings_pack::listen_interfaces, localOnly ? "127.0.0.1:0" : "0.0.0.0:6881,[::]:6881");
        settings.set_bool(lt::settings_pack::enable_dht, !localOnly);
        settings.set_bool(lt::settings_pack::enable_lsd, !localOnly);
        settings.set_bool(lt::settings_pack::enable_upnp, !localOnly);
        settings.set_bool(lt::settings_pack::enable_natpmp, !localOnly);
        _session = std::make_unique<lt::session>(settings);
    }
    return self;
}

- (NSString *)inspect:(NSData *)metadata error:(NSError **)error {
    try { return string(identifier(parse(metadata))); }
    catch (const std::exception &e) { report(error, e); return nil; }
}

- (NSString *)add:(NSData *)metadata destination:(NSString *)destination resumePath:(NSString *)resumePath paused:(BOOL)paused uploaded:(int64_t)uploaded downloaded:(int64_t)downloaded error:(NSError **)error {
    try {
        auto params = parse(metadata);
        auto info = params.ti;
        auto key = identifier(params);
        auto hashes = info ? info->info_hashes() : params.info_hashes;
        if (_transfers.count(key)) throw std::runtime_error("This torrent is already in your list.");

        NSData *resume = [NSData dataWithContentsOfFile:resumePath];
        if (resume) {
            lt::error_code ec;
            auto restored = lt::read_resume_data(lt::span<const char>((const char *)resume.bytes, resume.length), ec);
            if (!ec && restored.info_hashes == hashes) params = std::move(restored);
        }

        params.total_uploaded = std::max(params.total_uploaded, uploaded);
        params.total_downloaded = std::max(params.total_downloaded, downloaded);
        if (info) params.ti = info;
        params.save_path = destination.UTF8String;
        params.flags &= ~lt::torrent_flags::auto_managed;
        params.flags |= lt::torrent_flags::paused | lt::torrent_flags::duplicate_is_error;

        auto handle = _session->add_torrent(params);
        auto status = handle.status();
        bool reached = [TorrentBridge shouldStopComplete:status.is_seeding uploaded:status.all_time_upload downloaded:status.all_time_download];
        _transfers.emplace(key, Transfer{handle, resumePath.UTF8String, params.save_path, reached});
        if (!paused && !reached) handle.resume();

        return string(key);
    } catch (const std::exception &e) { report(error, e); return nil; }
}

- (void)finishDeletion:(const lt::torrent_handle &)handle error:(const lt::error_code &)error {
    auto folder = _pendingFolderRemovals.extract(handle);
    // libtorrent can delete the payload but fail to remove a nonempty subfolder.
    if (error && error != boost::system::errc::directory_not_empty) {
        [_deletionFailures addObject:string(error.message())];
        return;
    }

    if (folder.empty()) return;
    int reason = removeEmptyFolders(folder.mapped());
    if (reason && reason != ENOENT && reason != ENOTEMPTY) {
        [_deletionFailures addObject:[NSString stringWithFormat:@"%@: %s",
            string(folder.mapped().destination), std::strerror(reason)]];
    }
}

- (void)drainAlerts {
    std::vector<lt::alert *> alerts;
    _session->pop_alerts(&alerts);

    for (auto *alert : alerts) {
        if (auto *saved = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
            for (auto &[key, transfer] : _transfers) {
                if (transfer.handle != saved->handle) continue;

                auto bytes = lt::write_resume_data_buf(saved->params);
                NSData *data = [NSData dataWithBytes:bytes.data() length:bytes.size()];
                [data writeToFile:string(transfer.resumePath) atomically:YES];
            }
        } else if (auto *deleted = lt::alert_cast<lt::torrent_deleted_alert>(alert)) {
            [self finishDeletion:deleted->handle error:lt::error_code{}];
        } else if (auto *failed = lt::alert_cast<lt::torrent_delete_failed_alert>(alert)) {
            // An empty error means there was no storage, as with a magnet awaiting metadata.
            [self finishDeletion:failed->handle error:failed->error];
        }
    }
}

- (NSData *)snapshots {
    return [self snapshotsAt:Clock::now()];
}

- (NSData *)snapshotsAt:(Clock::time_point)now {
    [self drainAlerts];
    NSMutableArray *rows = [NSMutableArray array];
    for (auto &[key, transfer] : _transfers) {
        auto s = transfer.handle.status();

        // Enforce a stop rather than libtorrent's queue-priority ratio setting.
        if (!transfer.ratioStopped && [TorrentBridge shouldStopComplete:s.is_seeding uploaded:s.all_time_upload downloaded:s.all_time_download]) {
            transfer.ratioStopped = true;
            transfer.handle.unset_flags(lt::torrent_flags::auto_managed);
            transfer.handle.pause();
        }

        BOOL paused = bool(s.flags & lt::torrent_flags::paused);
        auto health = transfer.health(s, now);
        NSString *state = transfer.ratioStopped ? @"Complete — ratio reached"
            : s.errc ? @"Error" : paused ? @"Paused" : s.is_seeding ? @"Seeding"
            : s.state == lt::torrent_status::checking_files || s.state == lt::torrent_status::checking_resume_data
                ? @"Checking" : !s.has_metadata ? @"Fetching metadata" : health.stalled ? @"Stalled" : @"Downloading";
        [rows addObject:@{@"id":string(key), @"name":string(s.name), @"progress":@(s.progress),
            @"downloaded":@(s.all_time_download), @"uploaded":@(s.all_time_upload),
            @"downloadRate":@(s.download_payload_rate), @"uploadRate":@(s.upload_payload_rate),
            @"total":@(s.total_wanted), @"status":state, @"paused":@(paused),
            @"unavailablePieces":@(health.unavailablePieces),
            @"ratioStopped":@(transfer.ratioStopped), @"error":s.errc ? string(s.errc.message()) : @""}];
    }

    return [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
}

- (void)setPaused:(BOOL)paused identifier:(NSString *)identifier {
    auto it = _transfers.find(identifier.UTF8String);
    if (it == _transfers.end() || it->second.ratioStopped) return;
    it->second.resetTimers();
    if (paused) it->second.handle.pause(); else it->second.handle.resume();
}

- (void)remove:(NSString *)identifier deleteFiles:(BOOL)deleteFiles {
    auto it = _transfers.find(identifier.UTF8String);
    if (it == _transfers.end()) return;
    if (deleteFiles) {
        // A reimport can have the same hash but a different handle and folder.
        _pendingFolderRemovals.emplace(it->second.handle,
            PendingDeletion{it->second.destination, it->second.handle.torrent_file()});
    }
    _session->remove_torrent(it->second.handle, deleteFiles ? lt::session::delete_files : lt::remove_flags_t{});
    _transfers.erase(it);
}

- (NSString *)takeDeletionFailures {
    if (_deletionFailures.count == 0) return nil;
    NSString *failures = [_deletionFailures componentsJoinedByString:@"\n"];
    [_deletionFailures removeAllObjects];
    return failures;
}

#if DEBUG
// Used only by the isolated local integration fixture.

- (void)connectLocalPeer:(NSString *)identifier port:(int)port {
    auto it = _transfers.find(identifier.UTF8String);
    if (it != _transfers.end())
        it->second.handle.connect_peer(lt::tcp::endpoint(lt::make_address("127.0.0.1"), port));
}
#endif

- (void)checkpoint {
    for (auto &[key, transfer] : _transfers)
        transfer.handle.save_resume_data(lt::torrent_handle::save_info_dict);
    [self drainAlerts];
}

- (void)shutdown {
    _session->pause();
    [self checkpoint];

    // Give disk workers time to deliver their final resume data before termination.
    for (int i = 0; i < 20; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        [self drainAlerts];
    }

    _session.reset();
}

@end
