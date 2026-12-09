#!/usr/bin/env python3
"""Rebuild pinned universal static dependencies with Xcode, CMake 3.30+, and Python 3."""
import hashlib
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
CACHE = Path(os.environ.get("SWIFTTORRENT_NATIVE_CACHE", str(Path(tempfile.gettempdir()) / "swifttorrent-native")))
CMAKE = os.environ.get("CMAKE", "cmake")
JOBS = os.environ.get("SWIFTTORRENT_BUILD_JOBS", "8")
DEFINITIONS = ["BOOST_ASIO_NO_DEPRECATED", "BOOST_SYSTEM_USE_UTF8", "TORRENT_ABI_VERSION=100",
    "TORRENT_USE_RTC=0", "TORRENT_DISABLE_LOGGING", "TORRENT_USE_OPENSSL", "TORRENT_USE_LIBCRYPTO",
    "TORRENT_SSL_PEERS", "OPENSSL_NO_SSL2", "OPENSSL_NO_SSL3", "OPENSSL_NO_TLS1",
    "OPENSSL_NO_TLS1_1", "OPENSSL_NO_DTLS1"]
ARCHIVES = {
    "libtorrent": ("https://github.com/arvidn/libtorrent/releases/download/v2.1.3/libtorrent-rasterbar-2.1.3.tar.gz",
        "de05681acc564651211b4351af7d633a7a225587f0604611d657729dec299ae6"),
    "boost": ("https://archives.boost.io/release/1.87.0/source/boost_1_87_0.tar.bz2",
        "af57be25cb4c4f4b413ed692fe378affb4352ea50fbe294a11ef548f4d527d89"),
    "openssl": ("https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz",
        "809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"),
}


def run(*args, cwd=ROOT):
    subprocess.run([str(arg) for arg in args], cwd=cwd, check=True)


def fetch(name):
    url, checksum = ARCHIVES[name]
    path = CACHE / url.rsplit("/", 1)[1]
    if not path.exists():
        print("Downloading", name, flush=True)
        temporary = path.with_suffix(path.suffix + ".download")
        urllib.request.urlretrieve(url, temporary)
        temporary.rename(path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != checksum:
        raise RuntimeError("Checksum mismatch: " + str(path))
    return path


def extract(archive, destination, folder):
    source = destination / folder
    if not source.exists():
        destination.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as tar:
            tar.extractall(destination)
    return source


def compiler_arguments():
    return ["xcrun", "clang++", "-std=c++20", "-fobjc-arc", "-DDEBUG=1",
        *["-D" + flag for flag in DEFINITIONS], "-I" + str(ROOT / "Vendor/include"),
        "-I" + str(ROOT / "SwiftTorrent")]


def trim_boost():
    """Keep only headers needed by our bridge and fixture on either architecture."""
    boost = ROOT / "Vendor/include/boost"
    required = set()
    for architecture in ("arm64", "x86_64"):
        for source in ("SwiftTorrent/TorrentBridge.mm", "Scripts/LocalTransferTest.mm"):
            output = subprocess.check_output([*compiler_arguments(), "-arch", architecture,
                "-M", str(ROOT / source)], text=True, cwd=ROOT)
            for item in shlex.split(output.replace("\\\n", " ")):
                path = Path(item).resolve()
                if boost in path.parents:
                    required.add(path)
    for header in boost.rglob("*"):
        if header.is_file() and header not in required:
            header.unlink()
    for directory in sorted(boost.rglob("*"), reverse=True):
        if directory.is_dir() and not any(directory.iterdir()):
            directory.rmdir()
    print("Kept", len(required), "Boost headers", flush=True)


def integration_test():
    CACHE.mkdir(parents=True, exist_ok=True)
    executable = CACHE / "local-transfer-test"
    run(*compiler_arguments(), ROOT / "Scripts/LocalTransferTest.mm", ROOT / "SwiftTorrent/TorrentBridge.mm",
        *[ROOT / "Vendor/lib" / library for library in ("libtorrent-rasterbar.a", "libssl.a", "libcrypto.a")],
        "-framework", "Foundation", "-framework", "Security", "-framework", "CoreFoundation",
        "-framework", "SystemConfiguration", "-o", executable)
    run(executable)


def main():
    CACHE.mkdir(parents=True, exist_ok=True)
    if "--test-only" in os.sys.argv:
        integration_test()
        return
    archives = {name: fetch(name) for name in ARCHIVES}
    torrent = extract(archives["libtorrent"], CACHE / "sources", "libtorrent-rasterbar-2.1.3")
    boost = extract(archives["boost"], CACHE / "sources", "boost_1_87_0")
    installs = {}
    for architecture in ("arm64", "x86_64"):
        ssl = extract(archives["openssl"], CACHE / ("source-" + architecture), "openssl-3.5.10")
        ssl_install = CACHE / ("ssl-" + architecture)
        if not (ssl / "Makefile").exists():
            run("./Configure", "darwin64-" + architecture + "-cc", "no-shared", "no-tests",
                "--prefix=" + str(ssl_install), "-mmacosx-version-min=15.0", cwd=ssl)
        run("make", "-j" + JOBS, cwd=ssl)
        run("make", "install_sw", cwd=ssl)
        build = CACHE / ("torrent-build-" + architecture)
        install = CACHE / ("torrent-" + architecture)
        run(CMAKE, "-S", torrent, "-B", build, "-DCMAKE_BUILD_TYPE=Release",
            "-DCMAKE_OSX_ARCHITECTURES=" + architecture, "-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0",
            "-DCMAKE_INSTALL_PREFIX=" + str(install), "-DBUILD_SHARED_LIBS=OFF", "-Dlogging=OFF",
            "-Ddeprecated-functions=OFF", "-Dwebtorrent=OFF", "-DBOOST_ROOT=" + str(boost),
            "-DBoost_NO_BOOST_CMAKE=ON", "-DCMAKE_POLICY_DEFAULT_CMP0167=OLD",
            "-DOPENSSL_ROOT_DIR=" + str(ssl_install), "-DOPENSSL_USE_STATIC_LIBS=TRUE")
        run(CMAKE, "--build", build, "-j" + JOBS)
        run(CMAKE, "--install", build)
        installs[architecture] = (install, ssl_install)
    vendor = ROOT / "Vendor"
    (vendor / "lib").mkdir(parents=True, exist_ok=True)
    for library in ("libtorrent-rasterbar.a", "libssl.a", "libcrypto.a"):
        index = 0 if library.startswith("libtorrent") else 1
        run("xcrun", "lipo", "-create", *[paths[index] / "lib" / library for paths in installs.values()],
            "-output", vendor / "lib" / library)
    for name, source in (("boost", boost / "boost"), ("libtorrent", torrent / "include/libtorrent"),
            ("openssl", installs["arm64"][1] / "include/openssl")):
        shutil.copytree(source, vendor / "include" / name, dirs_exist_ok=True)
    (vendor / "licenses").mkdir(exist_ok=True)
    for name, source in (("libtorrent", torrent / "COPYING"), ("Boost", boost / "LICENSE_1_0.txt"),
            ("OpenSSL", ssl / "LICENSE.txt")):
        shutil.copyfile(source, vendor / "licenses" / (name + ".txt"))
    notices = "\n\n".join(path.stem + "\n" + path.read_text() for path in sorted((vendor / "licenses").glob("*.txt")))
    (ROOT / "SwiftTorrent/ThirdPartyNotices.txt").write_text(notices)
    trim_boost()
    integration_test()


if __name__ == "__main__":
    main()
