[![Русский](https://img.shields.io/badge/%D0%A0%D1%83%D1%81%D1%81%D0%BA%D0%B8%D0%B9-181717?style=for-the-badge)](README.ru.md)

# AirPlay Volume Bridge

A local macOS service that receives music from an iPhone over AirPlay and lets
the phone's volume slider and buttons control the Mac's system volume.

**[Download the DMG](https://github.com/vkupyansky/airplay-volume-bridge/releases/download/v0.2.0/AirPlay-Volume-Bridge-0.2.0-arm64.dmg)** · [Release and SHA256SUMS](https://github.com/vkupyansky/airplay-volume-bridge/releases/tag/v0.2.0)

## Features

- Stream Apple Music from an iPhone to the Mac's speakers.
- Control the Mac's system volume from the phone, including mute.
- Control compatible multi-output devices, such as built-in speakers paired with an analog subwoofer.
- One native C process, with no separate process for each button press.
- Login startup and crash recovery managed by launchd.
- No iPhone app, cloud service, account or connection password.
- Readiness checks, service controls and the macOS system log.

## Install and run

The DMG requires Apple Silicon and macOS 27.2 or later. It includes its runtime
and was tested on macOS 27.2.1.

1. Open the DMG, then open the AirPlay Volume Bridge installer and click **Install**.
2. If macOS blocks the unnotarized installer, verify its SHA-256 against the release.
   Open **System Settings → Privacy & Security → Open Anyway** after the first
   attempted launch and confirm. [Apple's instructions](https://support.apple.com/en-us/102445)

### Build from source

Building requires Xcode Command Line Tools, Homebrew and Python 3.15.

Extract the release archive, open a terminal in its directory and run:

```sh
brew install autoconf automake pkgconf libconfig popt openssl@3 ffmpeg python@3.15
make install
```

The build downloads Shairport Sync 5.6.3, verifies SHA-256 and applies local
patches. Existing Homebrew dependencies are retained. Binaries are built on
your Mac; the archive does not include prebuilt executables.

Installation places the service separately from the source checkout, starts it
and enables login startup. Administrator access is not required. Reinstallation
preserves configuration and an explicit user-disabled state.

## Usage

1. Connect the iPhone and Mac to the same Wi-Fi network.
2. Play a track in Apple Music on the iPhone.
3. Select **Mac Volume Bridge** in the AirPlay list.
4. Adjust the iPhone's volume slider or buttons. The Mac's system volume changes.

No password is required. Other devices on the same network can connect;
use the service on a trusted home network and do not expose its port to the internet.

The installed service controls work even after removing the source checkout:

```sh
BRIDGE="$HOME/Library/Application Support/airplay-volume-bridge/bin/airplay-volume-bridge"
"$BRIDGE" status
```

| Command | Action |
| --- | --- |
| `start` | Start the service and enable login startup |
| `stop` | Stop the service and disable login startup |
| `restart` | Restart gracefully |
| `status` | Show registration, process state and RTSP readiness |
| `check` | Validate files, configuration, dependencies and audio output |
| `logs` | Show the service's events from the last hour |
| `version` | Show the version |
| `uninstall` | Remove the service, preserving configuration and data |

To update, open the new DMG or run `make install` from the new source release.
After an earlier `stop`, run `start` explicitly.

## Checks

Development also requires [uv](https://docs.astral.sh/uv/).
Tool versions are pinned in `uv.lock`.

```sh
make check
```

This builds the C code with warnings as errors and runs tests, strict type
checking, Ruff and static analysis. The protocol test uses a separate local
port and does not change volume. Installed-service and iPhone scenarios
are described in the [testing guide](docs/testing.md) (Russian).

## Limitations

- Uses standard AirPlay with one audio stream. AirPlay 2 and multiroom are disabled.
- This is a separate receiver; select its own entry in the AirPlay list.
- Control flows from iPhone to Mac. Mac volume keys do not necessarily move the iPhone slider.
- Requires an audio output with software volume control. HDMI and some USB DACs may
  not provide it; the service reports an error instead of claiming success.
- Source installations depend on Homebrew libraries. The DMG bundles its runtime.
- The DMG is ad hoc signed and has no Apple notarization.
- Connection after Mac sleep and wake has not yet been verified.

### Volume keys on a multi-output device

Create and select a multi-output device in Audio MIDI Setup. Each member
needs software volume control. Start the optional helper in Terminal.

```sh
"$HOME/Library/Application Support/airplay-volume-bridge/bin/mac-volume" watch-keys
```

Grant Input Monitoring and Accessibility in macOS privacy settings if needed.
The helper handles the volume and mute keys while its selected multi-output
device is active. Press `Ctrl+C` to stop it. The installer starts the AirPlay
receiver only. To switch outputs when plugging in an analog cable, see the
[optional device UID arguments](docs/architecture.md#громкость).

## Documentation

The technical guides are maintained in Russian:

- [Architecture and file locations](docs/architecture.md).
- [Checks and verification limits](docs/testing.md).
- [Release preparation](docs/release.md).

## License

The project's code and patches use [MIT](LICENSE).
The receiver is based on Shairport Sync. See [NOTICE](NOTICE) for the
third-party components. The release includes corresponding library sources
and the DMG includes their license notices.
