"""Install or verify the self-contained desktop distribution."""

from __future__ import annotations

import argparse
import os
import plistlib
import shutil
import stat
import sys
import tempfile
from collections.abc import Sequence
from pathlib import Path

from service import (
    LAUNCHCTL,
    VERSION,
    Service,
    ServiceError,
    atomic_write,
    ensure_directory,
    require_private,
)

LAUNCHER = b"""#!/bin/sh
set -eu
bin_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)"
exec "$bin_dir/controller" "$@"
"""


def existing_private_file(path: Path) -> bytes | None:
    if not (path.exists() or path.is_symlink()):
        return None
    require_private(path, directory=False)
    return path.read_bytes()


def restore_file(path: Path, previous: bytes | None) -> None:
    if previous is None:
        path.unlink(missing_ok=True)
    else:
        atomic_write(path, previous, 0o600)


class PortableService(Service):
    def verify(self, source: Path) -> None:
        self._validate_payload(
            source / "bin/receiver",
            source / "bin/mac-volume",
            source / "config/receiver.conf",
        )
        print("Приёмник, конфигурация и аудиовыход проверены.")

    def install(self, source: Path) -> None:
        source = source.resolve(strict=True)
        self.verify(source)
        for directory in (
            self.paths.root,
            self.paths.bin,
            self.paths.config_dir,
            self.paths.logs,
        ):
            ensure_directory(directory)
        self.paths.agents.mkdir(mode=0o700, parents=True, exist_ok=True)
        agents_info = self.paths.agents.lstat()
        if (
            not stat.S_ISDIR(agents_info.st_mode)
            or agents_info.st_uid != os.getuid()
            or agents_info.st_mode & 0o022
        ):
            raise ServiceError("Неверные владелец, тип или права каталога LaunchAgents")

        with self._lock(), tempfile.TemporaryDirectory(
            prefix=".prepare-", dir=self.paths.root
        ) as temporary:
            staging = Path(temporary)
            prepared = staging / "bin"
            previous_bin = self.paths.root / ".previous-dmg-bin"
            if previous_bin.exists() or previous_bin.is_symlink():
                raise ServiceError(
                    "Сохранена прежняя версия после незавершённой установки. "
                    "Сначала проверь копию .previous-dmg-bin в каталоге службы."
                )
            old_config = existing_private_file(self.paths.config)
            old_plist = existing_private_file(self.paths.plist)
            configuration = old_config
            if configuration is None:
                configuration = (source / "config/receiver.conf").read_bytes()
            config_file = staging / "receiver.conf"
            atomic_write(config_file, configuration, 0o600)
            shutil.copytree(source / "bin", prepared)
            for path in [prepared, *prepared.rglob("*")]:
                path.chmod(0o700)
            controller = (
                Path(sys.executable) if getattr(sys, "frozen", False)
                else source / "controller"
            )
            shutil.copyfile(controller, prepared / "controller")
            (prepared / "controller").chmod(0o700)
            atomic_write(prepared / self.paths.cli.name, LAUNCHER, 0o700)
            port = self._validate_payload(
                prepared / "receiver", prepared / "mac-volume", config_file
            )
            disabled = self._disabled()
            removed = self._bootout()
            try:
                self.paths.bin.rename(previous_bin)
                prepared.rename(self.paths.bin)
                if old_config is None:
                    atomic_write(self.paths.config, configuration, 0o600)
                atomic_write(self.paths.plist, self._plist(), 0o600)
                if not disabled:
                    self._checked([LAUNCHCTL, "enable", self.target])
                    self._bootstrap(after_bootout=removed)
                    self._wait_ready(port)
            except (OSError, ServiceError) as failure:
                try:
                    if previous_bin.exists():
                        try:
                            self._bootout()
                        finally:
                            if self.paths.bin.exists():
                                self.paths.bin.rename(staging / "failed")
                            previous_bin.rename(self.paths.bin)
                            if old_config is None:
                                self.paths.config.unlink(missing_ok=True)
                            restore_file(self.paths.plist, old_plist)
                    if removed:
                        self._bootstrap(after_bootout=True)
                except (OSError, ServiceError) as rollback:
                    raise ServiceError(
                        f"Установка не завершена: {failure}\nВосстановление: {rollback}"
                    ) from failure
                raise
            shutil.rmtree(previous_bin)
        if disabled:
            print("Служба установлена. Ранее отключённый автозапуск сохранён.")
        else:
            print("Служба установлена и готова. Выбери Mac Volume Bridge в AirPlay.")

    def uninstall(self) -> None:
        if not self.paths.root.exists():
            super().uninstall()
            return
        with self._lock():
            self._stop()
            if self.paths.bin.exists():
                require_private(self.paths.bin, directory=True)
                for binary in (
                    self.paths.receiver,
                    self.paths.helper,
                    self.paths.cli,
                    self.paths.bin / "controller",
                ):
                    binary.unlink(missing_ok=True)
                libraries = self.paths.bin / "lib"
                if libraries.exists():
                    require_private(libraries, directory=True)
                    shutil.rmtree(libraries)
            self.paths.plist.unlink(missing_ok=True)
        print("Служба удалена, настройки сохранены.")


def main(arguments: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="AirPlay Volume Bridge")
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("install", "verify"):
        subcommand = commands.add_parser(command)
        subcommand.add_argument("--source", type=Path, required=True)
    operations = (
        "version", "status", "check", "start", "stop", "restart", "logs", "uninstall"
    )
    for command in operations:
        commands.add_parser(command)
    options = parser.parse_args(arguments)
    service = PortableService(Path.home(), uid=os.getuid())
    try:
        if options.command in ("install", "verify"):
            getattr(service, options.command)(options.source)
        elif options.command == "version":
            print("AirPlay Volume Bridge " + VERSION)
        else:
            getattr(service, options.command)()
    except (ServiceError, OSError, ValueError, plistlib.InvalidFileException) as error:
        print("Ошибка: " + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
