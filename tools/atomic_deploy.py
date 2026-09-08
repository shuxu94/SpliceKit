#!/usr/bin/env python3
"""Safe deployment primitives for stopped macOS app bundles.

Mach-O files must be replaced by a new inode.  A reader that has an old
executable mapped can continue faulting pages from that inode while another
process rewrites it, which produces a Code2 InvalidPage kill.  This module
stages a complete copy beside the destination, fsyncs it, and uses os.replace
for the final swap.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
from typing import Iterable


class DeploymentError(RuntimeError):
    """A deployment precondition or atomic replacement failed."""


def _app_code_paths(app: Path) -> list[Path]:
    contents = app / "Contents"
    paths: list[Path] = []
    info = contents / "Info.plist"
    executable = None
    if info.is_file():
        try:
            with info.open("rb") as stream:
                executable = plistlib.load(stream).get("CFBundleExecutable")
        except (OSError, ValueError, plistlib.InvalidFileException):
            executable = None
    if isinstance(executable, str) and executable:
        paths.append(contents / "MacOS" / executable)
    else:
        # A partially-copied or malformed bundle still needs a process guard.
        # FCP's normal executable name matches the .app bundle name.
        fallback = app.name[:-4] if app.name.endswith(".app") else app.name
        if fallback:
            paths.append(contents / "MacOS" / fallback)
    paths.extend(
        [
            contents / "Frameworks/SpliceKit.framework/Versions/A/SpliceKit",
            contents / "Frameworks/SpliceKit.framework/SpliceKit",
        ]
    )
    return [path for path in paths if path.exists()]


def _lsof_pids(path: Path, lsof: str = "/usr/sbin/lsof") -> list[str]:
    try:
        result = subprocess.run(
            [lsof, "-t", str(path)],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise DeploymentError(f"Cannot inspect whether {path} is open: {exc}") from exc
    if result.returncode not in (0, 1) or (result.returncode == 1 and result.stderr.strip()):
        detail = result.stderr.strip() or f"lsof exited {result.returncode}"
        raise DeploymentError(f"Cannot inspect whether {path} is open: {detail}")
    return sorted({line.strip() for line in result.stdout.splitlines() if line.strip()})


def assert_app_stopped(app: Path | str, *, lsof: str = "/usr/sbin/lsof") -> None:
    """Fail closed if an app executable or SpliceKit framework is in use."""

    app = Path(app)
    if not app.exists():
        return
    paths = _app_code_paths(app)
    if not paths:
        raise DeploymentError(f"Cannot identify executable code in app bundle: {app}")
    for path in paths:
        pids = _lsof_pids(path, lsof)
        if pids:
            raise DeploymentError(
                f"Refusing deployment while {app} is running; "
                f"{path} is open by PID(s): {' '.join(pids)}"
            )


def _fsync_file(path: Path) -> None:
    with path.open("rb") as stream:
        os.fsync(stream.fileno())


def _fsync_directory(directory: Path) -> None:
    flags = os.O_RDONLY
    if hasattr(os, "O_DIRECTORY"):
        flags |= os.O_DIRECTORY
    fd = os.open(directory, flags)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def stage_copy(source: Path | str, destination: Path | str) -> Path:
    """Copy source to a complete sibling inode and return its path."""

    source = Path(source)
    destination = Path(destination)
    if not source.is_file():
        raise DeploymentError(f"Deployment source is not a regular file: {source}")
    parent = destination.parent
    if not parent.is_dir():
        raise DeploymentError(f"Deployment destination directory is missing: {parent}")
    mode = stat.S_IMODE(source.stat().st_mode)
    fd, temporary_name = tempfile.mkstemp(
        prefix=f".{destination.name}.staged-", dir=parent
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(fd, "wb") as output, source.open("rb") as input_file:
            shutil.copyfileobj(input_file, output, length=1024 * 1024)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temporary, mode)
        _fsync_file(temporary)
        return temporary
    except Exception as exc:
        try:
            temporary.unlink()
        except OSError:
            pass
        raise DeploymentError(f"Could not stage deployment file: {source}") from exc
    except BaseException:
        try:
            temporary.unlink()
        except OSError:
            pass
        raise


def atomic_install(
    source: Path | str,
    destination: Path | str,
    *,
    app: Path | str | None = None,
    lsof: str = "/usr/sbin/lsof",
) -> None:
    """Install source as a complete new inode, optionally checking an app."""

    if app is not None:
        assert_app_stopped(app, lsof=lsof)
    if Path(source).absolute() == Path(destination).absolute():
        raise DeploymentError("Deployment source and destination must differ")
    destination = Path(destination)
    staged = stage_copy(source, destination)
    try:
        # The process can start while a large binary is being staged. Recheck
        # immediately before the inode swap, after all potentially slow I/O.
        if app is not None:
            assert_app_stopped(app, lsof=lsof)
        os.replace(staged, destination)
    except BaseException as exc:
        try:
            staged.unlink()
        except OSError:
            pass
        raise DeploymentError(f"Atomic replacement failed before commit for {destination}") from exc
    try:
        _fsync_directory(destination.parent)
    except BaseException as exc:
        raise DeploymentError(
            f"Atomic replacement committed for {destination}, but directory durability could not be verified"
        ) from exc


def _command(args: argparse.Namespace) -> int:
    try:
        if args.command == "check-stopped":
            assert_app_stopped(args.app, lsof=args.lsof)
        elif args.command == "install":
            atomic_install(args.source, args.destination, app=args.app, lsof=args.lsof)
        elif args.command == "stage":
            print(stage_copy(args.source, args.destination))
        elif args.command == "replace":
            staged = Path(args.staged)
            destination = Path(args.destination)
            if not staged.is_file():
                raise DeploymentError(f"Staged deployment file is missing: {staged}")
            if args.app is not None:
                assert_app_stopped(args.app, lsof=args.lsof)
            if staged.parent != destination.parent:
                raise DeploymentError("Staged file and destination must share a directory")
            try:
                os.replace(staged, destination)
            except BaseException as exc:
                raise DeploymentError(f"Atomic replacement failed before commit for {destination}") from exc
            try:
                _fsync_directory(destination.parent)
            except BaseException as exc:
                raise DeploymentError(
                    f"Atomic replacement committed for {destination}, but directory durability could not be verified"
                ) from exc
        return 0
    except (DeploymentError, OSError) as exc:
        print(f"atomic-deploy: {exc}", file=sys.stderr)
        return 1


def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    stopped = subparsers.add_parser("check-stopped")
    stopped.add_argument("app", type=Path)
    stopped.add_argument("--lsof", default="/usr/sbin/lsof")

    install = subparsers.add_parser("install")
    install.add_argument("source", type=Path)
    install.add_argument("destination", type=Path)
    install.add_argument("--app", type=Path)
    install.add_argument("--lsof", default="/usr/sbin/lsof")

    stage = subparsers.add_parser("stage")
    stage.add_argument("source", type=Path)
    stage.add_argument("destination", type=Path)

    replace = subparsers.add_parser("replace")
    replace.add_argument("staged", type=Path)
    replace.add_argument("destination", type=Path)
    replace.add_argument("--app", type=Path)
    replace.add_argument("--lsof", default="/usr/sbin/lsof")
    return _command(parser.parse_args(argv))


if __name__ == "__main__":
    raise SystemExit(main())
