# Changelog

All notable changes to `ux581-linux-stack` are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/).

## [Unreleased] - 2026-12-24

### Added
- `build-ux581gv-kernel.sh`: fetches the matching `nvidia-utils` before the long build and installs it in the same transaction as the kernel module.
- One build at a time: kernel and hot-package scripts share a lock.
- `kernel.core_sort_vma=1`: truncated dumps of large programs keep their stacks.

### Changed
- License of my own files: MIT. The files in `systemd/` that come from Arch Linux keep their licenses, see `systemd/README.md`.
- README: plain words, a warning about running this on other hardware, and the right order of the graphics chips.
- MangoHud capsule: the iGPU row is above the GPU row (`gpu_list=0,1`, `gpu_text=iGPU,GPU`).

### Fixed
- `rebuild-hot.sh`: when a package moves one of its git sources to another address, the cached clone is repointed instead of failing the build (seen with `libliftoff` in `gamescope` 3.17.4).

## [7.4.0-4] - 2026-12-22

### Fixed
- Added deterministic `std::stable_sort` GPU ordering (`i915`/`xe` -> idx `0`, discrete -> idx `1`, tie-broken by `pci_dev`) to `ux581-mangohud-capsule.patch` (`src/gpu.cpp`) so Optimus `GPU`/`iGPU` rows no longer swap across boots or `mangohud 0.8.4-1.10` rebuilds.

### Added
- Published `mangohud/` containing `ux581-capsule.patch`, sanitized `MangoHud.conf` / `mangoapp.conf` (`gpu_list=1,0`, `gpu_text=GPU,iGPU`), and `mangohud/README.md`.

## [7.4.0-3] - 2026-12-21

### Changed
- Split backlight shutdown persistence out of `ux581-early-hw.service` (`rfkill` only) into a dedicated `ux581-backlight-save.service` (`WantedBy=sysinit.target`, `RequiresMountsFor=/var/lib/ux581-early`, `After=local-fs.target`, `Before=shutdown.target`).
- Hardened `10-wave1.conf` (`systemd-udev-trigger.service` drop-in) back to `Type=oneshot` + `RemainAfterExit=yes` with `--settle` on `backlight`/`leds` so backlight restore deterministically finishes before `upowerd`/`mutter`.
- Split `66-ux581-backlight.rules` into explicit per-device rules and tightened `65-ux581-ec.rules` (`/dev/ux581-ec`) from `0644` to `0600 root:root`.
- Added GitHub Actions CI (`bash -n`, `shellcheck -S error`, config/unit validation) and Dependabot config.

## [7.4.0-2] - 2026-12-21

### Added
- Final `linux-ux581gv 7.4.0-1` AutoFDO + Propeller build with `CONFIG_RUST=y` enabled by default (`1246 =y / 157 =m`), automatic post-install `ux581_ec_rs.ko` rebuild in `build-ux581gv-kernel.sh`, and live removal of `acpi_call-dkms`/`dkms`.
- 2-pass Meson/GCC PGO native `systemd 262.3-3.10` (`754` `.gcda` profiles, `2010 -> 838` files `-58.3%`, `40.99 -> 27.63 MiB`, `320 ms` to `graphical.target`).
- `66-ux581-backlight.rules` for early udev backlight restore before `upowerd`/`mutter`.

### Fixed
- Fixed `--rust`/`--no-rust`/`--rc` flag forwarding in `ux581-optimize.sh` (`cmd_kernel_autofdo` and `cmd_kernel_propeller`).
- Refined local ELAN phantom-battery C patch to declare `I2C_DEVICE_ID_ASUS_UX581GV_{SCREENPAD,TOUCHSCREEN}` in `drivers/hid/hid-ids.h`.

## [7.4.0-1] - 2026-12-21

### Added
- Initial public release of the Linux 7.4+ AutoFDO+Propeller kernel builder, trimmed `systemd 262.3` PKGBUILD, 69-package PGO+BOLT userspace builder (`rebuild-hot.sh`), and `etc-configs/` tuning set.
