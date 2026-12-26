[![ux581-linux-stack: a Linux kernel arranged by how the laptop runs it](.github/cover.webp)](https://blackjackiq.github.io)

# ux581-linux-stack

This repository builds the system under the desktop of an ASUS ZenBook Pro Duo: a kernel trained on recordings of real work, a `systemd` cut from 2010 files to 838, and 69 everyday packages compiled for this one processor. Start here if you want to see how far a single laptop can be tuned.

[![CI](https://github.com/BlackJackIQ/ux581-linux-stack/actions/workflows/ci.yml/badge.svg)](https://github.com/BlackJackIQ/ux581-linux-stack/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/BlackJackIQ/ux581-linux-stack)](https://github.com/BlackJackIQ/ux581-linux-stack/releases)
[![License: GPL-2.0](https://img.shields.io/badge/license-GPL--2.0-blue.svg)](LICENSE)

## Technical overview

Bespoke Arch Linux low-level OS stack for **ASUS ZenBook Pro Duo UX581GV** (i7-9750H, UHD 630 + RTX 2060 Mobile 80W, Samsung PM981 NVMe, Intel AX200, direct UEFI EFISTUB). See [CHANGELOG.md](CHANGELOG.md) for release history:

1. **Custom Linux 7.4+ Kernel Pipeline (`kernel/`):**
   - Based on CachyOS Linux 7.4 + **BORE** scheduler, `PREEMPT_LAZY`, `HZ=300`, `NO_HZ_IDLE`, `KERNEL_LZ4`, `BBRv3`, `TEO`, `PCIEASPM_PERFORMANCE`, uncompressed modules, embedded `intel-ucode`, `Clang ThinLTO + AutoFDO + Propeller`, and optional `--rust` (`CONFIG_RUST=y` compiled cleanly on `rustc 1.103.0-nightly` / `LLVM 23.1.8` + `Clang 23.1.7 ThinLTO`).
   - Trims ~92% of unused kernel symbols (`1246 =y / 157 =m` with `CONFIG_RUST=y`, `1239 =y / 156 =m` without) with automated `.config` verification (`828` symbols, `0` mismatches via `--config-only`) and `.MTREE` `root:root` validation.
   - Includes a custom C patch for `drivers/hid/hid-input.c` adding `HID_BATTERY_QUIRK_IGNORE` for dual ELAN I2C touchscreens (`04F3:29A1`, `04F3:29B6`) — verified live in `upower` to eliminate both phantom `0%` stylus batteries.
   - Paired with the 6-stage automated LBR training harness (`ux581-optimize`) covering NVMe `O_DIRECT`/ext4 `fast_commit`, BORE bursty+heavy scheduling, BBRv3+FQ TCP/UDP/AF_UNIX, UHD 630 VA-API + RTX 2060 NVENC, PipeWire DSP, and `/dev/ntsync`.

2. **Trimmed Native 2-Pass GCC PGO `systemd 262.3-3.10` (`systemd/`):**
   - Arch `core/systemd` PKGBUILD tailored for desktop UX581GV (`-O3 -march=native -falign-functions=32 -fno-semantic-interposition -flto=auto`, **2-pass Meson/GCC PGO** `-Db_pgo=generate` → live local dry-run profiling of PID 1 `systemd --test`, `systemctl`, `journalctl`, `udevadm`, `resolvectl`, `loginctl`, `busctl`, `systemd-analyze`, `tmpfiles`, `sysusers`, `hwdb` yielding **`754` `.gcda` profiles** → `-Db_pgo=use`, keeping `systemd-boot` EFI safely on `b_pgo=off`, `lz4` default compression, Quad9 DoT + disabled mDNS/LLMNR baked in).
   - Removes unused server/container/crypto daemons (`networkd`, `timesyncd`, `homed`, `machined`, `portabled`, `nspawn`, `vmspawn`, `importd`, `sysupdate`, `repart`, `oomd`, `pstore`, `binfmt`, `hibernate`, `tpm2`, `fido2`, `libcryptsetup`, `apparmor`, `audit`, `bpf-framework`, `tests`, `man`) **plus** `coredump`, `backlight`, and `rfkill` (now replaced by native Rust `ux581-coredump` & `ux581-early` in `ux581-rs v1.1.0`).
   - Reduces `systemd` package from **`2010` → `838` files (`-58.3%`)** and **`40.99` → `27.63 MiB` (`-32.6%`)**, cutting 7 unused early-boot generators while preserving `systemd-userdbd` (GDM 51), `systemd-resolved`, `hwdb`, and `systemd-boot` EFI fallback. Combined with `linux-ux581gv 7.4.0-1` AutoFDO+Propeller (`CONFIG_RUST=y`), live userspace boot to `graphical.target` dropped from **`523 ms` → `320 ms` (`-38.8%`)** with `0` failed units.

3. **69-Package Native `-O3 -march=native` + PGO + LLVM BOLT Userspace Builder (`userspace/`):**
   - `rebuild-hot.sh`: builds 69 hot userspace packages directly in RAM `/tmp` (including **10** 2-pass GCC PGO targets — `mesa`, `gtk4`, `gjs`, `freetype2`, `harfbuzz`, `pixman`, `sqlite`, `zstd`, `zlib-ng`, `pcre2` — and **4** Rust nightly `build-std` Fat-LTO PGO tools: `ripgrep`, `jaq`, `sudo-rs`, `paru`).
   - Includes custom headless PGO training harnesses (`mesa-pgo-bench.c`, `gtk4-pgo.node`, `gfx-bench.js`).
   - Curated `LLVM BOLT` (`-fno-reorder-blocks-and-partition -Wl,--emit-relocs -Wl,-z,nopack-relative-relocs`, strictly excluding core boot `.so` libraries and `--icf=all`).

4. **Deterministic Optimus MangoHud Patch & Capsule Configs (`mangohud/`):**
   - `mangohud/ux581-capsule.patch` (mirrored in `userspace/patches/ux581-mangohud-capsule.patch`): adds deterministic `std::stable_sort` in `src/gpu.cpp` (`i915`/`xe` -> idx `0`, discrete -> idx `1`, tie-broken by `pci_dev`) plus `i915` RC6/RAPL/fdinfo readout so `GPU` and `iGPU` rows never swap across boots, paired with identical `MangoHud.conf` and `mangoapp.conf` (`gpu_list=1,0`, `gpu_text=GPU,iGPU`).

5. **Hardware & System Tuning Configs (`etc-configs/`):**
   - NVIDIA Open 620 power/UVM stability (`NVreg_InitializeSystemMemoryAllocations=1`), Linux 7.3+ `zram0` udev ordering (`queue/iostats=0` before `queue/read_ahead_kb=0`), 1000 Hz USB mouse autosuspend lock, RAPL udev rules, `sysctl` network/VM tuning, and Pacman drift/native-watch hooks.

## Hardware Warning

This repository is engineered specifically for the **ASUS UX581GV** (Coffee Lake-H, no Intel CET, no LUKS2, no TPM2, `i915.enable_fbc=0`, `i915.enable_psr=0`). Always keep stock rollback packages before installing a custom kernel or `systemd`.

## Related Repositories

- [`BlackJackIQ/ux581-ec-rs`](https://github.com/BlackJackIQ/ux581-ec-rs) — Native Rust-for-Linux 7.4 kernel driver (`/dev/ux581-ec`) replacing `acpi_call-dkms`.
- [`BlackJackIQ/ux581-efi`](https://github.com/BlackJackIQ/ux581-efi) — Minimal 10 KB `no_std` Rust UEFI fallback bootloader (`EFI_LOAD_FILE2_PROTOCOL`).
- [`BlackJackIQ/ux581-gnome-shell-51`](https://github.com/BlackJackIQ/ux581-gnome-shell-51) — 7 GNOME Shell 51 ESM extensions and 4-stage PipeWire LV2 speaker DSP chain.

## License

GPL-2.0-only — see [LICENSE](LICENSE).
