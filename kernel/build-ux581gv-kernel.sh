#!/usr/bin/env bash
# ASUS UX581GV Bespoke Kernel Builder (linux-ux581gv)
# Modes:
#   ./build-ux581gv-kernel.sh                              -> standard zero-overhead combat build
#   ./build-ux581gv-kernel.sh --pass2a                     -> instrumented AutoFDO + dbg build (ready for LBR record)
#   ./build-ux581gv-kernel.sh --autofdo <afdo> [--prep-propeller]
#   ./build-ux581gv-kernel.sh --propeller <afdo> <prop_dir> -> final AutoFDO + Propeller combat build (removes -dbg)
# Extra flags:
#   --config-only  -> patch PKGBUILD, run makepkg -o (extract + prepare), verify .config, no build/install
#   --rc           -> use linux-cachyos-rc (7.4-rcN) instead of stable linux-cachyos (7.3.x profiles are stale there)
#   --rust         -> enable CONFIG_RUST=y (default: enabled for ux581_ec_rs.ko; disables mimalloc LD_PRELOAD for rustc)
#   --no-rust      -> disable CONFIG_RUST=y
#   --no-pull      -> do not git pull CachyOS upstream
set -euo pipefail
unset LD_PRELOAD

# One build at a time (hot packages / kernel / BOLT / bolt-restore): same lock as ux581-optimize.
# flock -o closes the lock fd for the script, so gpg-agent and other daemons cannot keep it held.
if [[ -z "${UX581_BUILD_LOCK_HELD:-}" ]]; then
  exec env UX581_BUILD_LOCK_HELD=1 flock --verbose -o -w 60 -E 75 "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ux581-build.lock" "$BASH" "$0" "$@"
fi

ROOT="$HOME/src/linux-ux581"
KDIR="$ROOT/ux581-kernel"
MODDB="$ROOT/ux581-modprobed.db"
PROF_DIR="$ROOT/profiles"
mkdir -p "$KDIR" "$PROF_DIR"

MODE="standard"
AUTOFDO_FILE=""
PROP_DIR=""
PREP_PROPELLER="no"
SYNC_UPSTREAM="yes"
CONFIG_ONLY="no"
ENABLE_RUST="yes"
BRANCH="linux-cachyos"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pass2a) MODE="pass2a"; shift ;;
    --autofdo) [[ $# -ge 2 ]] || { echo "--autofdo requires a profile path" >&2; exit 2; }; MODE="autofdo"; AUTOFDO_FILE="$2"; shift 2 ;;
    --prep-propeller) PREP_PROPELLER="yes"; shift ;;
    --propeller) [[ $# -ge 3 ]] || { echo "--propeller requires <afdo> <prop_dir>" >&2; exit 2; }; MODE="propeller"; AUTOFDO_FILE="$2"; PROP_DIR="$3"; shift 3 ;;
    --no-pull) SYNC_UPSTREAM="no"; shift ;;
    --config-only) CONFIG_ONLY="yes"; shift ;;
    --rust) ENABLE_RUST="yes"; shift ;;
    --no-rust) ENABLE_RUST="no"; shift ;;
    --rc) BRANCH="linux-cachyos-rc"; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [[ "$ENABLE_RUST" == "yes" ]]; then
  export RUSTUP_TOOLCHAIN="nightly"
fi

# Refresh module DB with any newly loaded modules while keeping existing safety entries
{
  [[ -f "$MODDB" ]] && cat "$MODDB"
  lsmod | awk 'NR>1 {print $1}'
} | sort -u > "${MODDB}.tmp" && mv "${MODDB}.tmp" "$MODDB"

if [[ "$SYNC_UPSTREAM" == "yes" ]]; then
  echo "=== Syncing CachyOS/linux-cachyos upstream ==="
  if ! git -C "$ROOT" pull --ff-only; then
    echo "ERROR: git pull --ff-only failed in $ROOT (pass --no-pull to build local tree)" >&2
    exit 1
  fi
fi
cp "$ROOT/$BRANCH/PKGBUILD" "$ROOT/$BRANCH/config" "$KDIR/"
if [[ "$BRANCH" == "linux-cachyos-rc" && "$MODE" =~ ^(autofdo|propeller)$ ]]; then
  echo "WARNING: --rc with 7.3.x AutoFDO/Propeller profiles: profiles are stale for 7.4-rc, expect mismatch warnings and lower gain" >&2
fi

AUTOFDO_ON="no"
AUTOFDO_NAME=""
PROPELLER_ON="no"
PROPELLER_PROFILES="no"
BUILD_DBG="no"

case "$MODE" in
  pass2a)
    AUTOFDO_ON="yes"
    BUILD_DBG="yes"
    ;;
  autofdo)
    [[ -f "$AUTOFDO_FILE" ]] || { echo "AutoFDO profile missing: $AUTOFDO_FILE" >&2; exit 1; }
    cp -f "$AUTOFDO_FILE" "$KDIR/ux581gv.afdo"
    AUTOFDO_ON="yes"
    AUTOFDO_NAME="ux581gv.afdo"
    if [[ "$PREP_PROPELLER" == "yes" ]]; then
      PROPELLER_ON="yes"
      BUILD_DBG="yes"
    fi
    ;;
  propeller)
    [[ -f "$AUTOFDO_FILE" ]] || { echo "AutoFDO profile missing: $AUTOFDO_FILE" >&2; exit 1; }
    [[ -f "$PROP_DIR/propeller_cc_profile.txt" && -f "$PROP_DIR/propeller_ld_profile.txt" ]] || {
      echo "Propeller profiles missing in $PROP_DIR" >&2; exit 1;
    }
    cp -f "$AUTOFDO_FILE" "$KDIR/ux581gv.afdo"
    cp -f "$PROP_DIR/propeller_cc_profile.txt" "$PROP_DIR/propeller_ld_profile.txt" "$KDIR/"
    AUTOFDO_ON="yes"
    AUTOFDO_NAME="ux581gv.afdo"
    PROPELLER_ON="yes"
    PROPELLER_PROFILES="yes"
    BUILD_DBG="no"
    ;;
esac

python3 - "$KDIR/PKGBUILD" "$MODDB" "$AUTOFDO_ON" "$AUTOFDO_NAME" "$PROPELLER_ON" "$PROPELLER_PROFILES" "$BUILD_DBG" "$ENABLE_RUST" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
moddb, afdo_on, afdo_name, prop_on, prop_prof, build_dbg, enable_rust = sys.argv[2:9]
s = p.read_text()

repls = [
    (': "${_cpusched:=cachyos}"', ': "${_cpusched:=bore}"'),
    (': "${_HZ_ticks:=1000}"', ': "${_HZ_ticks:=300}"'),
    (': "${_tickrate:=full}"', ': "${_tickrate:=idle}"'),
    (': "${_localmodcfg:=no}"', ': "${_localmodcfg:=yes}"'),
    (': "${_localmodcfg_path:="$XDG_DATA_HOME/modprobed-db/modprobed.db"}"', f': "${{_localmodcfg_path:="{moddb}"}}"'),
    (': "${_tcp_bbr3:=no}"', ': "${_tcp_bbr3:=yes}"'),
    (': "${_processor_opt:=}"', ': "${_processor_opt:=native}"'),
    (': "${_use_llvm_lto:=thin}"', ': "${_use_llvm_lto:=thin}"'),
    (': "${_build_nvidia_open:=no}"', ': "${_build_nvidia_open:=yes}"'),
    (': "${_build_debug:=no}"', f': "${{_build_debug:={build_dbg}}}"'),
    (': "${_autofdo:=no}"', f': "${{_autofdo:={afdo_on}}}"'),
    (': "${_autofdo_profile_name:=}"', f': "${{_autofdo_profile_name:={afdo_name}}}"'),
    (': "${_propeller:=no}"', f': "${{_propeller:={prop_on}}}"'),
    (': "${_propeller_profiles:=no}"', f': "${{_propeller_profiles:={prop_prof}}}"'),
    ('export KBUILD_BUILD_HOST=cachyos', 'export KBUILD_BUILD_HOST=ux581gv'),
    ('make "${BUILD_FLAGS[@]}" LSMOD="${_localmodcfg_path}" localmodconfig',
     'yes "" | make "${BUILD_FLAGS[@]}" LSMOD="${_localmodcfg_path}" localmodconfig >/dev/null'),
    ('make "${BUILD_FLAGS[@]}" prepare\n    yes "" | make "${BUILD_FLAGS[@]}" config >/dev/null',
     'make "${BUILD_FLAGS[@]}" olddefconfig >/dev/null\n    make "${BUILD_FLAGS[@]}" prepare'),
    ('make -C tools/bpf/bpftool vmlinux.h feature-clang-bpf-co-re=1',
     'grep -q "^CONFIG_DEBUG_INFO_BTF=y" .config && make -C tools/bpf/bpftool vmlinux.h feature-clang-bpf-co-re=1 || true'),
]
import re as _re
def _sub1(src, pat, repl, desc):
    out, n = _re.subn(pat, repl, src, count=1, flags=_re.M)
    assert n == 1, f"Missing/ambiguous PKGBUILD target ({desc}): {pat}"
    return out

for old, new in repls:
    if old in s:
        s = s.replace(old, new, 1)
    elif ': "${_' in old and ':=' in old:
        var = old.split(':=')[0].split('${')[-1]
        val = new.split(':=')[-1].rstrip('}"')
        s = _sub1(s, rf'^: "\$\{{{_re.escape(var)}:=[^}}]*\}}"', f': "${{{var}:={val}}}"', var)
    else:
        raise AssertionError(f"Missing target: {old}")

# Handle both 7.3 separate install line and 7.4 combined install line for optional BTF vmlinux.h
if 'install -Dt "$builddir" -m644 tools/bpf/bpftool/vmlinux.h' in s:
    s = s.replace(
        'install -Dt "$builddir" -m644 tools/bpf/bpftool/vmlinux.h',
        '[ -f tools/bpf/bpftool/vmlinux.h ] && install -Dt "$builddir" -m644 tools/bpf/bpftool/vmlinux.h || true',
        1,
    )
elif 'localversion.* version vmlinux tools/bpf/bpftool/vmlinux.h' in s:
    s = s.replace(
        'localversion.* version vmlinux tools/bpf/bpftool/vmlinux.h',
        'localversion.* version vmlinux\n    [ -f tools/bpf/bpftool/vmlinux.h ] && install -Dt "$builddir" -m644 tools/bpf/bpftool/vmlinux.h || true',
        1,
    )
else:
    raise AssertionError("Missing target: vmlinux.h install in _package-headers()")

s = _sub1(
    s,
    r'^if _is_lto_kernel && \[ "\$_use_lto_suffix" = "yes"\s*\]; then[\s\S]*?^fi',
    '_pkgsuffix=ux581gv',
    '_pkgsuffix block',
)
s = _sub1(
    s,
    r"^pkgdesc='[^']*'",
    'pkgdesc="ASUS UX581GV Bespoke Kernel ${_major}.${_minor} (BORE + Clang ThinLTO + Coffee Lake-H Native + O3 + BBRv3 + Zero-Overhead + AutoFDO + Propeller)"',
    'pkgdesc',
)
# Strip provides/replaces for linux-cachyos-* in BOTH _package() and _package-headers() while keeping clang/llvm/lld depends
s, n_prov = _re.subn(r'^\s*provides\+=\(linux-cachyos[^\n]*\)\n', '', s, flags=_re.M)
s, n_repl = _re.subn(r'^\s*replaces=\(linux-cachyos[^\n]*\)\n', '', s, flags=_re.M)
assert 'replaces=(linux-cachyos' not in s and 'provides+=(linux-cachyos' not in s, 'linux-cachyos provides/replaces leaked'
# Remove now-empty `if _is_lto_kernel; then fi` block if present in _package()
s = _re.sub(
    r'    # Replace LTO kernel with the default kernel\n    if _is_lto_kernel; then\n    fi',
    '    # Standalone bespoke kernel package (no conflict with cachyos repos)',
    s,
)

hook = '''    ### UX581GV Sparta Zero-Overhead Bespoke Performance & Hardware Safety Overrides
    if [[ -f drivers/hid/hid-input.c && -f drivers/hid/hid-ids.h ]] && ! grep -q "I2C_DEVICE_ID_ASUS_UX581GV_SCREENPAD" drivers/hid/hid-ids.h; then
        echo "Applying UX581GV ELAN HID_BATTERY_QUIRK_IGNORE patch (04F3:29A1 ELAN9009, 04F3:29B6 ELAN9008)..."
        python3 - <<'PYHID'
import pathlib

ids_path = pathlib.Path("drivers/hid/hid-ids.h")
ids_s = ids_path.read_text()
ids_anchor = "#define I2C_DEVICE_ID_SURFACE_PRO_12IN  0x4376\\n"
if ids_anchor not in ids_s:
    ids_anchor = "#define USB_VENDOR_ID_ELAN\\t\\t0x04f3\\n"
assert ids_anchor in ids_s, "USB_VENDOR_ID_ELAN anchor missing in drivers/hid/hid-ids.h"
ids_add = (
    "#define I2C_DEVICE_ID_ASUS_UX581GV_SCREENPAD\\t0x29a1\\n"
    "#define I2C_DEVICE_ID_ASUS_UX581GV_TOUCHSCREEN\\t0x29b6\\n"
)
ids_path.write_text(ids_s.replace(ids_anchor, ids_anchor + ids_add, 1))

inp_path = pathlib.Path("drivers/hid/hid-input.c")
inp_s = inp_path.read_text()
comment_anchor = (
    "\\t/*\\n"
    "\\t * Elan HID touchscreens seem to all report a non present battery,\\n"
    "\\t * set HID_BATTERY_QUIRK_IGNORE for all Elan I2C and USB HID devices.\\n"
    "\\t */\\n"
)
fallback_anchor = "\\t{ HID_I2C_DEVICE(USB_VENDOR_ID_ELAN, HID_ANY_ID), HID_BATTERY_QUIRK_DYNAMIC },"
anchor = comment_anchor if comment_anchor in inp_s else fallback_anchor
assert anchor in inp_s, "ELAN HID_ANY_ID anchor missing in drivers/hid/hid-input.c"
inp_add = (
    "\\t{ HID_I2C_DEVICE(USB_VENDOR_ID_ELAN, I2C_DEVICE_ID_ASUS_UX581GV_SCREENPAD),\\n"
    "\\t  HID_BATTERY_QUIRK_IGNORE },\\n"
    "\\t{ HID_I2C_DEVICE(USB_VENDOR_ID_ELAN, I2C_DEVICE_ID_ASUS_UX581GV_TOUCHSCREEN),\\n"
    "\\t  HID_BATTERY_QUIRK_IGNORE },\\n"
)
inp_path.write_text(inp_s.replace(anchor, inp_add + anchor, 1))
PYHID
    fi
    if [[ -f scripts/Makefile.autofdo ]] && ! grep -q "sample-profile-use-profi" scripts/Makefile.autofdo; then
        echo "Applying Linux 7.4-rc5 AutoFDO fix (disable LLVM Profi on Clang 21+)..."
        sed -i '/CFLAGS_AUTOFDO_CLANG += -fprofile-sample-use=/s|$| -fno-sample-profile-use-profi|' scripts/Makefile.autofdo
        sed -i '/KBUILD_LDFLAGS += --mllvm=-enable-fs-discriminator=true/s|$| --mllvm=-sample-profile-use-profi=false|' scripts/Makefile.autofdo
    fi
    echo "Applying UX581GV Sparta zero-overhead bespoke kernel config..."
    scripts/config \\
        -e EXPERT -e PROCESSOR_SELECT \\
        -d MAXSMP -d CPUMASK_OFFSTACK --set-val NR_CPUS 12 \\
        -d KERNEL_ZSTD -e KERNEL_LZ4 \\
        -d CPU_MITIGATIONS \\
        -d MITIGATION_PAGE_TABLE_ISOLATION -d MITIGATION_RETPOLINE -d MITIGATION_RETHUNK \\
        -d MITIGATION_UNRET_ENTRY -d MITIGATION_CALL_DEPTH_TRACKING -d MITIGATION_IBPB_ENTRY \\
        -d MITIGATION_IBRS_ENTRY -d MITIGATION_MDS -d MITIGATION_MMIO_STALE_DATA \\
        -d MITIGATION_L1TF -d MITIGATION_RETBLEED -d MITIGATION_SPECTRE_V1 \\
        -d MITIGATION_SPECTRE_V2 -d MITIGATION_SRBDS -d MITIGATION_SSB \\
        -d MITIGATION_VMSCAPE -d MITIGATION_SPECTRE_BHI -d MITIGATION_GDS \\
        -d MITIGATION_RFDS -d MITIGATION_TAA -d MITIGATION_SRSO \\
        -d MITIGATION_SLS -d MITIGATION_ITS -d MITIGATION_TSA \\
        -d STACKPROTECTOR -d STACKPROTECTOR_STRONG -d FORTIFY_SOURCE \\
        -d FTRACE -d FUNCTION_TRACER -d DYNAMIC_FTRACE -d FUNCTION_GRAPH_TRACER \\
        -d STACK_TRACER -d FPROBE -d FTRACE_SYSCALLS -d KPROBES -d KPROBES_ON_FTRACE -d UPROBES \\
        -d INIT_ON_ALLOC_DEFAULT_ON -d INIT_ON_FREE_DEFAULT_ON \\
        -d HARDENED_USERCOPY -d HARDENED_USERCOPY_DEFAULT_ON \\
        -d AUDIT -d AUDITSYSCALL -d SECURITY_SELINUX -d SECURITY_APPARMOR \\
        -d SECURITY_SMACK -d SECURITY_TOMOYO -d SECURITY_LOADPIN -d SECURITY_SAFESETID -d SECURITY_LOCKDOWN_LSM \\
        --set-str LSM landlock,yama \\
        -d PREEMPT_DYNAMIC -d SLUB_DEBUG -d SLAB_FREELIST_HARDENED -d SLAB_FREELIST_RANDOM -d KFENCE \\
        -d RANDOMIZE_BASE -d RANDOMIZE_MEMORY \\
        -d SCHEDSTATS -d LRU_GEN_STATS -d BSD_PROCESS_ACCT -d TASKSTATS -e COREDUMP -e ELF_CORE \\
        -d DEBUG_INFO_BTF -d DEBUG_INFO_BTF_MODULES -d SCHED_CLASS_EXT \\
        -d EFI_PSTORE -d PSTORE \\
        -d NUMA -d HYPERVISOR_GUEST -d PARAVIRT -d XEN -d KVM_GUEST -d HYPERV -d VIRTUALIZATION \\
        -d CPU_SUP_AMD -d CPU_SUP_HYGON -d CPU_SUP_CENTAUR -d CPU_SUP_ZHAOXIN -d X86_MCE_AMD -d AMD_IOMMU -d PERF_EVENTS_AMD_BRS \\
        -d BTRFS_FS -d ATA -d SATA_AHCI -d HIBERNATION -d ZSWAP -d KSM -d HUGETLBFS \\
        -d BLK_WBT -d BLK_WBT_MQ -d NVME_MULTIPATH -d NVME_AUTH -d NVME_HOST_AUTH -d NVME_KEYRING \\
        -d NTFS_FS -d MTD -d MTD_SPI_NOR \\
        -d ZRAM_BACKEND_842 -d ZRAM_BACKEND_DEFLATE -d ZRAM_BACKEND_LZ4HC -d ZRAM_BACKEND_LZO \\
        -d ZRAM_WRITEBACK -d ZRAM_MEMORY_TRACKING -d ZRAM_TRACK_ENTRY_ACTIME \\
        --set-str ZRAM_DEF_COMP lz4 -e ZRAM_DEF_COMP_LZ4 -d ZRAM_DEF_COMP_ZSTD \\
        -d DRM_XE -d DRM_I915_PXP -d DRM_I915_CAPTURE_ERROR \\
        -d IWLWIFI_DEBUG -d IWLWIFI_DEBUGFS -d IWLWIFI_DEVICE_TRACING \\
        -d IOSCHED_BFQ -d MQ_IOSCHED_KYBER -d MQ_IOSCHED_ADIOS \\
        -d SND_SOC_SOF_TOPLEVEL -d SND_SOC_SOF -d SND_SOC_INTEL_AVS -d SND_SOC_INTEL_SST_TOPLEVEL -d SND_SOC_INTEL_MACH -d SOUNDWIRE \\
        -d SND_HDA_CODEC_ALC260 -d SND_HDA_CODEC_ALC262 -d SND_HDA_CODEC_ALC268 -d SND_HDA_CODEC_ALC662 -d SND_HDA_CODEC_ALC680 \\
        -d SND_HDA_CODEC_ALC861 -d SND_HDA_CODEC_ALC861VD -d SND_HDA_CODEC_ALC880 -d SND_HDA_CODEC_ALC882 \\
        -d SND_HDA_CODEC_HDMI_ATI -d SND_HDA_CODEC_HDMI_TEGRA -d SND_HDA_CODEC_HDMI_NVIDIA_MCP \\
        --set-val SND_HDA_POWER_SAVE_DEFAULT 0 --set-val SND_HDA_PREALLOC_SIZE 2048 \\
        -d MPTCP -d BT_HCIBTUSB_RTL -d BT_HCIBTUSB_MTK -d BT_HCIBTUSB_BCM -d BT_RTL -d BT_MTK -d BT_BCM -d BT_INTEL_PCIE \\
        -d CPU_IDLE_GOV_LADDER -d CPU_IDLE_GOV_HALTPOLL \\
        -d AGP -d MACINTOSH_DRIVERS -d SURFACE_PLATFORMS -d CHROME_PLATFORMS -d PCI_IOV -d STAGING -d ASUS_ARMOURY \\
        -d KALLSYMS_ALL -d WQ_POWER_EFFICIENT_DEFAULT -d KEXEC -d KEXEC_FILE -d KEXEC_HANDOVER \\
        -d CRYPTO_USER_API -d CRYPTO_USER_API_HASH -d CRYPTO_USER_API_SKCIPHER -d CRYPTO_USER_API_RNG -d CRYPTO_USER_API_AEAD -d TRANSPARENT_HUGEPAGE_SHMEM_HUGE_ADVISE -e TRANSPARENT_HUGEPAGE_SHMEM_HUGE_WITHIN_SIZE \\
        -d PM_DEBUG -d PM_SLEEP_DEBUG -d PM_TRACE -d PM_TRACE_RTC -d ACPI_DEBUG -d BLK_DEBUG_FS -d CMA_DEBUGFS -d IDLE_PAGE_TRACKING -d BT_DEBUGFS -d CFG80211_DEBUGFS -d MAC80211_DEBUGFS -d PCIE_DW_DEBUGFS -d FW_LOADER_DEBUG -d OVMF_DEBUG_LOG -d INPUT_PCSPKR -d INPUT_MOUSEDEV -d INTEL_MEI_HDCP -d INTEL_MEI_PXP -d I2C_NVIDIA_GPU -d INTEL_POWERCLAMP -d ZRAM_MULTI_COMP

    # Built-in NVMe + ext4 + Wine ntsync + input fastpaths (cross-subsystem ThinLTO + AutoFDO + Propeller) + guaranteed peripheral modules
    # Keeps USB4/Thunderbolt/Type-C (PSSD T7 / external 4K DP), 2 touchscreens, and Xbox BT/USB gamepads
    scripts/config \\
        -e CPU_IDLE_GOV_TEO -e PERF_EVENTS -e NTSYNC -e INPUT_UINPUT -e DRM_I915_DP_TUNNEL \\
        -e NVME_CORE -e BLK_DEV_NVME -d MD -d BLK_DEV_MD -d BLK_DEV_DM -d DM_DEBUG \\
        -e CRYPTO_AES_NI_INTEL -d CRYPTO_ESSIV -d TRUSTED_KEYS -d ENCRYPTED_KEYS -d DM_CRYPT -e EXT4_FS \\
        -d INIT_STACK_ALL_ZERO -e INIT_STACK_NONE -d X86_KERNEL_IBT -d FINEIBT \\
        -d IOMMU_DEFAULT_DMA_LAZY -d IOMMU_DEFAULT_DMA_STRICT -e IOMMU_DEFAULT_PASSTHROUGH -d IOMMU_PT_AMDV1 \\
        -d SCHED_AUTOGROUP -d SCHED_STACK_END_CHECK -e PSI_DEFAULT_DISABLED -d TCG_TPM2_HMAC \\
        -d CIFS -d CIFS_DEBUG -d BRIDGE_NETFILTER -d DEBUG_FS \\
        -d ANDROID_BINDER_IPC -d ANDROID_BINDERFS -d ANDROID_BINDER_IPC_RUST -d DAMON -d X86_AMD_PSTATE -d CRYPTO_DEV_CCP -d EXT4_FS_ENCRYPTION -d FS_ENCRYPTION -d FS_VERITY -d QUOTA -d AUTOFS_FS -d SERIAL_8250 -d DEBUG_WX -d LOAD_UEFI_KEYS -d INTEGRITY_PLATFORM_KEYRING -d X86_SGX -d EDAC -d VIRTIO_MENU -d VHOST_MENU -d RUST \\
        -m USB4 -m TYPEC -m TYPEC_TPS6598X -d DM_INTEGRITY -m EXFAT_FS -e FAT_FS -e VFAT_FS -d NTFS3_FS -d NTFS3_FS_POSIX_ACL -d NTFS3_LZX_XPRESS -m FUSE_FS \\
        -m USB_STORAGE -m USB_UAS -m SND_USB_AUDIO \\
        -m TUN -m WIREGUARD -e ZRAM -e ZSMALLOC \\
        -e ZRAM_BACKEND_LZ4 -d ZRAM_BACKEND_ZSTD \\
        -m BT_HCIBTUSB -m BT_INTEL -m BT_HIDP -m UHID -m JOYSTICK_XPAD -m HID_MICROSOFT -e HID_PID -d HID_PLAYSTATION -d HID_SONY \\
        -e CRYPTO_GCM -e CRYPTO_CCM -m USB_XHCI_HCD -m USB_XHCI_PCI -m HID -m HID_GENERIC -m USB_HID -m HID_MULTITOUCH -m I2C_HID_CORE -m I2C_HID_ACPI -m SOUND -e PINCTRL_CANNONLAKE -e SENSORS_CORETEMP -e X86_PKG_TEMP_THERMAL -m INTEL_PMC_CORE -m RFKILL -m INPUT_SPARSEKMAP -d CRYPTO_USER -d WMI_BMOF -m SND -m SND_PCM -m SND_HDA -m SND_HDA_GENERIC -m SND_HDA_CODEC_REALTEK_LIB -m SND_HDA_CODEC_ALC269 -m SND_HDA_CODEC_HDMI -m SND_HDA_CODEC_HDMI_GENERIC -m SND_HDA_CODEC_HDMI_SIMPLE -m SND_HDA_CODEC_HDMI_INTEL -m SND_HDA_CODEC_HDMI_NVIDIA -m SND_HDA_SCODEC_COMPONENT -m SND_SEQUENCER -m SND_SEQ_DEVICE -m SND_SEQ_DUMMY -m I2C_HID -m SND_TIMER -m SND_HRTIMER -m SND_HDA_CORE -m SND_HDA_INTEL -m SND_HDA_CODEC_REALTEK \\
        -m ACPI_VIDEO -m ACPI_WMI -m ACPI_PLATFORM_PROFILE -e HWMON -e LEDS_CLASS -m MFD_INTEL_LPSS -m MFD_INTEL_LPSS_PCI -m INTEL_IDMA64 -m I2C_I801 -e I2C_CHARDEV -e X86_MSR -e DEFERRED_STRUCT_PAGE_INIT -d USB_XHCI_DBGCAP -d TCG_TPM -d CRYPTO_ZSTD -d TMPFS_QUOTA -d INTEL_SCU_PCI -d INTEL_SCU_PLATFORM -d INTEL_SCU -d MEMORY_FAILURE -d PAGE_POISONING -d DEBUG_RODATA_TEST -d SHRINKER_DEBUG -d DEBUG_MEMORY_INIT -d MFD_WM831X_I2C -d MFD_WM831X_SPI -d MFD_WM8350_I2C -d MFD_DA9052_SPI -d MFD_DA9052_I2C -d USB_EHCI_HCD -d USB_OHCI_HCD -d USB_UHCI_HCD -d EARLY_PRINTK_USB_XDBC -d EARLY_PRINTK_DBGP -d INTEL_IOMMU -d VIRTIO_BLK -d SCSI_VIRTIO -d HVC_DRIVER -d VIRTIO_CONSOLE -d REMOTEPROC -d RC_CORE -d CXL_BUS -d ACPI_APEI -d NETLABEL -d DCB -d MCTP -d NET_NCSI -d INET_PSP -d XDP_SOCKETS -d NET_L3_MASTER_DEV -d MEMTEST -d FB_VESA -d HOTPLUG_PCI_CPCI -d HOTPLUG_PCI_SHPC -d RD_BZIP2 -d RD_LZMA -d RD_XZ -d RD_LZO -d X86_AMD_PLATFORM_DEVICE -d AMD_3D_VCACHE -d INTEL_SCU_IPC -d PMC_ATOM -d PCSPKR_PLATFORM -d MFD_88PM860X -d MFD_WM8400 -d MFD_WM831X -d MFD_WM8350 -d MFD_TPS65910 -d TWL4030_CORE -d TWL6040_CORE -d PMIC_DA903X -d PMIC_DA9052 -d MFD_DA9055 -d MFD_LP8788 -d MFD_MAX77843 -d MFD_MAX8925 -d MFD_MAX8997 -d MFD_MAX8998 -d PMIC_ADP5520 -d MFD_TPS6586X -d MFD_TPS65090 -d MFD_AAT2870_CORE -d MFD_RC5T583 -d MFD_AS3711 -d INTEL_SOC_PMIC -d INTEL_SOC_PMIC_CHTWC -d PINCTRL_AMD -d PINCTRL_BAYTRAIL -d PINCTRL_CHERRYVIEW -d PINCTRL_SX150X -m SCSI -m BLK_DEV_SD -m I2C_DESIGNWARE_CORE -m I2C_DESIGNWARE_PLATFORM -m I2C_DESIGNWARE_PCI -m ASUS_WMI -m ASUS_NB_WMI -m INTEL_RAPL_CORE -m INTEL_RAPL -m DRM -m DRM_I915 --set-str EXTRA_FIRMWARE "intel-ucode/06-9e-0a" --set-str EXTRA_FIRMWARE_DIR "/usr/lib/firmware" \\
        -d PREEMPT -e PREEMPT_LAZY -e DRM_PANIC --set-str DRM_PANIC_SCREEN kmsg -d CPU_FREQ_DEFAULT_GOV_SCHEDUTIL -e CPU_FREQ_DEFAULT_GOV_PERFORMANCE -d DEBUG_SHIRQ -d DEBUG_BOOT_PARAMS -d DEBUG_BUGVERBOSE_DETAILED -d I2C_DESIGNWARE_BAYTRAIL -d MODULE_SIG -d MODULE_SIG_ALL -d INTEGRITY -d INTEGRITY_SIGNATURE -d INTEGRITY_ASYMMETRIC_KEYS -d INTEGRITY_TRUSTED_KEYRING -d BIG_KEYS -d BLK_DEV_BSG -d BOOT_PRINTK_DELAY -e TCP_CONG_BBR3 -d USB_SERIAL --set-val VGA_ARB_MAX_GPUS 2

    # UX581GV deep trim (2026-12-13): no containers/VM/Flatpak/optical, Mullvad-ready nftables as =m (0 cost until loaded)
    # A. containers / VM guest / overlay
    scripts/config \\
        -d CHECKPOINT_RESTORE -d NETKIT -d MACVLAN -d MACVTAP -d TAP -d NET_SWITCHDEV -d PSE_CONTROLLER \\
        -d VIRTIO_FS -d VIRTIO -d VMGENID -d VIRT_DRIVERS -d TSM -d PCI_TSM -d PCI_IDE -d PVPANIC -d EFI_COCO_SECRET \\
        -d OVERLAY_FS -d BRIDGE -d VETH -d IP_NF_IPTABLES -d IP6_NF_IPTABLES -d NFT_COMPAT
    # B. Mullvad / wg-quick killswitch + split-tunneling: inet nftables + conntrack mark/zones + fib + masquerade + socket + reject
    scripts/config \\
        -e NETFILTER -e NETFILTER_ADVANCED -m NF_TABLES -e NF_TABLES_INET -e NF_TABLES_IPV4 -e NF_TABLES_IPV6 \\
        -m NF_CONNTRACK -e NF_CONNTRACK_MARK -e NF_CONNTRACK_ZONES -d NF_CONNTRACK_PROCFS -d NF_CT_PROTO_SCTP -d NF_CT_PROTO_DCCP -d NF_CT_PROTO_UDPLITE -m NF_NAT \\
        -m NFT_CT -m NFT_NAT -m NFT_MASQ -m NF_REJECT_IPV4 -m NF_REJECT_IPV6 -m NFT_REJECT -m NFT_REJECT_INET \\
        -m NFT_FIB_INET -m NFT_FIB_IPV4 -m NFT_FIB_IPV6 -m NFT_SOCKET -m NFT_LIMIT \\
        -e CGROUP_NET_CLASSID -e SOCK_CGROUP_DATA -e IP_MULTIPLE_TABLES -e IPV6_MULTIPLE_TABLES \\
        -d NETFILTER_INGRESS -d NETFILTER_EGRESS -d NETWORK_SECMARK
    # C. network rudiments (router/ISP/datacenter), dead NIC/WLAN vendors, per-packet LED triggers
    scripts/config \\
        -d ETHERNET -d NETWORK_FILESYSTEMS \\
        -d WLAN_VENDOR_ADMTEK -d WLAN_VENDOR_ATH -d WLAN_VENDOR_ATMEL -d WLAN_VENDOR_BROADCOM \\
        -d WLAN_VENDOR_INTERSIL -d WLAN_VENDOR_MARVELL -d WLAN_VENDOR_MEDIATEK -d WLAN_VENDOR_MICROCHIP \\
        -d WLAN_VENDOR_MORSEMICRO -d WLAN_VENDOR_NXP -d WLAN_VENDOR_PURELIFI -d WLAN_VENDOR_RALINK \\
        -d WLAN_VENDOR_REALTEK -d WLAN_VENDOR_RSI -d WLAN_VENDOR_SILABS -d WLAN_VENDOR_ST \\
        -d WLAN_VENDOR_TI -d WLAN_VENDOR_ZYDAS -d WLAN_VENDOR_QUANTENNA -e WLAN_VENDOR_INTEL \\
        -d MPLS -d IP_MROUTE -d IP_PIMSM_V1 -d IP_PIMSM_V2 -d IPV6_MROUTE -d IPV6_PIMSM_V2 \\
        -d IPV6_SEG6_LWTUNNEL -d IPV6_SEG6_HMAC -d IPV6_RPL_LWTUNNEL -d IPV6_IOAM6_LWTUNNEL -d LWTUNNEL \\
        -d TCP_AO -d TCP_MD5SIG -d NET_FC -d IP_FIB_TRIE_STATS -d IP_ROUTE_VERBOSE \\
        -d NET_CLS_ACT -d NET_EMATCH -d NET_CLS -d BPF_STREAM_PARSER -d NETWORK_PHY_TIMESTAMPING -d LED_TRIGGER_PHY \\
        -d MAC80211_MESH -d BT_LEDS -d BT_HCIUART -d BT_BNEP -d RFKILL_INPUT \\
        -d CFG80211_WEXT -d CFG80211_CRDA_SUPPORT -d PAGE_POOL_STATS -d CRYPTO_AUTHENCESN -d USB_NET_DRIVERS -d PHYLIB -d NET_SELFTESTS
    # D. media / audio / optical (no webcam/CEC on UX581GV; keep standard USB audio, /dev/hpet, and /proc/asound)
    scripts/config \\
        -d MEDIA_SUPPORT -d MEDIA_CAMERA_SUPPORT -d USB_VIDEO_CLASS -d MEDIA_CEC_SUPPORT -d CEC_CORE -d DRM_DISPLAY_DP_AUX_CEC \\
        -d SND_SOC -d SND_USB_UA101 -d SND_USB_USX2Y -d SND_USB_US122L -d SND_DEBUG -d SOUND_OSS_CORE -d SND_OSSEMUL \\
        -d SND_VERBOSE_PROCFS -d SND_HDA_INPUT_BEEP -d SND_SPI -d SND_HDA_PATCH_LOADER -d SND_HDA_RECONFIG \\
        -d SND_HDA_INTEL_HDMI_SILENT_STREAM -d SND_USB_AUDIO_MIDI_V2 -d SND_UMP -d SND_SEQ_UMP_CLIENT -d SND_USB_AUDIO_USE_MEDIA_CONTROLLER \\
        -e SND_PROC_FS \\
        -d UDF_FS -d ISO9660_FS -d BLK_DEV_SR -d CDROM
    # E. block / fs / partitions / legacy RAID SCSI / obsolete fs
    scripts/config \\
        -d BLK_DEV_ZONED -d BLK_SED_OPAL -d BLK_INLINE_ENCRYPTION -d BLK_DEV_INTEGRITY -d BLK_ERROR_INJECTION -d NVME_VERBOSE_ERRORS \\
        -d SCSI_PROC_FS -d SCSI_CONSTANTS -d SCSI_LOGGING -d MEGARAID_NEWGEN -d SCSI_DH -d FUSION -d BLK_DEV_BSGLIB -d CHR_DEV_SG \\
        -d FUSE_DAX -d FS_DAX -d DNOTIFY -d PROC_KCORE -d PARTITION_ADVANCED -e MSDOS_PARTITION -e EFI_PARTITION \\
        -e EXT4_FS_SECURITY -e BLK_DEV_WRITE_MOUNTED -m BLK_DEV_LOOP
    # F. CPU features absent on i7-9750H (verified /proc/cpuinfo: no pku/rdt/fred/shstk/hfi/split_lock/itmt/tsx) + legacy x86/ACPI/EFI/PCI + native ASPM performance
    scripts/config \\
        -d X86_FRED -d X86_USER_SHADOW_STACK -d X86_INTEL_MEMORY_PROTECTION_KEYS -d X86_CPU_RESCTRL -d X86_BUS_LOCK_DETECT \\
        -d INTEL_HFI_THERMAL -d INTEL_TURBO_MAX_3 -d X86_INTEL_TSX_MODE_AUTO -e X86_INTEL_TSX_MODE_OFF \\
        -d X86_MPPARSE -d EFI_MIXED -d EFI_RUNTIME_MAP -d ISA_DMA_API \\
        -d X86_CHECK_BIOS_CORRUPTION -d X86_IOPL_IOPERM -d SCHED_CORE -d CGROUP_RDMA -d CGROUP_MISC \\
        -d ACPI_PCC -d ACPI_HED -d ACPI_PRMT -d ACPI_SPCR_TABLE -d ACPI_TABLE_UPGRADE -d ACPI_REV_OVERRIDE_POSSIBLE \\
        -d ACPI_HOTPLUG_MEMORY -d ACPI_PCI_SLOT -d ACPI_BGRT -d ACPI_TAD -d ACPI_PROCESSOR_AGGREGATOR -d ACPI_DOCK \\
        -e ACPI_FPDT \\
        -d EFI_RCI2_TABLE -d EFI_CUSTOM_SSDT_OVERLAYS -d GOOGLE_FIRMWARE \\
        -d PCI_ACS_OVERRIDE -d PCI_STUB -d PCI_DOE -d PCIE_TPH -d PCI_NPEM -d PCIE_ECRC -d PCIE_DW_PLAT_HOST -d PCIE_DW_PLAT -d PCIE_DW \\
        -d PCIEASPM_DEFAULT -e PCIEASPM_PERFORMANCE -e PCIE_DPC -e HOTPLUG_PCI_PCIE -e HOTPLUG_PCI_ACPI
    # G. dead drivers / char devices / buses / foreign arch decoders (keep HPET for 60-audio-timers.rules & FB_EFI for early EFISTUB console)
    scripts/config \\
        -e HPET -e FB_EFI -e DRM_FBDEV_EMULATION \\
        -d NVRAM -d DEVPORT -d HW_RANDOM -d WATCHDOG -d SERIAL_DEV_BUS -d SERIAL_NONSTANDARD -d SERIO_RAW -d USB_ACM \\
        -d I2C_SLAVE -d SPI_SLAVE -d SPI_INTEL_PCI -d INPUT_TABLET -d INPUT_JOYDEV -d LEDS_CLASS_MULTICOLOR \\
        -d REGULATOR_NETLINK_EVENTS -d RTC_INTF_DEV_UIE_EMUL \\
        -d X86_PLATFORM_DRIVERS_DELL -d X86_PLATFORM_DRIVERS_HP -d X86_PLATFORM_DRIVERS_UNIWILL -d MELLANOX_PLATFORM -d SOC_TI -d ACCESSIBILITY \\
        -d GPIO_CDEV_V1 -d INTEL_LDMA -d ASYNC_TX_DMA -d DW_DMAC_PCI -d DMABUF_HEAPS_CMA -d DMABUF_HEAPS_SYSTEM_CC_SHARED \\
        -d USB_PCI_AMD -d USB_XHCI_SIDEBAND -d USB_LED_TRIG -d LEDS_TRIGGER_CPU -d LEDS_TRIGGER_PANIC \\
        -d FW_UPLOAD -d FW_LOADER_COMPRESS_XZ -d DRM_ACCEL -d DRM_CLIENT_LOG -d DRM_LOAD_EDID_FIRMWARE -d DRM_RAS -d DRM_DISPLAY_DP_AUX_CHARDEV \\
        -d FRAMEBUFFER_CONSOLE_ROTATION -d AMD_WBRF -d PAGE_REPORTING \\
        -d XZ_DEC_POWERPC -d XZ_DEC_ARM -d XZ_DEC_ARMTHUMB -d XZ_DEC_ARM64 -d XZ_DEC_SPARC -d XZ_DEC_RISCV -d XZ_DEC_MICROLZMA \\
        -d CRYPTO_LZO -d LZO_COMPRESS -d LZO_DECOMPRESS
    # H. hot-path hardening / debug / stats + drop VIRT_CPU_ACCOUNTING_GEN/CONTEXT_TRACKING_USER overhead on every syscall/IRQ
    scripts/config \\
        -d RANDOMIZE_KSTACK_OFFSET -d RANDOMIZE_KSTACK_OFFSET_DEFAULT -d LIST_HARDENED -d SLAB_BUCKETS -d SHUFFLE_PAGE_ALLOCATOR \\
        -d LOCK_EVENT_COUNTS -d X86_CPA_STATISTICS -d ZSMALLOC_STAT -d CMA_SYSFS -d MODULE_SRCVERSION_ALL \\
        -d DYNAMIC_DEBUG -d PRINTK_INDEX -d GDB_SCRIPTS -d MAGIC_SYSRQ_SERIAL -d X86_DECODER_SELFTEST -d PNP_DEBUG_MESSAGES \\
        -d SOFTLOCKUP_DETECTOR -d HARDLOCKUP_DETECTOR -d BOOT_CONFIG -d PROFILING \\
        -d VIRT_CPU_ACCOUNTING_GEN -e TICK_CPU_ACCOUNTING -e IRQ_TIME_ACCOUNTING \\
        -d CPU_FREQ_GOV_ONDEMAND -d CPU_FREQ_GOV_CONSERVATIVE -d CPU_FREQ_GOV_USERSPACE -d CPU_IDLE_GOV_MENU \\
        -d THERMAL_GOV_FAIR_SHARE -d THERMAL_GOV_BANG_BANG -d THERMAL_GOV_POWER_ALLOCATOR \\
        -e DETECT_HUNG_TASK -e MAGIC_SYSRQ -e KALLSYMS -e IKCONFIG_PROC -e USER_NS -e PSI -e CGROUP_DMEM
    # I. uncompressed modules: finit_module skips in-kernel zstd (measured: i915 ~12.5ms, nvidia ~23.7ms decompress)
    scripts/config -d MODULE_COMPRESS -d MODULE_COMPRESS_ALL -d MODULE_COMPRESS_ZSTD
    # J. Sparta+++ verified zero-device / zero-consumer trim (keeps audio, BT, 32-bit Proton, Xbox USB+BT, RAPL, IOWeight IOCOST, mq-deadline, regdb)
    scripts/config \\
        -d DEVMEM -d VGA_CONSOLE -d DRM_SIMPLEDRM -d SYSFB_SIMPLEFB \\
        -d PWM -d PWM_PROVIDE_GPIO -d EXTCON -d PM_DEVFREQ -d PM_DEVFREQ_EVENT -d DEVFREQ_THERMAL \\
        -d NVMEM_SYSFS -d RTC_NVMEM -d SPI -d SPI_MEM \\
        -d HWSPINLOCK -d HTE -d INTERCONNECT -d MUX_CORE -d PMIC_OPREGION -d DAX -d MEMORY -d I2C_MUX \\
        -d RD_GZIP -d RD_ZSTD -d XZ_DEC -d XZ_DEC_X86 \\
        -d HID_ASUS -d HID_HAPTIC -d USB_HIDDEV \\
        -d BINFMT_MISC -d EXT4_USE_FOR_EXT2 -d EXPORTFS_BLOCK_OPS -d FANOTIFY_ACCESS_PERMISSIONS \\
        -d UID16 -d SGETMASK_SYSCALL -d CONNECTOR -d PROC_EVENTS -d SECRETMEM -d PTE_MARKER_UFFD_WP \\
        -d CPU_FREQ_STAT -d DYNAMIC_DEBUG_CORE -d TRACE_GPU_MEM -d ALLOW_DEV_COREDUMP -d STACKTRACE_BUILD_ID -d SYMBOLIC_ERRNAME \\
        -d PCI_P2PDMA -d PCI_PASID -d PCI_PRI -d PCIE_PTM \\
        -e BLK_CGROUP_IOCOST -d BLK_CGROUP_IOLATENCY -d BLK_DEV_THROTTLING -d CFS_BANDWIDTH \\
        -d UCLAMP_TASK -d UCLAMP_TASK_GROUP -d RCU_LAZY -d RCU_NOCB_CPU -d RCU_DOUBLE_CHECK_CB_TIME \\
        -d CGROUP_NET_PRIO -d IP_ROUTE_MULTIPATH -d IPV6_SUBTREES -d SYN_COOKIES \\
        -d SIGNED_PE_FILE_VERIFICATION -d SYSTEM_BLACKLIST_KEYRING -d SYSTEM_REVOCATION_LIST -d SECONDARY_TRUSTED_KEYRING \\
        -d KEY_DH_OPERATIONS -d PERSISTENT_KEYRINGS -d KEY_NOTIFICATIONS \\
        -d COREBOOT_FIRMWARE -d BT_HCIBTUSB_QCOM -d CHECK_WX -d PTDUMP -d CPU_IDLE_GOV_NAP -d USB_ANNOUNCE_NEW_DEVICES \\
        -e MQ_IOSCHED_DEADLINE -e ASUS_WMI_DEPRECATED_ATTRS
    __UX581_DEBUG_INFO_LINE__

    ### Rewrite configuration'''
hook = hook.replace(
    '__UX581_DEBUG_INFO_LINE__',
    'scripts/config -d DEBUG_INFO_DWARF5 -e DEBUG_INFO_NONE' if build_dbg == 'no' else '# -dbg mode: keep DWARF5 for LBR profiling',
)
if enable_rust == 'yes':
    assert ' -d RUST \\' in hook, 'Missing -d RUST toggle in hook'
    hook = hook.replace(' -d RUST \\', ' -e RUST \\', 1)
    hook = hook.replace('-d SERIAL_DEV_BUS ', '', 1)
assert '    ### Rewrite configuration' in s, 'Missing ### Rewrite configuration anchor in PKGBUILD'
s = s.replace('    ### Rewrite configuration', hook, 1)
assert 'UX581GV Sparta' in s, 'Sparta config hook injection failed!'
if enable_rust == 'yes' and 'if compgen -G "rust/*.rmeta" 1>/dev/null; then' in s:
    s = s.replace(
        '    if compgen -G "rust/*.rmeta" 1>/dev/null; then\n        install -Dt "$builddir/rust" -m644 rust/*.rmeta\n    fi',
        '    if compgen -G "rust/*.rmeta" 1>/dev/null; then\n        install -Dt "$builddir/rust" -m644 rust/*.rmeta\n    fi\n    [ -f rust/Makefile ] && install -Dt "$builddir/rust" -m644 rust/Makefile || true\n    [ -f rust/target.json ] && install -Dt "$builddir/rust" -m644 rust/target.json || true\n    if compgen -G "rust/exports_*" 1>/dev/null; then\n        install -Dt "$builddir/rust" -m644 rust/exports_*\n    fi',
        1,
    )
_ko_zstd = "find \"$pkgdir\" -name '*.ko' -exec zstd --rm -19 -T0 {} +"
if _ko_zstd in s:
    s = s.replace(_ko_zstd, ": # UX581GV: extramodules stay uncompressed (faster finit_module)")
assert _ko_zstd not in s, 'extramodules zstd step still present'
if enable_rust != 'yes' and "\nbuild() {\n" in s and "libmimalloc.so" not in s:
    s = s.replace(
        "\nbuild() {\n",
        '\nbuild() {\n    if [[ -r /usr/lib/libmimalloc.so ]]; then _ux581_prev_ld="${LD_PRELOAD-}"; export LD_PRELOAD="/usr/lib/libmimalloc.so${_ux581_prev_ld:+:$_ux581_prev_ld}"; trap \'if [[ -n "${_ux581_prev_ld:-}" ]]; then export LD_PRELOAD="$_ux581_prev_ld"; else unset LD_PRELOAD; fi; trap - RETURN\' RETURN; fi\n',
        1,
    )
    assert "\nbuild() {\n    if [[ -r /usr/lib/libmimalloc.so ]]" in s, "mimalloc hook missed build()"
p.write_text(s)
PY

TMP_AVAIL_G="$(LC_ALL=C df -BG --output=avail /tmp | awk 'NR==2{gsub(/G/,""); print $1+0}')"
MIN_TMP_G=12
[[ "$BUILD_DBG" == "yes" ]] && MIN_TMP_G=20
if (( TMP_AVAIL_G >= MIN_TMP_G )); then
  export BUILDDIR="/tmp/ux581-makepkg"
  mkdir -p "$BUILDDIR"
  echo "ux581-kernel: build stays in RAM ($BUILDDIR, ${TMP_AVAIL_G}G free on /tmp, need >=${MIN_TMP_G}G)"
else
  export BUILDDIR="$KDIR/makepkg-build"
  mkdir -p "$BUILDDIR"
  echo "ux581-kernel: /tmp has only ${TMP_AVAIL_G}G free (<${MIN_TMP_G}G); falling back to NVMe $BUILDDIR" >&2
fi
cleanup_kernel_build() {
  if [[ -n "${NV_CACHE:-}" ]]; then
    sudo rm -rf "$NV_CACHE"
  fi
  if [[ "${BUILDDIR:-}" == "$KDIR/makepkg-build" ]]; then
    rm -rf "$KDIR/makepkg-build"
  elif [[ "${BUILDDIR:-}" == "/tmp/ux581-makepkg" ]]; then
    rm -rf "/tmp/ux581-makepkg/linux-ux581gv"
  fi
}
trap cleanup_kernel_build EXIT
export PKGDEST="/tmp/ux581-pkgdest"
mkdir -p "$PKGDEST"
rm -f "$PKGDEST"/linux-ux581gv-*.pkg.tar.zst
cd "$KDIR"
if [[ "$SYNC_UPSTREAM" == "yes" ]]; then
  # Never reuse stale unversioned patches (e.g. 0001-bore-cachy.patch) across kernel bumps
  rm -f "$KDIR"/*.patch
fi
# Prune old cached kernel tarballs from previous versions to save disk space
CUR_SRCNAME="$(bash -c 'source ./PKGBUILD 2>/dev/null; echo "${_srcname:-}"')"
if [[ -n "$CUR_SRCNAME" ]]; then
  for _old in "$KDIR"/cachyos-*.tar.gz "$KDIR"/cachyos-*.tar.gz.asc; do
    [[ -e "$_old" ]] || continue
    [[ "$(basename "$_old")" == "${CUR_SRCNAME}.tar.gz"* ]] && continue
    rm -f "$_old"
  done
fi
# Ensure all official validpgpkeys declared in PKGBUILD exist in local gpg keyring
while IFS= read -r _fpr; do
  [[ -n "$_fpr" ]] || continue
  if ! gpg --list-keys "$_fpr" >/dev/null 2>&1; then
    echo "ux581-kernel: importing missing CachyOS PGP key $_fpr ..."
    gpg --keyserver hkps://keys.openpgp.org --recv-keys "$_fpr" \
      || gpg --keyserver hkps://keyserver.ubuntu.com --recv-keys "$_fpr" \
      || echo "WARNING: failed to import PGP key $_fpr" >&2
  fi
done < <(bash -c 'source ./PKGBUILD 2>/dev/null; printf "%s\n" "${validpgpkeys[@]}"')

# linux-ux581gv-nvidia-open and lib32-nvidia-utils both pin nvidia-utils=VER, so a new driver can only be
# installed in ONE transaction with them. Fetch the matching userspace now: fail before the long build, not after.
NV_USERSPACE=()
NV_CACHE=""
prefetch_nvidia_userspace() {
  local need have repo db rc=0 p f
  local pkgs=()
  need="$(bash -c 'source ./PKGBUILD 2>/dev/null; echo "${_nv_ver:-}"')"
  have="$(pacman -Q nvidia-utils 2>/dev/null | awk '{sub(/^[0-9]+:/, "", $2); sub(/-[^-]*$/, "", $2); print $2}')" || have=""
  if [[ -z "$need" || -z "$have" || "$need" == "$have" ]]; then
    return 0
  fi
  echo "ux581-kernel: PKGBUILD needs nvidia-utils $need (installed: $have), fetching the matching userspace..."
  checkupdates >/dev/null || rc=$?
  if (( rc != 0 && rc != 2 )); then
    echo "ERROR: checkupdates failed (rc=$rc), cannot verify the nvidia-utils version" >&2
    return 1
  fi
  db="${CHECKUPDATES_DB:-${TMPDIR:-/tmp}/checkup-db-${UID}}"
  repo="$(LC_ALL=C pacman --dbpath "$db" -Si nvidia-utils 2>/dev/null | awk '/^Version[[:space:]]*:/ && !v {v=$3; sub(/^[0-9]+:/, "", v); sub(/-[^-]*$/, "", v)} END {print v}')"
  if [[ "$repo" != "$need" ]]; then
    echo "ERROR: kernel PKGBUILD needs nvidia-utils $need, but repos offer '${repo:-none}'; the built module could not be installed" >&2
    return 1
  fi
  for p in nvidia-utils lib32-nvidia-utils; do
    if pacman -Qq "$p" &>/dev/null; then pkgs+=("$p"); fi
  done
  NV_CACHE="$(mktemp -d /tmp/ux581-nv-cache.XXXXXX)"
  chmod 755 "$NV_CACHE"
  sudo pacman -Swdd --noconfirm --dbpath "$db" --cachedir "$NV_CACHE" --logfile /dev/null "${pkgs[@]}" || return 1
  for p in "${pkgs[@]}"; do
    f="$(compgen -G "$NV_CACHE/$p-$need-*.pkg.tar.zst" | awk 'NR==1')"
    [[ -f "$f" ]] || { echo "ERROR: $p $need was not downloaded to $NV_CACHE" >&2; return 1; }
    NV_USERSPACE+=("$f")
  done
}
if [[ "$CONFIG_ONLY" == "no" ]]; then
  prefetch_nvidia_userspace
fi
updpkgsums
# Stage 1: extract + prepare() only, then verify that every scripts/config request really landed in .config
ionice -c 2 -n 6 nice -n 10 makepkg -o -s --noconfirm --cleanbuild
EFF_BUILDDIR="${BUILDDIR:-$(bash -c 'source /etc/makepkg.conf 2>/dev/null; for f in /etc/makepkg.conf.d/*.conf; do [ -r "$f" ] && source "$f" 2>/dev/null; done; echo "${BUILDDIR:-}"')}"
SRC_BASE="${EFF_BUILDDIR:+$EFF_BUILDDIR/linux-ux581gv}"
SRC_BASE="${SRC_BASE:-$KDIR}"
CFG="$(find "$SRC_BASE/src" -mindepth 2 -maxdepth 2 -name .config -print -quit)"
[[ -f "$CFG" ]] || { echo "No prepared .config under $SRC_BASE/src" >&2; exit 1; }
python3 - "$KDIR/PKGBUILD" "$CFG" "$ROOT/ux581-config-known-ok.txt" <<'PY'
import re, shlex, sys, pathlib
pkgb, cfgp, okp = sys.argv[1:4]
s = pathlib.Path(pkgb).read_text()
hook = s.split('### UX581GV Sparta', 1)[1].split('### Rewrite configuration', 1)[0]
hook = hook.replace('\\\n', ' ')
want = {}
for line in hook.splitlines():
    line = line.strip()
    if not line.startswith('scripts/config'):
        continue
    t = shlex.split(line)[1:]
    i = 0
    while i < len(t):
        op = t[i]
        if op in ('-e', '-d', '-m'):
            want[t[i+1]] = {'-e': 'y', '-d': 'n', '-m': 'm'}[op]; i += 2
        elif op in ('--set-val', '--set-str'):
            want[t[i+1]] = ('=' + t[i+2]); i += 3
        else:
            i += 1
have = {}
for l in pathlib.Path(cfgp).read_text().splitlines():
    m = re.match(r'^CONFIG_([A-Za-z0-9_]+)=(.*)$', l)
    if m:
        have[m.group(1)] = m.group(2)
ok = set()
p = pathlib.Path(okp)
if p.exists():
    ok = {x.split('#')[0].strip() for x in p.read_text().splitlines() if x.split('#')[0].strip()}
bad, soft = [], []
for k, w in sorted(want.items()):
    h = have.get(k)
    if w == 'n':
        if h in ('y', 'm'):
            (soft if k in ok else bad).append(f'{k}: want n, got {h} (selected/forced by dependency)')
    elif w == 'y':
        if h != 'y':
            (soft if k in ok else bad).append(f'{k}: want y, got {h or "absent"}')
    elif w == 'm':
        if h not in ('m', 'y'):
            (soft if k in ok else bad).append(f'{k}: want m, got {h or "absent"}')
    else:
        v = w[1:]
        if h is None or h.strip('"') != v.strip('"'):
            (soft if k in ok else bad).append(f'{k}: want {v}, got {h}')
print(f'=== .config verify: {len(want)} requested symbols, {len(bad)} mismatches, {len(soft)} known-ok ===')
for x in soft:
    print('  known-ok:', x)
for x in bad:
    print('  MISMATCH:', x)
y = sum(1 for v in have.values() if v == 'y'); mm = sum(1 for v in have.values() if v == 'm')
print(f'=== resulting .config: {y} =y, {mm} =m ({cfgp}) ===')
sys.exit(1 if bad else 0)
PY
if [[ "$CONFIG_ONLY" == "yes" ]]; then
  echo "=== --config-only: verified .config OK ($CFG); cleaning staging dir ==="
  rm -rf "$SRC_BASE"
  exit 0
fi
# Stage 2: build + package from the already prepared tree
ionice -c 2 -n 6 nice -n 10 makepkg -e -f --noconfirm --clean

resolve_one_pkg() {
  local pat="$1"
  local matches=()
  shopt -s nullglob
  # shellcheck disable=SC2206
  matches=( $pat )
  shopt -u nullglob
  if [[ ${#matches[@]} -ne 1 || ! -f "${matches[0]}" ]]; then
    echo "ERROR: expected exactly 1 package for '$pat', found ${#matches[@]}" >&2
    exit 1
  fi
  printf '%s\n' "${matches[0]}"
}

PKG_MAIN="$(resolve_one_pkg "$PKGDEST/linux-ux581gv-[0-9]*.pkg.tar.zst")"
PKG_HDR="$(resolve_one_pkg "$PKGDEST/linux-ux581gv-headers-[0-9]*.pkg.tar.zst")"
PKG_NV="$(resolve_one_pkg "$PKGDEST/linux-ux581gv-nvidia-open-[0-9]*.pkg.tar.zst")"
KVER="$(pacman -Qp "$PKG_MAIN" | awk 'NR==1{print $2}')"
[[ -n "$KVER" ]] || { echo "ERROR: failed to extract KVER from $PKG_MAIN" >&2; exit 1; }
PKGS_TO_INST=("$PKG_MAIN" "$PKG_HDR" "$PKG_NV")
if [[ "$BUILD_DBG" == "yes" ]]; then
  PKG_DBG="$(resolve_one_pkg "$PKGDEST/linux-ux581gv-dbg-[0-9]*.pkg.tar.zst")"
  PKGS_TO_INST+=("$PKG_DBG")
fi
for _pkg in "${PKGS_TO_INST[@]}"; do
  if bsdtar -xOf "$_pkg" .MTREE | gzip -dc 2>/dev/null | awk '/uid=1000/{f=1} END{exit !f}'; then
    echo "ERROR: $_pkg has uid=1000 in .MTREE (fakeroot failed) — refusing to install!" >&2
    exit 1
  fi
done
if ! mountpoint -q /boot; then
  echo "ux581-kernel: /boot is not mounted — remounting via ux581-boot-late.service..."
  sudo systemctl restart ux581-boot-late.service
  mountpoint -q /boot || { echo "ERROR: /boot still not mounted — refusing to install kernel!" >&2; exit 1; }
fi
sudo pacman -U --noconfirm "${PKGS_TO_INST[@]}" "${NV_USERSPACE[@]}"
if [[ "$BUILD_DBG" == "no" ]] && pacman -Qq linux-ux581gv-dbg &>/dev/null; then
  sudo pacman -Rns --noconfirm linux-ux581gv-dbg
fi
if [[ "$ENABLE_RUST" == "yes" && -f "$HOME/src/ux581-ec-rs/Makefile" ]]; then
  KREL="${KVER}-ux581gv"
  if [[ -d "/lib/modules/${KREL}/build" ]]; then
    echo "=== Rebuilding out-of-tree Rust EC driver ux581_ec_rs.ko for ${KREL} ==="
    (
      cd "$HOME/src/ux581-ec-rs"
      env -u LD_PRELOAD RUSTUP_TOOLCHAIN=nightly make LLVM=1 KDIR="/lib/modules/${KREL}/build" clean >/dev/null 2>&1 || true
      env -u LD_PRELOAD RUSTUP_TOOLCHAIN=nightly make LLVM=1 KDIR="/lib/modules/${KREL}/build"
      sudo install -Dm644 ux581_ec_rs.ko "/lib/modules/${KREL}/updates/ux581_ec_rs.ko"
      sudo depmod -a "$KREL"
    )
  fi
elif [[ "$ENABLE_RUST" == "yes" ]]; then
  echo "WARNING: $HOME/src/ux581-ec-rs/Makefile not found: ux581_ec_rs.ko is NOT built for ${KVER}, modules-load will fail" >&2
fi
rm -f "$PKGDEST"/linux-ux581gv-*.pkg.tar.zst linux-ux581gv-*.pkg.tar.zst

ROOT_UUID="$(findmnt -n -o UUID /)"
[[ -n "$ROOT_UUID" ]] || { echo "ERROR: findmnt returned empty UUID for / — refusing to overwrite ux581gv.conf!" >&2; exit 1; }
ENTRY_TMP="/boot/loader/entries/ux581gv.conf.tmp"
sudo tee "$ENTRY_TMP" >/dev/null <<EOF
title   Arch Linux (Fallback ${KVER})
linux   /vmlinuz-linux-ux581gv
initrd  /initramfs-linux-ux581gv.img
options root=UUID=${ROOT_UUID} ro rootwait rootfstype=ext4 i915.enable_psr=0 i915.enable_fbc=0 iommu=pt i8042.noaux quiet loglevel=2 nosgx nowatchdog zswap.enabled=0 cpuidle.governor=teo nvme_core.default_ps_max_latency_us=0 init_on_alloc=0 init_on_free=0 hardened_usercopy=off audit=0 tsc=reliable workqueue.power_efficient=0 clocksource=tsc
EOF
sudo mv -f "$ENTRY_TMP" /boot/loader/entries/ux581gv.conf
sudo sync -f /boot
echo "=== Installed linux-ux581gv ${KVER} (mode=${MODE}) ==="
