"""Back up, restore, and fingerprint FCC's persistent state directory.

Runs inside the FCC runtime image (same Python, same UID) via
``docker run --rm`` from ``deploy/windows/fcc.ps1``. Never prints secret values.

  backup  <state_dir> <archive.tar.gz>   consistent copy; SQLite via backup API
  restore <archive.tar.gz> <state_dir>   only into an EMPTY directory
  fingerprint <state_dir>                JSON summary with hashes, no secrets
"""

import hashlib
import io
import json
import os
import sqlite3
import sys
import tarfile
import tempfile
import time
from pathlib import Path

# Transient or host-specific entries that must not be backed up.
_EXCLUDED_DIRS = {"logs", "tmp", "__pycache__"}
_EXCLUDED_SUFFIXES = (".lock", ".db-wal", ".db-shm", ".db-journal")
_MANIFEST = "fcc-backup-manifest.json"
_FORMAT = 1


def _included(rel: Path) -> bool:
    if any(part in _EXCLUDED_DIRS for part in rel.parts[:-1]) or (
        rel.parts and rel.parts[0] in _EXCLUDED_DIRS
    ):
        return False
    return not rel.name.endswith(_EXCLUDED_SUFFIXES)


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _snapshot_sqlite(src: Path, dst: Path) -> None:
    source = sqlite3.connect(f"file:{src}?mode=ro", uri=True)
    try:
        target = sqlite3.connect(dst)
        try:
            source.backup(target)
        finally:
            target.close()
    finally:
        source.close()


def backup(state_dir: Path, archive: Path) -> None:
    files: dict[str, str] = {}
    with tempfile.TemporaryDirectory() as staging_root:
        staging = Path(staging_root)
        for path in sorted(state_dir.rglob("*")):
            rel = path.relative_to(state_dir)
            if path.is_symlink() or not path.is_file() or not _included(rel):
                continue
            out = staging / rel
            out.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            if path.suffix == ".db":
                _snapshot_sqlite(path, out)
            else:
                out.write_bytes(path.read_bytes())
            out.chmod(path.stat().st_mode & 0o777)
            files[rel.as_posix()] = _sha256(out)
        manifest = {
            "format": _FORMAT,
            "created_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "fcc_version": os.environ.get("FCC_IMAGE_VERSION", "unknown"),
            "fcc_revision": os.environ.get("FCC_IMAGE_REVISION", "unknown"),
            "files": files,
        }
        tmp = archive.with_name(archive.name + ".partial")
        with tarfile.open(tmp, "w:gz") as tar:
            data = json.dumps(manifest, indent=2, sort_keys=True).encode()
            info = tarfile.TarInfo(_MANIFEST)
            info.size = len(data)
            info.mode = 0o600
            tar.addfile(info, io.BytesIO(data))
            for rel in files:
                tar.add(staging / rel, arcname=f"state/{rel}", recursive=False)
        tmp.replace(archive)
    print(json.dumps({"archive": archive.name, "files": len(files)}))


def _parse_manifest(raw: bytes) -> dict[str, str]:
    """Validate the manifest shape and return its relative-path -> sha256 map."""

    manifest: object = json.loads(raw)
    if not isinstance(manifest, dict):
        sys.exit("manifest is not a JSON object")
    fmt: object = manifest.get("format")
    if fmt != _FORMAT:
        sys.exit(f"unsupported backup format {fmt!r}")
    files: object = manifest.get("files")
    if not isinstance(files, dict):
        sys.exit("manifest has no file list")
    hashes: dict[str, str] = {}
    for rel, digest in files.items():
        if not isinstance(rel, str) or not isinstance(digest, str):
            sys.exit("manifest file entries must be strings")
        if rel.startswith("/") or ".." in Path(rel).parts:
            sys.exit(f"unsafe path in manifest: {rel}")
        hashes[rel] = digest
    return hashes


def restore(archive: Path, state_dir: Path) -> None:
    if any(state_dir.iterdir()):
        sys.exit(f"refusing to restore: {state_dir} is not empty")
    with tarfile.open(archive, "r:gz") as tar:
        member = tar.extractfile(_MANIFEST)
        if member is None:
            sys.exit("archive has no manifest")
        file_hashes = _parse_manifest(member.read())
        members = [m for m in tar.getmembers() if m.name.startswith("state/")]
        for m in members:
            if not (m.isfile() or m.isdir()):
                sys.exit(f"refusing unexpected archive member type: {m.name}")
        with tempfile.TemporaryDirectory() as extract_root:
            tar.extractall(extract_root, members=members, filter="data")
            extracted = Path(extract_root) / "state"
            for rel, expected in file_hashes.items():
                if _sha256(extracted / rel) != expected:
                    sys.exit(f"checksum mismatch: {rel}")
            for rel in file_hashes:
                src = extracted / rel
                dst = state_dir / rel
                dst.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                dst.write_bytes(src.read_bytes())
                dst.chmod(src.stat().st_mode & 0o777)
    print(json.dumps({"restored_files": len(file_hashes)}))


def fingerprint(state_dir: Path) -> None:
    """Describe state without revealing it: key names and value hashes only."""

    env_path = state_dir / ".env"
    env_keys: dict[str, str] = {}
    if env_path.is_file():
        for line in env_path.read_text(encoding="utf-8").splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                key, value = line.split("=", 1)
                env_keys[key.strip()] = hashlib.sha256(value.encode()).hexdigest()[:12]
    files = sorted(
        p.relative_to(state_dir).as_posix()
        for p in state_dir.rglob("*")
        if p.is_file() and _included(p.relative_to(state_dir))
    )
    print(json.dumps({"env_keys": env_keys, "files": files}, sort_keys=True))


def main() -> None:
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    command = sys.argv[1]
    if command == "backup" and len(sys.argv) == 4:
        backup(Path(sys.argv[2]), Path(sys.argv[3]))
    elif command == "restore" and len(sys.argv) == 4:
        restore(Path(sys.argv[2]), Path(sys.argv[3]))
    elif command == "fingerprint":
        fingerprint(Path(sys.argv[2]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    os.umask(0o077)
    main()
