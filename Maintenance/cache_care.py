"""StatPeek development cache maintenance. Changes require an explicit --apply."""

import collections
import ctypes
import datetime
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import time
import uuid
from pathlib import Path

HOME = Path.home()
BASE = HOME / "Library/Developer/CoreSimulator/Devices"
SUB = Path("Library/Application Support/PRBPosterExtensionDataStore")
POSTER_CACHE = "/scratch/SnapshotCache.cachedb/PosterSnapshotCache.bundle/SnapshotBundles/"
GIB = 1024**3
LIB = ctypes.CDLL(None, use_errno=True)
LIB.clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
LIB.copyfile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_uint]
LIB.getattrlist.argtypes = [
    ctypes.c_char_p,
    ctypes.c_char_p,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_ulong,
]


def run(*cmd):
    return subprocess.check_output(cmd, timeout=40, text=True, errors="replace")


def devices():
    data = json.loads(run("/usr/bin/xcrun", "simctl", "list", "devices", "-j"))
    return {
        d["udid"]: d
        for entries in data["devices"].values()
        for d in entries
        if re.fullmatch("[0-9A-F-]{36}", d["udid"])
        and d.get("isAvailable")
        and d.get("dataPath") == str(BASE / d["udid"] / "data")
    }


def safe(u, root, handles=True):
    if devices().get(u, {}).get("state") != "Shutdown":
        return False
    jobs = run("/bin/ps", "-axo", "comm=").splitlines()
    if any(p.endswith(("/xcodebuild", "/xctrace", "/xctest", "/debugserver")) for p in jobs):
        return False
    if handles and str(root) in run("/usr/sbin/lsof", "-nP", "-Fn"):
        return False
    return True


def blocks(p):
    # macOS ATTR_CMNEXT_PRIVATESIZE and ATTR_CMNEXT_CLONEID, no symlink traversal.
    buffer = ctypes.create_string_buffer(48)
    req = struct.pack("=HHIIIII", 5, 0, 0, 0, 0, 0, 0x108)
    if LIB.getattrlist(os.fsencode(p), req, buffer, len(buffer), 0x21):
        raise OSError(ctypes.get_errno(), "读取 APFS 信息失败")
    length, size, cid = struct.unpack_from("=IQQ", buffer)
    if length != 20:
        raise ValueError("无法确认 APFS 共享状态")
    return size, cid


def digest(p):
    h = hashlib.sha256()
    with os.fdopen(os.open(p, os.O_RDONLY | os.O_NOFOLLOW), "rb") as fp:
        for chunk in iter(lambda: fp.read(1024 * 1024), b""):
            h.update(chunk)
    return h.digest()


def metadata(s):
    return s.st_size, s.st_uid, s.st_gid, s.st_mode, s.st_flags, s.st_mtime_ns


def same(p, s):
    n = p.lstat()
    return os.path.samestat(n, s) and n.st_ctime_ns == s.st_ctime_ns and metadata(n) == metadata(s)


def replace(src, dest, original, checksum):
    if src == dest or src.resolve() != src or dest.resolve() != dest or not same(dest, original):
        return False
    tmp = dest.with_name(".poster-clone-" + uuid.uuid4().hex)
    if LIB.clonefile(os.fsencode(src), os.fsencode(tmp), 0):
        raise OSError(ctypes.get_errno(), "创建 APFS 克隆失败")
    try:
        # COPYFILE_METADATA preserves the destination permissions, ACL and xattrs.
        if LIB.copyfile(os.fsencode(dest), os.fsencode(tmp), None, 7):
            return False
        if (
            metadata(tmp.lstat()) != metadata(original)
            or digest(tmp) != checksum
            or blocks(tmp)[1] != blocks(src)[1]
            or not same(dest, original)
        ):
            return False
        os.replace(tmp, dest)
        if digest(dest) != checksum or metadata(dest.lstat()) != metadata(original):
            raise RuntimeError("克隆复核失败")
        return True
    finally:
        if tmp.exists():
            tmp.unlink()


def scan(u, d, threshold, apply):
    root = BASE / u / "data" / SUB
    if not root.is_dir() or root.resolve() != root:
        return
    if d["state"] != "Shutdown" or not safe(u, root):
        print(d["name"], "运行或使用中，跳过")
        return
    entries = []
    shared = set()
    dev = root.stat().st_dev
    cutoff = time.time() - 600
    for folder, dirs, files in os.walk(root, followlinks=False):
        if POSTER_CACHE not in folder + "/":
            continue
        for name in files:
            if not name.endswith(".atx"):
                continue
            path = Path(folder) / name
            s = path.lstat()
            if (
                not stat.S_ISREG(s.st_mode)
                or s.st_dev != dev
                or s.st_uid != os.getuid()
                or s.st_flags
                or s.st_nlink != 1
                or max(s.st_ctime, s.st_mtime) > cutoff
            ):
                continue
            size, cid = blocks(path)
            if not size:
                if not cid or cid in shared:
                    continue
                shared.add(cid)
            entries.append((size, path, s))
    total = sum(e[0] for e in entries)
    if total <= threshold:
        print(d["name"], round(total / GIB, 3), "GiB 独占，未超过阈值")
        return
    n = saved = 0
    by_content = {}
    last = 0
    for size, path, s in sorted(entries, key=lambda e: e[0]):
        if time.monotonic() - last > 2:
            if not safe(u, root):
                print(d["name"], "状态发生变化，停止处理")
                break
            last = time.monotonic()
        if not same(path, s) or path.resolve() != path:
            continue
        h = digest(path)
        src = by_content.setdefault((h, metadata(s)[:-1]), path)
        if src == path or not size:
            continue
        if apply and not replace(src, path, s, h):
            continue
        saved += size
        n += 1
    print(d["name"], "已去重" if apply else "可去重", n, "份，约", round(saved / GIB, 3), "GiB")


CACHE = (
    HOME
    / "Library/Containers/com.apple.CoreDevice.CoreDeviceService/Data/Library/Caches/AppInstallationBinaryDeltas"
)
IMAGES = (HOME / ".codex/visualizations", HOME / "Documents/Codex")
DAY = 86400
UID = os.getuid()
INSTALL_JOBS = {
    "Xcode",
    "xcodebuild",
    "devicectl",
    "xctest",
    "ios-deploy",
    "ideviceinstaller",
    "debugserver",
    "xctrace",
}
TRACE_JOBS = {"Instruments", "xctrace", "instruments", "ktrace", "xcodebuild"}
LABELS = ("Stashed", "Staged", "ComputedDelta", "StashedAppMetadata.plist")
SKIP = {
    "src",
    "vendor",
    "node_modules",
    "build",
    "Pods",
    "DerivedData",
    "SourcePackages",
    "private",
    "contacts-private",
    "checkpoint-backup",
    "credentials",
    "secrets",
    "Fixtures",
    "fixture",
    "fixtures",
    "Originals",
    "originals",
    "inputs",
    "input",
    "Assets.xcassets",
}
PACKAGES = (
    ".git",
    ".app",
    ".xcresult",
    ".xcarchive",
    ".dSYM",
    ".framework",
    ".bundle",
    ".trace",
    ".photoslibrary",
    ".xcassets",
    ".xcodeproj",
    ".xcworkspace",
    ".appex",
    ".pages",
    ".key",
    ".numbers",
    ".rtfd",
    ".playground",
)


def processes():
    return {line.rsplit("/", 1)[-1].strip() for line in run("/bin/ps", "-axo", "comm=").splitlines()}


def opened():
    # Fail closed if lsof cannot provide a usable list.
    lines = run("/usr/sbin/lsof", "-nP", "-Fn").splitlines()
    paths = {s[1:] for s in lines if s.startswith("n/")}
    if not paths:
        raise RuntimeError("无法核对文件占用")
    return paths


def occupied(paths, p):
    name = str(p)
    return name in paths or any(s.startswith(name + "/") for s in paths)


def ordinary(s, dev):
    return (
        s.st_dev == dev
        and s.st_uid == UID
        and stat.S_ISREG(s.st_mode)
        and s.st_nlink == 1
        and not s.st_flags
    )


def root_ok(p):
    return p.resolve() == p and p.is_dir() and p.stat().st_uid == UID


def number(text):
    text = str(text)
    if not re.fullmatch(r"[0-9]{1,18}(?:\.[0-9]{1,18}){0,2}", text):
        return None
    return tuple(map(int, (text.split(".") + ["0", "0"])[:3]))


def signature(app, bid):
    r = subprocess.run(
        ["/usr/bin/codesign", "-dv", str(app)], capture_output=True, timeout=30, text=True
    )
    team = re.search(r"^TeamIdentifier=([0-9A-Z]{10})$", r.stderr, re.M)
    if r.returncode == 0 and team and ("Identifier=" + bid) in r.stderr.splitlines():
        return team[1]


def verified(app):
    return (
        subprocess.run(
            ["/usr/bin/codesign", "--verify", "--strict", str(app)], capture_output=True, timeout=90
        ).returncode
        == 0
    )


Entry = collections.namedtuple("Entry", "directory app identity marketing build stamp")


def entry(d):
    if d.resolve() != d or not d.is_dir() or d.stat().st_uid != UID:
        return
    bid, token, device, name = d.relative_to(CACHE).parts
    if (
        bid != name
        or not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bid)
        or not re.fullmatch("[0-9a-f]{64}", token)
        or not re.fullmatch("[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}", device)
        or set(i.name for i in d.iterdir()) != set(LABELS)
    ):
        return
    if not all(
        (d / k).is_dir() and not (d / k).is_symlink() for k in ("Staged", "ComputedDelta", "Stashed")
    ):
        return
    if not (d / "StashedAppMetadata.plist").is_file() or (d / "StashedAppMetadata.plist").is_symlink():
        return
    apps = list((d / "Stashed").iterdir())
    if len(apps) != 1 or apps[0].suffix != ".app":
        return
    app = apps[0]
    pl = app / "Info.plist"
    if pl.resolve() != pl or not pl.is_file():
        return
    with pl.open("rb") as f:
        m = plistlib.load(f)
    if not isinstance(m, dict) or m.get("CFBundleIdentifier") != bid:
        return
    version = number(m.get("CFBundleShortVersionString"))
    build = number(m.get("CFBundleVersion"))
    team = signature(app, bid)
    if team and build and version:
        return Entry(d, app, (bid, device, team), version, build, d.stat().st_mtime_ns)


def tree(d, cutoff):
    # Snapshot the entire cache entry, including staging. No mount crossings or links.
    dev = CACHE.stat().st_dev
    result = {}

    def fail(e):
        raise e

    for folder, dirs, files in os.walk(d, followlinks=False, onerror=fail):
        for p in [Path(folder)] + [Path(folder) / f for f in dirs + files]:
            s = p.lstat()
            if (
                s.st_uid != UID
                or s.st_dev != dev
                or s.st_flags
                or max(s.st_ctime, s.st_mtime) > cutoff
                or not (stat.S_ISDIR(s.st_mode) or ordinary(s, dev))
            ):
                return
            result[p] = (s.st_ino, s.st_ctime_ns, s.st_blocks)
    return result


def caches(apply):
    if not root_ok(CACHE):
        raise ValueError("缓存路径异常")
    if processes() & INSTALL_JOBS or not shutil.rmtree.avoids_symlink_attacks:
        print("真机缓存不可用或有开发任务，跳过")
        return
    groups = collections.defaultdict(list)

    def subdirs(parent, depth):
        if not depth:
            yield parent
            return
        with os.scandir(parent) as paths:
            for item in paths:
                if item.is_dir(follow_symlinks=False):
                    yield from subdirs(Path(item.path), depth - 1)

    for d in subdirs(CACHE, 4):
        try:
            e = entry(d)
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue
        if e:
            groups[e.identity].append(e)
    picked = total = 0
    for group in groups.values():
        if len(group) < 2:
            continue
        new = max(group, key=lambda x: x.stamp)
        if new.build != max(v.build for v in group) or new.marketing != max(v.marketing for v in group):
            continue
        older = [e for e in group if e.stamp < new.stamp and e.build < new.build]
        if not older:
            continue
        newtree = tree(new.directory, time.time() - 3600)
        if not newtree or not verified(new.app):
            continue
        for old in older:
            oldtree = tree(old.directory, time.time() - DAY)
            if not oldtree:
                continue
            if not verified(old.app) or entry(old.directory) != old or entry(new.directory) != new:
                continue
            handles = opened()
            if any(occupied(handles, v.directory) for v in (old, new)):
                continue
            if processes() & INSTALL_JOBS:
                break
            if (
                not verified(new.app)
                or tree(new.directory, time.time() - 3600) != newtree
                or tree(old.directory, time.time() - DAY) != oldtree
            ):
                continue
            if apply:
                shutil.rmtree(old.directory)
                if old.directory.exists() or not verified(new.app):
                    raise RuntimeError("安装缓存复核失败")
            picked += 1
            total += sum(t[2] for t in oldtree.values()) * 512
    print("真机旧安装缓存", picked, "份，约", round(total / 2**20, 2), "MiB，识别", len(groups), "组")


def tempdir():
    return Path(run("/usr/bin/getconf", "DARWIN_USER_TEMP_DIR").strip()).resolve()


def traces(apply):
    root = tempdir()
    if (
        not root_ok(root)
        or not root.is_relative_to(Path("/private/var/folders"))
        or root.name != "T"
        or processes() & TRACE_JOBS
    ):
        print("Instruments 正忙或临时目录未确认，跳过")
        return
    picked = total = 0
    for p in root.glob("instruments*.ktrace"):
        if not re.fullmatch(r"instruments[a-zA-Z0-9]{6}\.ktrace", p.name):
            continue
        s = p.lstat()
        if not ordinary(s, root.stat().st_dev) or max(s.st_mtime, s.st_ctime) > time.time() - 7 * DAY:
            continue
        if run("/usr/bin/file", "-b", str(p)).strip() != "Apple Trace File":
            continue
        busy = opened()
        if str(p) in busy or str(p)[8:] in busy:
            continue
        if processes() & TRACE_JOBS:
            break
        if p.resolve() != p or not same(p, s):
            continue
        if apply:
            p.unlink()
        picked += 1
        total += s.st_blocks * 512
    print("Instruments 过期临时跟踪", picked, "份，约", round(total / 2**20, 2), "MiB")


def picture(p):
    with os.fdopen(os.open(p, os.O_RDONLY | os.O_NOFOLLOW), "rb") as f:
        h = f.read(12)
    return (
        h.startswith(b"\x89PNG\r\n\x1a\n")
        or h.startswith(b"\xff\xd8\xff")
        or (h[:4] == b"RIFF" and h[8:12] == b"WEBP")
    )


def candidates(root):
    sizes = collections.defaultdict(list)
    dev = root.stat().st_dev
    cutoff = time.time() - DAY

    def fail(e):
        raise e

    def same_volume(folder, name):
        try:
            entry = (Path(folder) / name).lstat()
        except FileNotFoundError:
            return False
        return stat.S_ISDIR(entry.st_mode) and entry.st_dev == dev

    for folder, dirs, files in os.walk(root, followlinks=False, onerror=fail):
        if ".git" in dirs or ".git" in files:
            dirs.clear()
            continue
        dirs[:] = [
            d
            for d in dirs
            if not d.startswith(".")
            and d not in SKIP
            and not d.endswith(PACKAGES)
            and same_volume(folder, d)
        ]
        if folder == str(root):
            continue
        for name in files:
            if name.startswith(".") or not name.lower().endswith((".png", ".jpg", ".jpeg", ".webp")):
                continue
            p = Path(folder) / name
            try:
                s = p.lstat()
            except FileNotFoundError:
                continue
            if (
                ordinary(s, dev)
                and s.st_size >= 256 * 1024
                and s.st_blocks > 0
                and max(s.st_ctime, s.st_mtime) < cutoff
            ):
                sizes[metadata(s)[:-1]].append((p, s))
    return sizes


def image_root(root):
    if not root_ok(root):
        raise ValueError("截图路径异常")
    info = root.lstat()
    # An unmounted library can leave a user-owned, read-only mount point.
    if not (info.st_mode & stat.S_IWUSR) or info.st_flags & (stat.UF_IMMUTABLE | stat.SF_IMMUTABLE):
        return None
    return info.st_dev, info.st_ino


def images(apply, roots):
    picked = total = 0
    for root in roots:
        identity = image_root(root)
        if identity is None:
            print(root.name, "目录只读，跳过")
            continue
        print("扫描", root.name, flush=True)
        handles = opened()
        refreshed = 0
        groups = candidates(root)
        if image_root(root) != identity:
            raise ValueError("截图目录或所在卷已变化")
        for group in groups.values():
            if len(group) < 2:
                continue
            distinct = []
            shared = set()
            for p, s in group:
                if str(p) in handles or p.resolve() != p or not same(p, s):
                    continue
                space, cid = blocks(p)
                if not space:
                    if not cid or cid in shared:
                        continue
                    shared.add(cid)
                distinct.append((space, p, s))
            if len(distinct) < 2 or not any(i[0] for i in distinct):
                continue
            by_content = {}
            for size, p, s in sorted(distinct):
                if not same(p, s) or not picture(p):
                    continue
                h = digest(p)
                src, original = by_content.setdefault(h, (p, s))
                if src == p or not size:
                    continue
                if time.monotonic() - refreshed > 2:
                    handles = opened()
                    refreshed = time.monotonic()
                if str(p) in handles or str(src) in handles or not same(src, original):
                    continue
                if not same(p, s):
                    continue
                if apply:
                    if image_root(root) != identity:
                        raise ValueError("截图目录或所在卷已变化")
                    if not replace(src, p, s, h):
                        continue
                total += size
                picked += 1
    print("Codex 完全重复的图片", picked, "份，约", round(total / 2**20, 2), "MiB，保留路径")


def posters(apply):
    for u, d in devices().items():
        scan(u, d, GIB, apply)


def main(apply):
    if UID == 0:
        return 77
    errors = 0
    print(datetime.datetime.now().isoformat(timespec="seconds"), "开发缓存维护" if apply else "只读预检")
    jobs = [
        ("模拟器壁纸", None, posters),
        ("Instruments", None, traces),
        ("真机安装缓存", CACHE, caches),
    ]
    for directory in IMAGES:
        jobs.append((directory.name, directory, lambda flag, r=directory: images(flag, (r,))))
    for name, root, job in jobs:
        try:
            if root:
                if root.resolve() != root:
                    raise ValueError("unexpected root")
                try:
                    os.listdir(root)
                except FileNotFoundError:
                    print(name, "目录不存在，跳过")
                    continue
                print(name, "目录读取通过")
            job(apply)
        except PermissionError:
            print(name, "访问受限，请检查 StatPeek 的文件与文件夹或完全磁盘访问权限")
            errors += 1
        except Exception as exc:
            print(name, "本次未完成", type(exc).__name__, getattr(exc, "errno", None))
            errors += 1
    print("开发缓存维护结束，异常项", errors)
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:] == ["--apply"]))
