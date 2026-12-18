#import "TorrentBridge.h"
#include <libtorrent/session.hpp>
#include <libtorrent/disabled_disk_io.hpp>
#include <libtorrent/disk_interface.hpp>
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
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <filesystem>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>

namespace lt = libtorrent;
using Clock = std::chrono::steady_clock;

struct DownloadHealth {
    bool stalled = false;
    int unavailablePieces = 0;
};

// libtorrent folds payload into all_time_* on a timer. A pause or quit can
// reset the session counters before that tick, so retain the observed deltas.
struct PayloadCounter {
    std::int64_t lifetime;
    std::int64_t previous = 0;

    void update(std::int64_t session, std::int64_t reported) {
        auto delta = session >= previous ? session - previous : session;
        previous = session;
        auto room = std::numeric_limits<std::int64_t>::max() - lifetime;
        lifetime = std::max(reported, lifetime + std::min(delta, room));
    }
};

struct Transfer {
    lt::torrent_handle handle;
    std::string resumePath;
    std::string destination;
    PayloadCounter uploaded;
    PayloadCounter downloaded;
    bool ratioStopped = false;
    std::unique_ptr<lt::add_torrent_params> pendingMagnet;
    dev_t device;
    ino_t inode;
    std::string metadataError;
    std::optional<Clock::time_point> idleSince;
    std::optional<Clock::time_point> incompleteSince;
    std::int64_t lastPayload = 0;

    lt::torrent_status status() {
        auto s = handle.status();
        uploaded.update(s.total_payload_upload, s.all_time_upload);
        downloaded.update(s.total_payload_download, s.all_time_download);
        return s;
    }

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

// A magnet may supply just one of the two hashes learned from hybrid metadata.
static bool matchesSource(const lt::info_hash_t &source, const lt::info_hash_t &saved) {
    return (source.has_v1() || source.has_v2())
        && (!source.has_v1() || source.v1 == saved.v1)
        && (!source.has_v2() || source.v2 == saved.v2);
}

static void validateLayout(const lt::torrent_info &info) {
    const auto &files = info.layout();
    for (auto i : files.file_range()) {
        if (files.file_flags(i) & lt::file_storage::flag_symlink)
            throw std::runtime_error("Symbolic links in torrents are not supported.");
        std::filesystem::path path(files.file_path(i));
        if (path.empty() || path.is_absolute() || std::find(path.begin(), path.end(), "..") != path.end())
            throw std::runtime_error("Invalid torrent file path.");
    }
}

static lt::add_torrent_params parse(NSData *data) {
    // Magnet sources are UTF-8 URLs; file sources are bencoded metadata.
    std::string_view source((const char *)data.bytes, data.length);
    if (source.starts_with("magnet:")) {
        auto params = lt::parse_magnet_uri(source);
        if (!params.file_priorities.empty() || (params.flags & lt::torrent_flags::default_dont_download))
            throw std::runtime_error("Selective downloads are not supported. Open a magnet link for the entire torrent.");
        return params;
    }
    auto params = lt::load_torrent_buffer(lt::span<const char>((const char *)data.bytes, data.length));
    validateLayout(*params.ti);
    return params;
}

static void report(NSError **error, const std::exception &exception) {
    if (error) *error = [NSError errorWithDomain:@"SwiftTorrent" code:1
        userInfo:@{NSLocalizedDescriptionKey: string(exception.what())}];
}

struct PendingDeletion {
    lt::torrent_handle handle;
    std::string destination;
    std::shared_ptr<const lt::torrent_info> info;
    NSFileHandle *directory;

    // Keep the original directory open while libtorrent finishes disk jobs.
    // A renamed folder or a replacement at the same path is no longer ours.
    int verifyDirectory() const {
        struct stat pinned, current;
        if (::fstat(directory.fileDescriptor, &pinned) != 0) return errno;
        if (::lstat(destination.c_str(), &current) != 0) return errno == ENOENT ? ESTALE : errno;
        return current.st_dev == pinned.st_dev && current.st_ino == pinned.st_ino ? 0 : ESTALE;
    }

    int removePayload(int root) const {
        constexpr int flags = AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH;
        const auto &files = info->layout();
        for (auto i : files.file_range()) {
            if (files.pad_file_at(i)) continue;
            auto path = files.file_path(i);
            struct stat entry;
            if (::fstatat(root, path.c_str(), &entry, flags) != 0) {
                if (errno == ENOENT) continue;
                return errno;
            }
            if (!S_ISREG(entry.st_mode)) return S_ISLNK(entry.st_mode) ? ELOOP : EINVAL;
            if (::unlinkat(root, path.c_str(), flags) != 0 && errno != ENOENT) return errno;
        }
        return 0;
    }

    // Reverse path order puts each child before its parent. Leave directories
    // that aren't part of the torrent alone, even if they're empty.
    auto payloadFolders() const {
        using Path = std::filesystem::path;
        std::set<Path, std::greater<>> folders;

        const auto &files = info->layout();
        for (auto i : files.file_range()) {
            if (files.pad_file_at(i)) continue;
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

static int deleteFiles(const PendingDeletion &deletion) {
    const char *destination = deletion.destination.c_str();
    if (int reason = deletion.verifyDirectory()) return reason;
    int root = deletion.directory.fileDescriptor;
    constexpr int flags = AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH;
    int reason = deletion.removePayload(root);
    for (const auto &folder : deletion.payloadFolders()) {
        if (reason) break;
        reason = removeFinderMetadata(root, folder.c_str());
        if (!reason && ::unlinkat(root, folder.c_str(), flags) != 0) reason = errno;
        if (reason == ENOENT || reason == ENOTEMPTY) reason = 0;
    }
    if (!reason) reason = removeFinderMetadata(root, ".");
    if (!reason) reason = deletion.verifyDirectory();
    if (!reason && ::rmdir(destination) != 0) return errno;
    return reason;
}

@implementation TorrentBridge {
    std::unique_ptr<lt::session> _session;
    std::unique_ptr<lt::session> _metadataSession;
    std::map<std::string, Transfer> _transfers;
    std::vector<PendingDeletion> _pendingDeletions;
    NSMutableArray<NSString *> *_deletionFailures;
    NSMutableArray<NSString *> *_checkpointFailures;
}

+ (BOOL)shouldStopComplete:(BOOL)complete uploaded:(int64_t)uploaded downloaded:(int64_t)downloaded {
    return complete && downloaded > 0 && uploaded >= downloaded;
}

- (instancetype)init { return [self initWithLocalOnly:NO]; }

- (instancetype)initWithLocalOnly:(BOOL)localOnly {
    if ((self = [super init])) {
        _deletionFailures = [NSMutableArray array];
        _checkpointFailures = [NSMutableArray array];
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

// Even with payload requests disabled, initializing storage can create links.
// Resolve magnets without disk I/O until the entire layout has been checked.
- (lt::session &)metadataSession {
    if (!_metadataSession) {
        lt::session_params config(_session->get_settings());
        config.disk_io_constructor = lt::disabled_disk_io_constructor;
        config.settings.set_int(lt::settings_pack::alert_mask, 0);
        config.settings.set_bool(lt::settings_pack::enable_upnp, false);
        config.settings.set_bool(lt::settings_pack::enable_natpmp, false);
        config.settings.set_str(lt::settings_pack::listen_interfaces,
            config.settings.get_bool(lt::settings_pack::enable_dht) ? "0.0.0.0:0,[::]:0" : "127.0.0.1:0");
        _metadataSession = std::make_unique<lt::session>(std::move(config));
    }
    return *_metadataSession;
}

- (void)resolveMagnet:(Transfer &)transfer {
    auto info = transfer.handle.torrent_file();
    if (!info) return;
    try {
        validateLayout(*info);
        auto &params = *transfer.pendingMagnet;
        params.ti = info;
        params.info_hashes = info->info_hashes();
        std::vector<lt::peer_info> peers;
        transfer.handle.get_peer_info(peers);
        for (const auto &peer : peers) params.peers.push_back(peer.remote_endpoint());
        bool paused = bool(transfer.handle.flags() & lt::torrent_flags::paused);
        auto handle = _session->add_torrent(params);
        _metadataSession->remove_torrent(transfer.handle);
        transfer.handle = handle;
        transfer.pendingMagnet.reset();
        if (!paused) handle.resume();
    } catch (const std::exception &e) {
        transfer.handle.pause();
        transfer.metadataError = e.what();
    }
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
            if (!ec && matchesSource(hashes, restored.info_hashes)
                    && (!restored.ti || matchesSource(restored.info_hashes, restored.ti->info_hashes()))) {
                params = std::move(restored);
            }
        }

        params.total_uploaded = std::max(params.total_uploaded, uploaded);
        params.total_downloaded = std::max(params.total_downloaded, downloaded);
        if (info) params.ti = info;
        else if (params.ti) validateLayout(*params.ti);
        // This app never renames files. Use only the paths we just validated.
        params.renamed_files.clear();
        params.part_file_dir.clear();
        // Older resume files may have inherited file selection from a magnet.
        params.file_priorities.clear();
        params.piece_priorities.clear();
        params.save_path = destination.UTF8String;
        params.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::default_dont_download
            | lt::torrent_flags::share_mode);
        params.flags |= lt::torrent_flags::paused | lt::torrent_flags::duplicate_is_error;

        struct stat folder;
        if (::lstat(params.save_path.c_str(), &folder) != 0 || !S_ISDIR(folder.st_mode))
            throw std::runtime_error("The original download folder is missing or has been replaced.");

        std::unique_ptr<lt::add_torrent_params> pending;
        if (!params.ti) {
            pending = std::make_unique<lt::add_torrent_params>(params);
            params.flags |= lt::torrent_flags::upload_mode;
        }
        auto &session = pending ? [self metadataSession] : *_session;
        auto handle = session.add_torrent(params);
        auto status = handle.status();
        bool reached = [TorrentBridge shouldStopComplete:status.is_seeding uploaded:status.all_time_upload downloaded:status.all_time_download];
        _transfers.emplace(key, Transfer{handle, resumePath.UTF8String, params.save_path,
            {params.total_uploaded}, {params.total_downloaded}, reached, std::move(pending),
            folder.st_dev, folder.st_ino});
        if (!paused && !reached) handle.resume();

        return string(key);
    } catch (const std::exception &e) { report(error, e); return nil; }
}

- (void)finishDeletions {
    // remove_torrent returns before outstanding disk jobs release the handle.
    std::erase_if(_pendingDeletions, [&](const PendingDeletion &deletion) {
        if (deletion.handle.is_valid()) return false;
        int reason = deleteFiles(deletion);
        if (reason && reason != ENOENT && reason != ENOTEMPTY) {
            [_deletionFailures addObject:[NSString stringWithFormat:@"%@: %s",
                string(deletion.destination), std::strerror(reason)]];
        }
        return true;
    });
}

- (void)recordFailure:(NSString *)reason forTransfer:(const Transfer &)transfer {
    [_checkpointFailures addObject:[NSString stringWithFormat:@"%@ — %@",
        string(transfer.destination).lastPathComponent, reason]];
}

- (void)writeResume:(lt::add_torrent_params &)params forTransfer:(const Transfer &)transfer {
    try {
        params.total_uploaded = std::max(params.total_uploaded, transfer.uploaded.lifetime);
        params.total_downloaded = std::max(params.total_downloaded, transfer.downloaded.lifetime);
        auto bytes = lt::write_resume_data_buf(params);
        NSData *data = [NSData dataWithBytes:bytes.data() length:bytes.size()];
        NSError *error = nil;
        if (![data writeToFile:string(transfer.resumePath) options:NSDataWritingAtomic error:&error])
            [self recordFailure:error.localizedDescription forTransfer:transfer];
    } catch (const std::exception &e) {
        [self recordFailure:string(e.what()) forTransfer:transfer];
    }
}

- (void)drainAlerts {
    std::vector<lt::alert *> alerts;
    _session->pop_alerts(&alerts);

    for (auto *alert : alerts) {
        auto *saved = lt::alert_cast<lt::save_resume_data_alert>(alert);
        auto *failed = lt::alert_cast<lt::save_resume_data_failed_alert>(alert);
        if (!saved && !failed) continue;
        for (auto &[key, transfer] : _transfers) {
            if (transfer.handle != (saved ? saved->handle : failed->handle)) continue;
            if (saved) [self writeResume:saved->params forTransfer:transfer];
            else [self recordFailure:string(failed->error.message()) forTransfer:transfer];
            break;
        }
    }
    [self finishDeletions];
}

- (NSData *)snapshots {
    return [self snapshotsAt:Clock::now()];
}

- (NSData *)snapshotsAt:(Clock::time_point)now {
    [self drainAlerts];
    NSMutableArray *rows = [NSMutableArray array];
    for (auto &[key, transfer] : _transfers) {
        if (transfer.pendingMagnet && transfer.metadataError.empty()) [self resolveMagnet:transfer];
        auto s = transfer.status();

        // Enforce a stop rather than libtorrent's queue-priority ratio setting.
        if (!transfer.pendingMagnet && !transfer.ratioStopped && [TorrentBridge shouldStopComplete:s.is_seeding
                uploaded:transfer.uploaded.lifetime downloaded:transfer.downloaded.lifetime]) {
            transfer.ratioStopped = true;
            transfer.handle.unset_flags(lt::torrent_flags::auto_managed);
            transfer.handle.pause();
        }

        BOOL paused = bool(s.flags & lt::torrent_flags::paused);
        auto health = transfer.pendingMagnet ? DownloadHealth{} : transfer.health(s, now);
        NSString *error = !transfer.metadataError.empty() ? string(transfer.metadataError)
            : s.errc ? string(s.errc.message()) : @"";
        NSString *state = transfer.ratioStopped ? @"Complete — ratio reached"
            : error.length ? @"Error" : paused ? @"Paused" : s.is_seeding ? @"Seeding"
            : s.state == lt::torrent_status::checking_files || s.state == lt::torrent_status::checking_resume_data
                ? @"Checking" : !s.has_metadata ? @"Fetching metadata" : health.stalled ? @"Stalled" : @"Downloading";
        [rows addObject:@{@"id":string(key), @"name":string(s.name), @"progress":@(s.progress),
            @"downloaded":@(transfer.downloaded.lifetime), @"uploaded":@(transfer.uploaded.lifetime),
            @"downloadRate":@(s.download_payload_rate), @"uploadRate":@(s.upload_payload_rate),
            @"total":@(s.total_wanted), @"status":state, @"paused":@(paused),
            @"unavailablePieces":@(health.unavailablePieces),
            @"ratioStopped":@(transfer.ratioStopped), @"error":error,
            @"canDeleteFiles":@(!transfer.pendingMagnet && s.has_metadata)}];
    }

    if (_metadataSession && _metadataSession->get_torrents().empty()) _metadataSession.reset();
    return [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
}

- (void)setPaused:(BOOL)paused identifier:(NSString *)identifier {
    auto it = _transfers.find(identifier.UTF8String);
    if (it == _transfers.end() || it->second.ratioStopped || !it->second.metadataError.empty()) return;
    it->second.resetTimers();
    it->second.status();
    if (paused) it->second.handle.pause(); else it->second.handle.resume();
}

- (BOOL)canDeleteFilesForIdentifier:(NSString *)identifier {
    auto it = _transfers.find(identifier.UTF8String);
    return it != _transfers.end() && !it->second.pendingMagnet && it->second.handle.torrent_file();
}

- (void)queueDeletion:(const Transfer &)transfer {
    auto info = transfer.pendingMagnet ? nullptr : transfer.handle.torrent_file();
    if (!info) {
        [_deletionFailures addObject:@"The torrent file list is unavailable."];
        return;
    }
    int fd = ::open(transfer.destination.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        int reason = errno;
        [_deletionFailures addObject:[NSString stringWithFormat:@"%@: %s",
            string(transfer.destination), std::strerror(reason)]];
        return;
    }
    NSFileHandle *directory = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    struct stat folder;
    if (::fstat(fd, &folder) != 0 || folder.st_dev != transfer.device || folder.st_ino != transfer.inode) {
        [_deletionFailures addObject:[NSString stringWithFormat:@"The download folder changed: %@",
            string(transfer.destination)]];
        return;
    }
    _pendingDeletions.push_back({transfer.handle, transfer.destination, info, directory});
}

- (void)remove:(NSString *)identifier deleteFiles:(BOOL)deleteFiles {
    auto it = _transfers.find(identifier.UTF8String);
    if (it == _transfers.end()) return;
    auto &transfer = it->second;
    if (deleteFiles) [self queueDeletion:transfer];
    auto &session = transfer.pendingMagnet ? _metadataSession : _session;
    session->remove_torrent(transfer.handle);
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

// An unchanged conditional save produces a real save_resume_data_failed_alert.
- (void)requestUnchangedCheckpoint:(NSString *)identifier {
    auto it = _transfers.find(identifier.UTF8String);
    if (it == _transfers.end()) return;
    auto handle = it->second.handle;
    handle.save_resume_data(lt::torrent_handle::save_info_dict);
    handle.save_resume_data(lt::torrent_handle::if_metadata_changed);
}
#endif

- (void)checkpoint {
    for (auto &[key, transfer] : _transfers) {
        if (transfer.pendingMagnet) continue;
        try {
            transfer.handle.save_resume_data(lt::torrent_handle::save_info_dict);
        } catch (const std::exception &e) {
            [self recordFailure:string(e.what()) forTransfer:transfer];
        }
    }
    [self drainAlerts];
}

- (NSString *)takeCheckpointFailures {
    if (!_checkpointFailures.count) return nil;
    NSString *failures = [_checkpointFailures componentsJoinedByString:@"\n"];
    [_checkpointFailures removeAllObjects];
    return failures;
}

- (NSString *)checkpointForShutdown {
    for (auto &[key, transfer] : _transfers) transfer.status();
    _session->pause();
    if (_metadataSession) _metadataSession->pause();
    // A fresh, synchronous save supersedes outstanding periodic saves. Keep
    // the sessions paused and available until the user accepts or retries.
    [_checkpointFailures removeAllObjects];
    for (auto &[key, transfer] : _transfers) {
        if (transfer.pendingMagnet) continue;
        try {
            auto params = transfer.handle.get_resume_data(lt::torrent_handle::save_info_dict);
            [self writeResume:params forTransfer:transfer];
        } catch (const std::exception &e) {
            [self recordFailure:string(e.what()) forTransfer:transfer];
        }
    }
    return [self takeCheckpointFailures];
}

- (void)close {
    _metadataSession.reset();
    _session.reset();
    [self finishDeletions];
}

@end
