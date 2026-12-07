#!/usr/bin/env python3
"""Stage arm64 receiver executables and their relocatable library closure."""

import argparse
import re
import shutil
import subprocess
from collections import deque
from dataclasses import dataclass
from pathlib import Path

BREW = Path("/opt/homebrew")
BREW_VERSIONS = {"libconfig": "1.8.3", "popt": "1.19"}
OPENSSL_LIBRARIES = frozenset({"libcrypto", "libssl"})
FFMPEG_LIBRARIES = frozenset(
    {"libavcodec", "libavformat", "libavutil", "libswresample"}
)
SYSTEM_ROOTS = ("/System/Library/", "/usr/lib/")
DYLIB_COMMANDS = {
    "LC_LOAD_DYLIB",
    "LC_LOAD_WEAK_DYLIB",
    "LC_REEXPORT_DYLIB",
    "LC_LOAD_UPWARD_DYLIB",
    "LC_LAZY_LOAD_DYLIB",
}
LOAD_COMMAND = re.compile(r"^\s*cmd (LC_\w+)\s*$")
LOAD_PATH = re.compile(r"^\s*(?:name|path) (.+) \(offset \d+\)\s*$")


@dataclass(frozen=True)
class MachO:
    dependencies: tuple[str, ...]
    rpaths: tuple[str, ...]
    install_name: str | None


def run(*args: str | Path) -> str:
    return subprocess.check_output(args, text=True)


def load_commands(path: Path) -> MachO:
    current = ""
    dependencies = []
    rpaths = []
    install_name = None
    for line in run("/usr/bin/otool", "-arch", "arm64", "-l", path).splitlines():
        command = LOAD_COMMAND.fullmatch(line)
        if command:
            current = command[1]
            continue
        value = LOAD_PATH.fullmatch(line)
        if not value:
            continue
        if current in DYLIB_COMMANDS:
            dependencies.append(value[1])
        elif current == "LC_RPATH":
            rpaths.append(value[1])
        elif current == "LC_ID_DYLIB":
            install_name = value[1]
    if not dependencies:
        raise ValueError(f"No Mach-O dylib dependencies found in {path}")
    return MachO(tuple(dependencies), tuple(rpaths), install_name)


def resolve_dependency(
    path: str,
    source: Path,
    commands: MachO,
    portable_libraries: dict[Path, frozenset[str]],
) -> Path:
    candidates = [Path(path)]
    if path.startswith("@loader_path/"):
        candidates = [source.parent / path.removeprefix("@loader_path/")]
    elif path.startswith("@rpath/"):
        candidates = []
        for rpath in commands.rpaths:
            rpath = rpath.replace("@loader_path", str(source.parent))
            candidates.append(Path(rpath) / path.removeprefix("@rpath/"))
    resolved = {candidate.resolve() for candidate in candidates if candidate.is_file()}
    if len(resolved) != 1:
        raise ValueError(f"Cannot resolve {path} from {source}: {sorted(resolved)}")
    dependency = resolved.pop()
    allowed = portable_libraries.get(dependency.parent, frozenset())
    if dependency.name.split(".", 1)[0] in allowed:
        return dependency
    if dependency.is_relative_to(BREW / "Cellar"):
        formula, version, *_ = dependency.relative_to(BREW / "Cellar").parts
        if BREW_VERSIONS.get(formula) == version:
            return dependency
    raise ValueError(f"Unexpected non-system dependency {dependency} from {source}")


def collect(
    roots: dict[Path, Path],
    library_dir: Path,
    portable_libraries: dict[Path, frozenset[str]],
) -> tuple[dict[Path, Path], dict[Path, tuple[MachO, dict[str, Path]]]]:
    destinations = dict(roots)
    names = set(roots.values())
    objects = {}
    todo = deque(roots)
    while todo:
        source = todo.popleft()
        if run("/usr/bin/lipo", "-archs", source).strip() != "arm64":
            raise ValueError(f"Expected a thin arm64 binary: {source}")
        commands = load_commands(source)
        dependencies = {}
        for name in commands.dependencies:
            if name.startswith(SYSTEM_ROOTS):
                continue
            library = resolve_dependency(name, source, commands, portable_libraries)
            if library not in destinations:
                target = library_dir / library.name
                if target in names:
                    raise ValueError(f"Conflicting dylib basenames: {library.name}")
                names.add(target)
                destinations[library] = target
                todo.append(library)
            dependencies[name] = destinations[library]
        objects[source] = (commands, dependencies)
    return destinations, objects


def rewrite(
    source: Path,
    target: Path,
    commands: MachO,
    dependencies: dict[str, Path],
    library_dir: Path,
) -> None:
    shutil.copyfile(source, target)
    target.chmod(0o755)
    flags: list[str] = []
    for original, bundled in dependencies.items():
        prefix = "@loader_path/"
        if target.parent != library_dir:
            prefix += "lib/"
        flags.extend(("-change", original, prefix + bundled.name))
    if commands.install_name:
        flags.extend(("-id", "@loader_path/" + target.name))
    for rpath in dict.fromkeys(commands.rpaths):
        flags.extend(("-delete_rpath", rpath))
    if flags:
        run("/usr/bin/install_name_tool", *flags, target)
    run("/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", target)


def verify(destinations: dict[Path, Path], library_dir: Path) -> None:
    bundled_libraries = {
        path for path in destinations.values() if path.parent == library_dir
    }
    for binary in destinations.values():
        commands = load_commands(binary)
        if commands.rpaths:
            raise ValueError(
                f"Found unexpected runpaths in {binary}: {commands.rpaths}"
            )
        expected_install_name = "@loader_path/" + binary.name
        if commands.install_name and commands.install_name != expected_install_name:
            raise ValueError(
                f"Unexpected install name in {binary}: {commands.install_name}"
            )
        for name in commands.dependencies:
            if name.startswith(SYSTEM_ROOTS):
                continue
            if not name.startswith("@loader_path/"):
                raise ValueError(f"Found an external dependency in {binary}: {name}")
            resolved = (binary.parent / name.removeprefix("@loader_path/")).resolve()
            if resolved not in bundled_libraries or not resolved.is_file():
                raise ValueError(f"Could not find {name} while verifying {binary}")
        run("/usr/bin/codesign", "--verify", "--strict", binary)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--receiver", type=Path, required=True)
    parser.add_argument("--helper", type=Path, required=True)
    parser.add_argument("--ffmpeg-prefix", type=Path, required=True)
    parser.add_argument("--openssl-prefix", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    library_dir = output / "lib"
    roots = {
        args.receiver.resolve(strict=True): output / "receiver",
        args.helper.resolve(strict=True): output / "mac-volume",
    }
    ffmpeg = args.ffmpeg_prefix.resolve(strict=True)
    openssl = args.openssl_prefix.resolve(strict=True)
    if ffmpeg == openssl or any(
        path.is_relative_to(BREW) for path in (ffmpeg, openssl)
    ):
        raise ValueError("Separate FFmpeg and OpenSSL build prefixes are required")
    portable_libraries = {
        ffmpeg / "lib": FFMPEG_LIBRARIES,
        openssl / "lib": OPENSSL_LIBRARIES,
    }
    destinations, objects = collect(roots, library_dir, portable_libraries)
    for directory, expected in portable_libraries.items():
        linked = {
            path.name.split(".", 1)[0]
            for path in destinations
            if path.parent == directory
        }
        if linked != expected:
            raise ValueError(
                f"Unexpected library closure for {directory}: {sorted(linked)}"
            )
    library_dir.mkdir(parents=True, exist_ok=False)
    for source, target in destinations.items():
        commands, dependencies = objects[source]
        rewrite(source, target, commands, dependencies, library_dir)
    verify(destinations, library_dir)
    package_versions = sorted(
        {
            str(path.parent.parent.relative_to(BREW / "Cellar"))
            for path in destinations
            if path.is_relative_to(BREW / "Cellar")
        }
    )
    library_count = len(destinations) - len(roots)
    print(f"Verified {len(roots)} executables and {library_count} dylibs")
    for version in package_versions:
        print(version)


if __name__ == "__main__":
    main()
