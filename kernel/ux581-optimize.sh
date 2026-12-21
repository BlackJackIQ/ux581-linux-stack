#!/usr/bin/env bash
# UX581GV Master Optimization & Automation CLI (/usr/local/bin/ux581-optimize)
# Subcommands:
#   status                         -> live report of kernel, AutoFDO/Propeller, RAPL, undervolt, hot native pkgs
#   kernel-prep [--rc]             -> Pass 2A: build & install instrumented zero-overhead AutoFDO kernel + dbg
#   kernel-autofdo [extra_s] [--rc]-> run 6-stage kernel workload, convert .afdo, build Pass 2B
#   kernel-propeller [extra_s][--rc]-> run 6-stage kernel workload on AutoFDO kernel, build FINAL AutoFDO+Propeller & remove -dbg
#   kernel-build [--rc]            -> standard zero-overhead kernel update (without dbg)
#   status|hot|bolt|ux581-rs|stress|trim-once|update -> delegated to native /usr/local/bin/ux581-optimize
set -euo pipefail

KROOT="$HOME/src/linux-ux581"
KBUILD="$KROOT/build-ux581gv-kernel.sh"
PROF_DIR="$KROOT/profiles"
VMLINUX_DBG="/usr/src/debug/linux-ux581gv/vmlinux"

mkdir -p "$PROF_DIR"

# Comprehensive 6-stage autonomous kernel training workload (~3.5-4 min hands-free):
# 1) NVMe ext4 fast_commit/dioread_nolock + seq/4K rand I/O + VFS + zstd  2) BORE bursty+heavy + epoll + futex + THP + fork
# 3) BBRv3+FQ TCP + UDP + AF_UNIX + Quad9 DoT          4) Intel UHD 630 4K60 VA-API + RTX 2060 NVENC/Vulkan
# 5) PipeWire 44.1+48kHz LV2 DSP + futex_waitv/ntsync  6) Optional extra interactive window (default 0/60s)
run_full_kernel_workload() {
  local extra_secs="${1:-0}"
  local workdir="/var/tmp/ux581-lbr-work"
  mkdir -p "$workdir"
  trap 'rm -rf "'"$workdir"'"' RETURN

  echo ">>> [1/6] Clean NVMe (ext4 fast_commit + dioread_nolock + O_DIRECT + seq/4K rand R/W + zstd + VFS)..."
  dd if=/dev/urandom of="$workdir/blob.bin" bs=1M count=768 status=none
  sync
  python3 - "$workdir/blob.bin" <<'PY'
import mmap, os, random, sys
fd = os.open(sys.argv[1], os.O_RDWR)
sz = os.fstat(fd).st_size
for _ in range(60000):
    os.pread(fd, 4096, random.randrange(0, sz - 4096, 4096))
blk = b"\xa5" * 4096
for _ in range(15000):
    os.pwrite(fd, blk, random.randrange(0, sz - 4096, 4096))
os.fdatasync(fd)
os.close(fd)
dfd = os.open(sys.argv[1], os.O_RDWR | os.O_DIRECT)
dbuf = mmap.mmap(-1, 1048576)
try:
    for _ in range(128):
        os.preadv(dfd, [dbuf], random.randrange(0, sz - 1048576, 4096))
finally:
    dbuf.close()
    os.close(dfd)
PY
  tar -I 'zstd -T0 -3' -cf "$workdir/inc.tar.zst" /usr/include 2>/dev/null || true
  tar -I 'zstd -T0' -xf "$workdir/inc.tar.zst" -C "$workdir" 2>/dev/null || true
  find /usr/share /usr/lib -maxdepth 4 >/dev/null 2>&1 || true
  rm -rf "$workdir"/*

  echo ">>> [2/6] BORE mixed bursty+heavy scheduler + epoll + futex + pipe + mmap/THP + fork (12T, 55s)..."
  cat >"$workdir/sched_train.c" <<'C'
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
static pthread_mutex_t mtx = PTHREAD_MUTEX_INITIALIZER;
static volatile long shared_cnt = 0;
typedef struct { int secs; int bursty; } warg_t;
static void *ipc_worker(void *arg) {
    warg_t w = *(warg_t *)arg;
    struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC, &t0);
    int p[2]; if (pipe(p) != 0) return NULL;
    int ep = epoll_create1(0), ev = eventfd(0, EFD_NONBLOCK);
    struct epoll_event e = { .events = EPOLLIN, .data.fd = ev }, out;
    if (ep >= 0 && ev >= 0) epoll_ctl(ep, EPOLL_CTL_ADD, ev, &e);
    char buf[4096]; memset(buf, 0x5a, sizeof(buf));
    uint64_t one = 1, val = 0;
    for (long it = 0;; it++) {
        if (write(p[1], buf, 256) < 0 || read(p[0], buf, 256) < 0) break;
        if (ep >= 0 && ev >= 0) {
            if (write(ev, &one, 8) == 8) {
                epoll_wait(ep, &out, 1, 1);
                (void)read(ev, &val, 8);
            }
        }
        pthread_mutex_lock(&mtx); shared_cnt++; pthread_mutex_unlock(&mtx);
        if (w.bursty && (it & 31) == 0) usleep(1500);
        if ((it & 255) == 0) {
            void *m = mmap(NULL, 4*1024*1024, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
            if (m != MAP_FAILED) {
                madvise(m, 4*1024*1024, MADV_HUGEPAGE);
                memset(m, (int)it, 4*1024*1024);
                munmap(m, 4*1024*1024);
            }
            clock_gettime(CLOCK_MONOTONIC, &t1);
            if (t1.tv_sec - t0.tv_sec >= w.secs) break;
        }
    }
    if (ev >= 0) close(ev);
    if (ep >= 0) close(ep);
    close(p[0]); close(p[1]); return NULL;
}
int main(void) {
    pthread_t th[12]; warg_t args[12];
    for (int i = 0; i < 12; i++) {
        args[i].secs = 55;
        args[i].bursty = (i < 6);
        pthread_create(&th[i], NULL, ipc_worker, &args[i]);
    }
    for (int i = 0; i < 12; i++) pthread_join(th[i], NULL);
    return 0;
}
C
  gcc -O3 -march=native -pthread "$workdir/sched_train.c" -o "$workdir/sched_train"
  "$workdir/sched_train"
  for _ in $(seq 1 120); do /usr/bin/true; done

  echo ">>> [3/6] Network BBRv3+FQ multi-stream TCP + UDP gaming burst + AF_UNIX Wayland/IPC + Quad9 DoT..."
  python3 - <<'PY'
import os, socket, tempfile, threading
# 1) Multi-stream TCP bulk + small 4K RPCs
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
port = srv.getsockname()[1]
srv.listen(16)
def tcp_sink():
    for _ in range(12):
        c, _ = srv.accept()
        while c.recv(262144): pass
        c.close()
t = threading.Thread(target=tcp_sink); t.start()
big = b"X" * 262144; small = b"Y" * 4096
def tcp_send(bulk):
    s = socket.create_connection(("127.0.0.1", port))
    if bulk:
        for _ in range(1600): s.sendall(big)
    else:
        for _ in range(8000): s.sendall(small)
    s.close()
ts = [threading.Thread(target=tcp_send, args=(i < 6,)) for i in range(12)]
for x in ts: x.start()
for x in ts: x.join()
t.join(); srv.close()

# 2) UDP gaming/Discord packet burst
urx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
urx.bind(("127.0.0.1", 0)); uport = urx.getsockname()[1]; urx.settimeout(1.0)
utx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
pkt = b"U" * 1200
def urecv():
    for _ in range(60000):
        try: urx.recvfrom(2048)
        except OSError: break
tu = threading.Thread(target=urecv); tu.start()
for _ in range(60000): utx.sendto(pkt, ("127.0.0.1", uport))
tu.join(); urx.close(); utx.close()

# 3) AF_UNIX stream/dgram burst (Wayland / D-Bus / PipeWire IPC)
a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
msg = b"W" * 16384
def upeer():
    while b.recv(65536):
        pass
tw = threading.Thread(target=upeer); tw.start()
for _ in range(40000): a.sendall(msg)
a.shutdown(socket.SHUT_WR)
tw.join(); a.close(); b.close()
PY
  for dom in archlinux.org cachyos.org github.com quad9.net cloudflare.com; do
    resolvectl query --cache=no "$dom" >/dev/null 2>&1 || true
  done

  echo ">>> [4/6] Dual GPU: Intel UHD 630 4K60 VA-API (HEVC+H264) + NVIDIA RTX 2060 NVENC + Vulkan..."
  vulkaninfo --summary >/dev/null 2>&1 || true
  nvidia-smi -q >/dev/null 2>&1 || true
  if command -v ffmpeg >/dev/null 2>&1 && [[ -e /dev/dri/renderD128 ]]; then
    ffmpeg -hide_banner -loglevel error -vaapi_device /dev/dri/renderD128 \
      -f lavfi -i testsrc2=size=3840x2160:rate=60:duration=12 \
      -vf 'format=nv12,hwupload' -c:v hevc_vaapi -f null - 2>/dev/null || true
    ffmpeg -hide_banner -loglevel error -vaapi_device /dev/dri/renderD128 \
      -f lavfi -i testsrc2=size=3840x2160:rate=60:duration=10 \
      -vf 'format=nv12,hwupload' -c:v h264_vaapi -f null - 2>/dev/null || true
  fi
  if command -v ffmpeg >/dev/null 2>&1; then
    ffmpeg -hide_banner -loglevel error \
      -f lavfi -i testsrc2=size=1920x1080:rate=60:duration=12 \
      -c:v h264_nvenc -preset p4 -f null - 2>/dev/null || true
  fi

  echo ">>> [5/6] PipeWire 44.1+48kHz (resample.quality=10 + 4-stage LV2 DSP) + /dev/ntsync Proton sync..."
  if [[ -c /dev/ntsync ]]; then
    cat >"$workdir/ntsync_train.c" <<'C'
#include <fcntl.h>
#include <linux/ntsync.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <unistd.h>
int main(void) {
    int dev = open("/dev/ntsync", O_RDWR);
    if (dev < 0) return 0;
    struct ntsync_sem_args s = { .count = 0, .max = 100 };
    int sem = ioctl(dev, NTSYNC_IOC_CREATE_SEM, &s);
    if (sem >= 0) {
        uint32_t obj = (uint32_t)sem;
        for (int i = 0; i < 150000; i++) {
            uint32_t cnt = 1;
            ioctl(sem, NTSYNC_IOC_SEM_RELEASE, &cnt);
            struct ntsync_wait_args wa = { .objs = (uintptr_t)&obj, .count = 1 };
            ioctl(dev, NTSYNC_IOC_WAIT_ANY, &wa);
        }
        close(sem);
    }
    close(dev);
    return 0;
}
C
    if gcc -O3 -march=native "$workdir/ntsync_train.c" -o "$workdir/ntsync_train" 2>/dev/null; then
      "$workdir/ntsync_train" || true
    fi
  fi
  if command -v pw-play >/dev/null 2>&1 && command -v ffmpeg >/dev/null 2>&1; then
    ffmpeg -hide_banner -loglevel error -f lavfi -i anullsrc=r=48000:cl=stereo -t 25 -f wav "$workdir/s48.wav" 2>/dev/null || true
    ffmpeg -hide_banner -loglevel error -f lavfi -i anullsrc=r=44100:cl=stereo -t 25 -f wav "$workdir/s44.wav" 2>/dev/null || true
    chmod 644 "$workdir/s48.wav" "$workdir/s44.wav" 2>/dev/null || true
    sudo -u ${SUDO_USER:-$USER} XDG_RUNTIME_DIR="/run/user/$(id -u "${SUDO_USER:-$USER}")" pw-play "$workdir/s48.wav" 2>/dev/null &
    local p1=$!
    sudo -u ${SUDO_USER:-$USER} XDG_RUNTIME_DIR="/run/user/$(id -u "${SUDO_USER:-$USER}")" pw-play "$workdir/s44.wav" 2>/dev/null &
    local p2=$!
    wait "$p1" "$p2" 2>/dev/null || true
  fi

  if (( extra_secs > 0 )); then
    echo ">>> [6/6] Extra interactive profiling window (${extra_secs}s)..."
    sleep "$extra_secs"
  fi
  rm -rf "$workdir"
}

record_lbr_with_workload() {
  local extra_secs="${1:-120}"
  local out_data="$2"
  [[ -f "$VMLINUX_DBG" ]] || {
    echo "ERROR: $VMLINUX_DBG not found! Run 'ux581-optimize kernel-prep' and reboot first." >&2
    exit 1
  }
  local old_kptr
  old_kptr="$(sysctl -n kernel.kptr_restrict)"
  trap 'sudo sysctl -q kernel.kptr_restrict="'"$old_kptr"'"' EXIT
  sudo sysctl -q kernel.kptr_restrict=0

  echo "=== Starting Intel Coffee Lake-H LBR kernel recording (-N --no-buildid-cache -j any,k -c 2000003) ==="
  sudo perf record -a -N --no-buildid-cache -j any,k -e br_inst_retired.near_taken:k -c 2000003 -o "$out_data" -- bash -c "
    $(declare -f run_full_kernel_workload)
    run_full_kernel_workload '$extra_secs'
  "
  sudo chown "$USER:$USER" "$out_data"
  sudo sysctl -q kernel.kptr_restrict="$old_kptr"
  trap - EXIT
  ls -lh "$out_data"
}

cmd_kernel_autofdo() {
  local extra_secs="0" kbuild_flags=()
  for a in "$@"; do
    case "$a" in
      --rc|--rust|--no-rust) kbuild_flags+=("$a") ;;
      *)
        if [[ "$a" =~ ^[0-9]+$ ]]; then
          extra_secs="$a"
        else
          echo "ERROR: unknown kernel-autofdo flag: $a" >&2
          exit 2
        fi
        ;;
    esac
  done
  local raw="$PROF_DIR/autofdo.perf.data"
  record_lbr_with_workload "$extra_secs" "$raw"
  echo "=== Converting LBR perf data to AutoFDO extbinary ==="
  create_llvm_prof \
    --binary="$VMLINUX_DBG" \
    --profile="$raw" \
    --format=extbinary \
    --out="$PROF_DIR/ux581gv.afdo.tmp"
  mv -f "$PROF_DIR/ux581gv.afdo.tmp" "$PROF_DIR/ux581gv.afdo"
  rm -f "$raw"
  uname -r | awk -F. '{print $1"."$2}' > "$PROF_DIR/.branch.tmp"
  mv -f "$PROF_DIR/.branch.tmp" "$PROF_DIR/.branch"
  ls -lh "$PROF_DIR/ux581gv.afdo"
  echo "=== Building Pass 2B: AutoFDO + Propeller-ready linux-ux581gv ==="
  "$KBUILD" --autofdo "$PROF_DIR/ux581gv.afdo" --prep-propeller --no-pull "${kbuild_flags[@]}"
  echo "Pass 2B complete! Reboot into the AutoFDO kernel, then run 'ux581-optimize kernel-propeller' for the final Propeller pass."
}

cmd_kernel_propeller() {
  local extra_secs="0" kbuild_flags=()
  for a in "$@"; do
    case "$a" in
      --rc|--rust|--no-rust) kbuild_flags+=("$a") ;;
      *)
        if [[ "$a" =~ ^[0-9]+$ ]]; then
          extra_secs="$a"
        else
          echo "ERROR: unknown kernel-propeller flag: $a" >&2
          exit 2
        fi
        ;;
    esac
  done
  [[ -f "$PROF_DIR/ux581gv.afdo" ]] || { echo "Run 'ux581-optimize kernel-autofdo' first!" >&2; exit 1; }
  local raw="$PROF_DIR/propeller.perf.data"
  record_lbr_with_workload "$extra_secs" "$raw"
  echo "=== Converting LBR perf data to Propeller profiles (LLVM 23) ==="
  generate_propeller_profiles \
    --binary="$VMLINUX_DBG" \
    --profile="$raw" \
    --profile_type=PERF_LBR \
    --cc_profile="$PROF_DIR/propeller_cc_profile.txt.tmp" \
    --ld_profile="$PROF_DIR/propeller_ld_profile.txt.tmp" \
    --propeller_options='output_module_name: true'
  mv -f "$PROF_DIR/propeller_cc_profile.txt.tmp" "$PROF_DIR/propeller_cc_profile.txt"
  mv -f "$PROF_DIR/propeller_ld_profile.txt.tmp" "$PROF_DIR/propeller_ld_profile.txt"
  rm -f "$raw"
  uname -r | awk -F. '{print $1"."$2}' > "$PROF_DIR/.branch.tmp"
  mv -f "$PROF_DIR/.branch.tmp" "$PROF_DIR/.branch"
  ls -lh "$PROF_DIR/propeller_cc_profile.txt" "$PROF_DIR/propeller_ld_profile.txt"
  echo "=== Building FINAL Pass 2C: AutoFDO + Propeller + ThinLTO linux-ux581gv ==="
  "$KBUILD" --propeller "$PROF_DIR/ux581gv.afdo" "$PROF_DIR" --no-pull "${kbuild_flags[@]}"
  echo "FINAL AutoFDO + Propeller kernel installed and -dbg removed! Reboot to activate."
}

case "${1:-status}" in
  kernel-prep) shift; "$KBUILD" --pass2a "$@" ;;
  kernel-autofdo) shift; cmd_kernel_autofdo "$@" ;;
  kernel-propeller) shift; cmd_kernel_propeller "$@" ;;
  kernel-build) shift; "$KBUILD" "$@" ;;
  status|hot|bolt|ux581-rs|stress|trim-once|update)
    if [[ -x /usr/local/bin/ux581-optimize ]]; then
      exec /usr/local/bin/ux581-optimize "$@"
    fi
    echo "ERROR: /usr/local/bin/ux581-optimize not found; legacy bash implementation is disabled for safety." >&2
    exit 1
    ;;
  *) echo "Usage: ux581-optimize {status|kernel-prep [--rc|--rust|--no-rust]|kernel-autofdo [extra_s] [--rc|--rust|--no-rust]|kernel-propeller [extra_s] [--rc|--rust|--no-rust]|kernel-build [--rc|--rust|--no-rust]|hot [pkgs]|bolt [secs]|ux581-rs|stress [secs]|trim-once|update}" >&2; exit 1 ;;
esac
