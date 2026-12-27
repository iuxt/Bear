"""Finder layout and headless packaging for the Bear installer."""

import io
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import tempfile
import time


RESOURCES = Path(__file__).resolve().parents[1] / "Resources"
TEMPLATE = RESOURCES / "dmg.DS_Store"
BACKGROUND = RESOURCES / "dmg.svg"
TARGET = Path(".background/install.svg")


def background_alias(volume):
    """A v2 file Alias. Resolve by volume and path, never by build-host file IDs."""
    name = volume.encode("ascii")
    if not 0 < len(name) <= 27 or b"/" in name or b":" in name:
        raise ValueError(f"Invalid Finder volume name: {volume!r}")

    def tag(number, value):
        return struct.pack(">HH", number, len(value)) + value + bytes(len(value) % 2)

    def unicode_name(value):
        return struct.pack(">H", len(value)) + value.encode("utf-16be")

    folder = TARGET.parent.name.encode()
    filename = TARGET.name.encode()
    # The mount hint is the canonical volume name even when hdiutil mounts
    # under a random directory. Without it macOS resolves only the parent.
    fields = b"".join((
        tag(0, folder),
        tag(16, bytes(8)), tag(17, bytes(8)),  # unspecified creation dates
        tag(2, name + b":" + folder + b":\0" + filename),
        tag(14, unicode_name(TARGET.name)), tag(15, unicode_name(volume)),
        tag(18, b"/" + bytes(TARGET)), tag(19, b"/Volumes/" + name),
        tag(0xffff, b""),
    ))
    header = struct.Struct(">4xHHH28p4x2s2xI64pI12xhh16x")
    return header.pack(header.size + len(fields), 2, 0, name, b"H+", 0xffffffff,
                       filename, 0xffffffff, -1, -1) + fields


def read_store(data):
    """Read the template's single DSDB leaf, including each blob's length field."""
    def require(condition, field):
        if not condition:
            raise ValueError(f"Invalid .DS_Store {field}")

    # Buddy block addresses are relative to byte 4. The low five bits
    # encode log2(allocation size). This template has one table of 256 slots.
    require(len(data) >= 36 and data[:8] == b"\0\0\0\1Bud1", "header")
    offset, size, mirror = struct.unpack_from(">III", data, 8)
    table = 4 + offset
    toc = table + 8 + 256 * 4
    require(offset == mirror and toc + 13 <= table + size <= len(data), "allocator")
    count, _, allocator, tree, leaf = struct.unpack_from(">5I", data, table)
    require(count == 3 and (allocator & ~31) == offset
            and size == 1 << (allocator & 31), "block table")
    require(struct.unpack_from(">I5sI", data, toc) == (1, b"\x04DSDB", 1), "DSDB")
    superblock = 4 + (tree & ~31)
    start = 4 + (leaf & ~31)
    require((tree & 31) == 5 and 36 <= superblock and superblock + 32 <= table and table + size <= start
            and start + (1 << (leaf & 31)) == len(data), "block bounds")
    root, depth, records, nodes, page = struct.unpack_from(">5I", data, superblock)
    require((root, depth, records, nodes, page) == (2, 0, 6, 1, 4096)
            and start + page <= len(data), "B-tree")
    stream = io.BytesIO(data)
    stream.seek(start)
    require(stream.read(8) == struct.pack(">II", 0, records), "leaf")

    def record(name, key, kind=b"blob"):
        prefix = struct.pack(">I", len(name)) + name.encode("utf-16be") + key + kind
        require(stream.read(len(prefix)) == prefix, f"{name}/{key.decode()}")
        length = 4
        if kind == b"blob":
            length = int.from_bytes(stream.read(4), "big")
        require(0 < length <= start + page - stream.tell(), f"{key.decode()} length")
        return stream.read(length)

    try:
        window = plistlib.loads(record(".", b"bwsp"))
        blob = record(".", b"icvp")
        options = plistlib.loads(blob)
    except plistlib.InvalidFileException as error:
        raise ValueError("Invalid .DS_Store property list") from error
    end = stream.tell()
    require(isinstance(window, dict) and isinstance(options, dict), "view options")
    require(record(".", b"vSrn", b"long") == struct.pack(">I", 1), "version")
    require(record(".", b"vstl", b"type") == b"icnv", "icon view")
    for name, x in (("Applications", 495), ("Bear.app", 165)):
        require(record(name, b"Iloc") == struct.pack(">4I", x, 180, 0xffffffff, 0xffff0000),
                f"{name} icon position")
    require(not any(data[stream.tell():]), "leaf padding")
    # Keep the following records contiguous when the binary plist changes size.
    return window, options, (end - len(blob) - 4, end, stream.tell(), start + page)


def layout_for_volume(volume):
    data = TEMPLATE.read_bytes()
    _, options, (begin, end, used, limit) = read_store(data)
    options["backgroundImageAlias"] = background_alias(volume)
    blob = plistlib.dumps(options, fmt=plistlib.FMT_BINARY)
    updated = data[:begin] + struct.pack(">I", len(blob)) + blob + data[end:used]
    if len(updated) > limit:
        raise ValueError("DMG layout exceeds the template's B-tree page")
    return updated.ljust(len(data), b"\0")


def validate_layout(data, volume):
    window, options, _ = read_store(data)
    if (window.get("WindowBounds") != "{{200, 150}, {660, 400}}"
            or any(window.get(key) is not False for key in (
                "ShowToolbar", "ShowSidebar", "ContainerShowSidebar", "ShowStatusBar",
                "ShowPathbar", "ShowTabView", "ShowPreviewPane"))):
        raise ValueError("Invalid Finder window size or visibility settings")
    expected = {"iconSize": 128, "textSize": 16, "labelOnBottom": True, "arrangeBy": "none",
                "scrollPositionX": 0, "scrollPositionY": 0, "backgroundType": 2,
                "backgroundImageAlias": background_alias(volume)}
    for key, value in expected.items():
        if options.get(key) != value:
            raise ValueError(f"Invalid Finder {key} for {volume}")


def find_create_dmg():
    # The npm tool with the same name has a different command line.
    brew = shutil.which("brew")
    if brew:
        prefix = subprocess.run([brew, "--prefix"], capture_output=True, text=True)
        tool = Path(prefix.stdout.strip()) / "opt/create-dmg/bin/create-dmg"
        if not prefix.returncode and tool.is_file() and os.access(tool, os.X_OK):
            return tool
    return None


def create_dmg(bundle, destination, volume):
    source = bundle.parent
    (source / "Applications").symlink_to("/Applications")
    (source / TARGET).parent.mkdir()
    shutil.copyfile(BACKGROUND, source / TARGET)
    layout = layout_for_volume(volume)
    tool = find_create_dmg()
    if tool:
        # create-dmg deletes .DS_Store in its input directory before copying.
        with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
            store = Path(tmp) / "layout"
            store.write_bytes(layout)
            subprocess.run([tool, "--volname", volume, "--skip-jenkins", "--no-internet-enable",
                            "--add-file", ".DS_Store", store, "0", "0", destination, source], check=True)
    else:
        (source / ".DS_Store").write_bytes(layout)
        subprocess.run(["hdiutil", "create", "-volname", volume, "-srcfolder", source,
                        "-fs", "HFS+", "-format", "UDZO", destination, "-quiet"], check=True)


def verify_dmg(dmg, volume):
    with tempfile.TemporaryDirectory(prefix="bear-verify-") as tmp:
        root = Path(tmp) / "volume"
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                        "-mountpoint", root, "-quiet", dmg], check=True)
        try:
            info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", root]))
            if info.get("VolumeName") != volume or info.get("WritableVolume") is not False:
                raise ValueError(f"Expected a read-only volume named {volume}")
            link = root / "Applications"
            if not link.is_symlink() or os.readlink(link) != "/Applications":
                raise ValueError("Invalid Applications symlink")
            app = root / "Bear.app"
            binary = app / "Contents/MacOS/Bear"
            if app.is_symlink() or not binary.is_file() or not os.access(binary, os.X_OK):
                raise ValueError("Missing or incomplete Bear.app")
            metadata = plistlib.loads((app / "Contents/Info.plist").read_bytes())
            if (metadata.get("CFBundleExecutable") != "Bear"
                    or f"Bear {metadata.get('CFBundleShortVersionString')}" != volume):
                raise ValueError(f"Bear.app does not match {volume}")
            for path in (root / TARGET.parent, root / TARGET, root / ".DS_Store"):
                if path.is_symlink():
                    raise ValueError(f"Unexpected symlink: {path.name}")
            if (root / TARGET).read_bytes() != BACKGROUND.read_bytes():
                raise ValueError("Invalid DMG background")
            validate_layout((root / ".DS_Store").read_bytes(), volume)
        finally:
            for delay in (1, 2, 4):
                if not subprocess.run(["hdiutil", "detach", "-quiet", root]).returncode:
                    break
                time.sleep(delay)
            else:
                subprocess.run(["hdiutil", "detach", "-quiet", root], check=True)
    print(f"Verified Finder layout: {dmg.name}", flush=True)
