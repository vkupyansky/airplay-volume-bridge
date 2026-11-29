"""Verify the disk image payload without modifying the installed receiver."""

import ctypes
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
from collections.abc import Sequence
from pathlib import Path

import portable_controller as portable
import service
import test_receiver_protocol as protocol


def verify_installation(payload: Path) -> None:
    service.LABEL = f"local.airplay-bridge-dmg-test-{uuid.uuid4().hex}"
    domain = f"gui/{os.getuid()}"
    target = f"{domain}/{service.LABEL}"

    def temporary_runner(arguments: Sequence[str]) -> subprocess.CompletedProcess[str]:
        if list(arguments[:2]) == [service.LAUNCHCTL, "enable"]:
            assert list(arguments[2:]) == [target]
            return subprocess.CompletedProcess(arguments, 0, "", "")
        return service.run_command(arguments)

    class RejectReadiness(portable.PortableService):
        def _wait_ready(self, port: int) -> None:
            raise service.ServiceError("simulated post-install failure")

    with tempfile.TemporaryDirectory(prefix="bridge-dmg-verify-") as directory:
        temporary = Path(directory)
        home = temporary / "test-home"
        home.mkdir(mode=0o700)
        source = temporary / "source"
        config_directory = source / "config"
        config_directory.mkdir(parents=True)
        (source / "bin").symlink_to(payload / "bin", target_is_directory=True)
        (source / "controller").symlink_to(payload / "controller")
        port = protocol.free_port()
        config_text = (
            'general = { name = "Bridge DMG Test"; port = '
            + str(port)
            + '; interface = "lo0"; output_backend = "coreaudio"; '
            + 'ignore_volume_control = "yes"; };\n'
            + 'sessioncontrol = { allow_session_interruption = "no"; };\n'
        )
        (config_directory / "receiver.conf").write_text(config_text)
        install = portable.PortableService(
            home, uid=os.getuid(), runner=temporary_runner
        )
        try:
            install.install(source)
            assert install._check() == port
            assert install._ready(install._registration(), port)
            version = subprocess.check_output(
                [install.paths.cli, "version"], text=True
            ).strip()
            assert version == "AirPlay Volume Bridge " + service.VERSION
            marker = install.paths.bin / "rollback-marker"
            marker.write_text("previous version")
            unsuccessful = RejectReadiness(
                home, uid=os.getuid(), runner=temporary_runner
            )
            try:
                unsuccessful.install(source)
            except service.ServiceError as failure:
                assert str(failure) == "simulated post-install failure", str(failure)
            else:
                raise AssertionError("Rollback test did not trigger")
            assert marker.read_text() == "previous version"
            assert install.paths.config.read_text() == config_text
            install._wait_ready(port)
            print("Package install, launchd/RTSP and rollback verified.")
        finally:
            install._bootout()
        assert install._registration() is None


def verify_ffmpeg(payload: Path) -> None:
    libraries = list((payload / "bin/lib").glob("libavcodec.*.dylib"))
    assert len(libraries) == 1, libraries
    codec = ctypes.CDLL(str(libraries[0]))
    codec.avcodec_license.restype = ctypes.c_char_p
    license_text = codec.avcodec_license()
    assert license_text == b"LGPL version 2.1 or later", license_text
    codec.avcodec_find_decoder_by_name.argtypes = [ctypes.c_char_p]
    codec.avcodec_find_decoder_by_name.restype = ctypes.c_void_p
    assert codec.avcodec_find_decoder_by_name(b"alac"), "ALAC decoder is absent"
    print("Verified the bundled LGPL FFmpeg library and ALAC decoder.")


def main() -> int:
    source_payload = Path(sys.argv[1])
    verify_ffmpeg(source_payload)
    protocol.BINARY = source_payload / "bin/receiver"
    suite = unittest.defaultTestLoader.loadTestsFromModule(protocol)
    if not unittest.TextTestRunner(verbosity=1).run(suite).wasSuccessful():
        return 1
    verify_installation(source_payload)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
