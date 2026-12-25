"""Inventory generated resources and select the startup preparation path."""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import errno
import fnmatch
import hashlib
import os
from pathlib import Path, PurePosixPath
import re
import stat
import sys
import tempfile


FONT_INPUT_ROOTS = (
    "/usr/share/fonts",
    "/usr/share/X11/fonts",
    "/usr/X11R6/lib/X11/fonts",
    "/var/www/onlyoffice/documentserver/core-fonts",
    "/var/www/onlyoffice/Data/custom-fonts",
)
SNAPSHOT_ROOTS = tuple(
    "var/www/onlyoffice/documentserver/" + name
    for name in (
        "fonts", "sdkjs", "web-apps", "sdkjs-plugins", "dictionaries",
        "server/FileConverter/bin",
    )
)
REPLACEABLE_GLOBS = ()
IMAGE_SET = "usr/local/lib/onlyoffice/startup/image-set"


@dataclass(frozen=True)
class FileState:
    sha256: str
    uid: int
    gid: int
    mode: int


def hash_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def tsv_field(value: str) -> str:
    if any(char in value for char in "\t\n\r"):
        raise ValueError("TSV field contains a control character")
    return value


def relative_path(value: str) -> str:
    tsv_field(value)
    path = PurePosixPath(value)
    if not value or path.is_absolute() or ".." in path.parts or str(path) != value or value == ".":
        raise ValueError("invalid resource path")
    return value


def walk(path: Path):
    """Yield non-directories without following directory links."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(info.st_mode):
        yield path, info
        return
    with os.scandir(path) as entries:
        for entry in sorted(entries, key=lambda item: os.fsencode(item.name)):
            child = Path(entry.path)
            info = entry.stat(follow_symlinks=False)
            if stat.S_ISDIR(info.st_mode):
                yield from walk(child)
            else:
                yield child, info


def link_hash(path: Path) -> str:
    try:
        info = path.stat()
    except OSError as error:
        if error.errno in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP):
            return "-"
        raise
    return hash_file(path) if stat.S_ISREG(info.st_mode) else "-"


def fingerprint(root: Path, inputs: tuple[str, ...]) -> tuple[str, list[str]]:
    lines = []
    for name in inputs:
        base = root / relative_path(name.lstrip("/"))
        for path, info in walk(base):
            prefix = "\t".join((tsv_field(name), tsv_field(path.relative_to(base).as_posix())))
            if stat.S_ISLNK(info.st_mode):
                line = prefix + "\tL\t" + tsv_field(os.readlink(path)) + "\t" + link_hash(path)
            elif stat.S_ISREG(info.st_mode):
                line = prefix + "\tF\t" + str(info.st_size) + "\t" + hash_file(path)
            else:
                raise ValueError("unsupported font input type")
            lines.append(line)
    lines.sort(key=os.fsencode)
    digest = hashlib.sha256("\n".join(lines).encode("utf-8", "surrogateescape")).hexdigest()
    return digest, lines


def snapshot(root: Path, roots: tuple[str, ...]) -> dict[str, FileState]:
    files = {}
    for name in roots:
        for path, info in walk(root / relative_path(name.lstrip("/"))):
            if stat.S_ISREG(info.st_mode):
                key = relative_path(path.relative_to(root).as_posix())
                files[key] = FileState(hash_file(path), info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode))
    return files


def diff_snapshots(before, after, replaceable) -> list[tuple[str, str]]:
    for path in sorted(before, key=os.fsencode):
        relative_path(path)
        if path not in after:
            raise ValueError("resource disappeared: " + path)
        if before[path] != after[path] and not any(fnmatch.fnmatchcase(path, pattern) for pattern in replaceable):
            raise ValueError("resource unexpectedly replaced: " + path)
    changes = []
    for path in sorted(after, key=os.fsencode):
        relative_path(path)
        if path not in before:
            changes.append(("new", path))
        elif before[path] != after[path]:
            changes.append(("replaced", path))
    return changes


def decide(
    startup_resources: str | None,
    generate_fonts: str | None,
    marker: bool,
    fingerprint_match: bool,
    *,
    lets_encrypt_domain: str | None = None,
    lets_encrypt_mail: str | None = None,
    onlyoffice_data_container: str | None = None,
    plugins_enabled: str | None = None,
) -> tuple[str, str]:
    if lets_encrypt_domain and lets_encrypt_mail:
        return "upstream", "LETS_ENCRYPT set"
    if onlyoffice_data_container == "true":
        return "upstream", "ONLYOFFICE_DATA_CONTAINER=true"
    if (plugins_enabled or "true") == "true":
        return "upstream", "PLUGINS_ENABLED=true"
    generate = (generate_fonts or "true") == "true"
    startup = startup_resources or "image"
    if not generate and not marker:
        return "error", "GENERATE_FONTS=false, image set missing"
    if startup == "upstream":
        if generate:
            return "upstream", "STARTUP_RESOURCES=upstream"
        return "fast", "STARTUP_RESOURCES=upstream ignored: GENERATE_FONTS=false, image set kept"
    if startup != "image":
        cleaned = re.sub(r"[^A-Za-z0-9_.-]", "", startup)[:32]
        reason = "STARTUP_RESOURCES=" + cleaned + " unknown"
        if generate:
            return "upstream", reason
        return "fast", reason + ", GENERATE_FONTS=false, image set kept"
    if not marker:
        return "upstream", "image set removed"
    if fingerprint_match:
        return "fast", "fingerprint match, image set intact"
    if generate:
        return "upstream", "custom fonts changed"
    return "fast", "GENERATE_FONTS=false, custom fonts ignored"


def select(root: Path, environ) -> tuple[str, str]:
    image_set = root / IMAGE_SET
    try:
        marker = stat.S_ISREG((image_set / "intact").lstat().st_mode)
    except OSError:
        marker = False
    match = False
    if marker:
        try:
            stored = (image_set / "fingerprint").read_text(encoding="ascii").strip()
            if re.fullmatch(r"[0-9a-f]{64}", stored):
                match = fingerprint(root, FONT_INPUT_ROOTS)[0] == stored
        except (OSError, ValueError):
            pass
    return decide(
        environ.get("STARTUP_RESOURCES"), environ.get("GENERATE_FONTS"), marker, match,
        lets_encrypt_domain=environ.get("LETS_ENCRYPT_DOMAIN"),
        lets_encrypt_mail=environ.get("LETS_ENCRYPT_MAIL"),
        onlyoffice_data_container=environ.get("ONLYOFFICE_DATA_CONTAINER"),
        plugins_enabled=environ.get("PLUGINS_ENABLED"),
    )


def atomic_write(path: Path, content: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", errors="surrogateescape", newline="\n",
            dir=path.parent, prefix="." + path.name + ".", delete=False,
        ) as output:
            temporary = Path(output.name)
            output.write(content)
            output.flush()
            os.fchmod(output.fileno(), 0o644)
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def lines_text(lines) -> str:
    return "".join(line + "\n" for line in lines)


def read_snapshot(path: Path) -> dict[str, FileState]:
    files = {}
    with path.open(encoding="utf-8", errors="surrogateescape", newline="\n") as source:
        for line in source:
            fields = line.removesuffix("\n").split("\t")
            if len(fields) != 5:
                raise ValueError("invalid snapshot row")
            name, digest, uid, gid, mode = fields
            relative_path(name)
            if name in files or not re.fullmatch(r"[0-9a-f]{64}", digest):
                raise ValueError("invalid or duplicate snapshot entry")
            if not re.fullmatch(r"[0-9]+", uid) or not re.fullmatch(r"[0-9]+", gid) or not re.fullmatch(r"[0-7]{4}", mode):
                raise ValueError("invalid snapshot metadata")
            files[name] = FileState(digest, int(uid), int(gid), int(mode, 8))
    return files


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path("/"))
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("fingerprint", "snapshot", "manifest", "select"):
        command = commands.add_parser(name)
        command.add_argument("--root", type=Path, default=argparse.SUPPRESS)
        if name == "fingerprint":
            command.add_argument("--write", action="store_true")
        if name in ("snapshot", "manifest"):
            command.add_argument("--out", type=Path, required=True)
        if name == "manifest":
            command.add_argument("--before", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "fingerprint":
            digest, lines = fingerprint(args.root, FONT_INPUT_ROOTS)
            if args.write:
                atomic_write(args.root / IMAGE_SET / "fingerprint.list", lines_text(lines))
                atomic_write(args.root / IMAGE_SET / "fingerprint", digest + "\n")
            else:
                print(digest)
        elif args.command == "snapshot":
            files = snapshot(args.root, SNAPSHOT_ROOTS)
            atomic_write(args.out, lines_text(
                "\t".join((path, value.sha256, str(value.uid), str(value.gid), format(value.mode, "04o")))
                for path, value in sorted(files.items(), key=lambda item: os.fsencode(item[0]))
            ))
        elif args.command == "manifest":
            changes = diff_snapshots(read_snapshot(args.before), snapshot(args.root, SNAPSHOT_ROOTS), REPLACEABLE_GLOBS)
            atomic_write(args.out, lines_text("\t".join(change) for change in changes))
        else:
            print("\t".join(select(args.root, os.environ)))
    except (OSError, ValueError) as error:
        print("startup resources: " + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
