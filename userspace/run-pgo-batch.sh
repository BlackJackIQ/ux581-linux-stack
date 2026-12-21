#!/usr/bin/env bash
# UX581GV Offline-capable background PGO + rust-nightly batch builder & A/B verifier.
set -euo pipefail

HOT="$HOME/src/ux581-hot"
LOG="/tmp/ux581-pgo-batch.log"
REPORT="$HOME/ux581-pgo-batch-report.txt"
PKGS=(ripgrep jaq sudo-rs paru gjs gtk4 mesa)

exec > >(tee "$LOG") 2>&1

t_start=$(date +%s)
echo "=== UX581GV PGO + Nightly Batch START: $(date '+%F %T') ==="

# 1. Measure baseline performance BEFORE rebuild (Rule 17: instrument first!)
echo "=== [BEFORE] Capturing baseline micro-benchmarks ==="
BENCH_JSON="/tmp/ux581-bench-big.json"
cleanup_batch() {
  rm -f "$BENCH_JSON" /tmp/ux581-bench-mesa "$HOT/.batch-temp-deps"
}
trap cleanup_batch EXIT
python3 -c 'import json; print(json.dumps([{"id":i,"grp":"g"+str(i%32),"val":i*1.25,"tags":["ux581","pgo","k"+str(i%7)],"ok":(i%3==0)} for i in range(40000)]))' > "$BENCH_JSON"
cc -O2 "$HOT/mesa-pgo-bench.c" -o /tmp/ux581-bench-mesa -lEGL -lGL -lgbm -lm

bench_ms() {
  local label="$1"; shift
  local best=999999999
  for _r in 1 2 3; do
    local a b d rc=0
    a=$(date +%s%3N)
    "$@" >/dev/null 2>&1 || rc=$?
    b=$(date +%s%3N)
    if (( rc != 0 && rc != 1 )); then
      echo "${label}=ERR(${rc})"
      return 0
    fi
    d=$((b - a))
    (( d < best )) && best=$d
  done
  echo "$label=${best}ms"
}

B_RG=$(bench_ms rg_before rg -P -c '(?:function|struct|impl|async|pub\s+fn)\s+[A-Za-z_][A-Za-z0-9_]{2,}' "$HOME/src/ux581-rs/crates" "$HOME/Documents/Obsidian")
B_JAQ=$(bench_ms jaq_before jaq '[.[] | select(.ok) | {id, grp, s: (.val * 2)}] | group_by(.grp) | map({g: .[0].grp, n: length, sum: (map(.s) | add)})' "$BENCH_JSON")
B_GJS=$(bench_ms gjs_before gjs "$HOT/gfx-bench.js" all 80)
B_GTK=$(bench_ms gtk4_before env GSK_RENDERER=gl gtk4-rendernode-tool benchmark --renderer=gl --runs=15 "$HOT/gtk4-pgo.node")
[[ "$B_GTK" == *=ERR* ]] && B_GTK=$(bench_ms gtk4_before env GSK_RENDERER=cairo gtk4-rendernode-tool benchmark --renderer=cairo --runs=15 "$HOT/gtk4-pgo.node")
B_MESA=$(bench_ms mesa_before /tmp/ux581-bench-mesa)
echo "BEFORE: $B_RG | $B_JAQ | $B_GJS | $B_GTK | $B_MESA"

# 2. Build and install all 7 packages strictly offline (zero network needed)
echo "=== Building 7 PGO/Nightly packages (UX581_OFFLINE=1, RAM /tmp) ==="
OK_PKGS=()
FAIL_PKGS=()
for p in "${PKGS[@]}"; do
  p0=$(date +%s)
  echo ">>> [$p] START $(date '+%H:%M:%S')"
  if UX581_OFFLINE=1 "$HOT/rebuild-hot.sh" --offline "$p"; then
    p1=$(date +%s)
    echo ">>> [$p] OK in $((p1 - p0))s"
    OK_PKGS+=("$p($((p1 - p0))s)")
    # Immediate safety smoke check right after sudo-rs
    if [[ "$p" == "sudo-rs" ]]; then
      if [[ "$(stat -c %a /usr/bin/sudo-rs)" == "4755" && "$(stat -c %a /usr/bin/su-rs)" == "4755" ]] && /usr/local/bin/sudo -n true && /usr/bin/sudo-rs --version >/dev/null; then
        echo ">>> [sudo-rs] SUID (4755) + live check: PASS"
      else
        echo "!!! [sudo-rs] SUID/live check FAILED — aborting batch to protect sudo!" >&2
        FAIL_PKGS+=("sudo-rs-verify")
        break
      fi
    fi
  else
    p1=$(date +%s)
    echo "!!! [$p] FAILED after $((p1 - p0))s — continuing"
    FAIL_PKGS+=("$p")
  fi
done

# 3. Rebuild ux581-ops (offline, cached in RAM) so updated 69-pkg HOT_CHECK_MAP & HOME_RELS are live
echo "=== Rebuilding ux581-ops with updated 69-pkg map + backup list ==="
if ! /usr/local/bin/ux581-optimize ux581-rs ops; then
  echo "!!! [ux581-ops] rebuild FAILED!" >&2
  FAIL_PKGS+=("ux581-ops")
fi

# 4. Clean temporary makedepends installed for offline run
if [[ -s "$HOT/.batch-temp-deps" ]]; then
  mapfile -t REM_DEPS < <(grep -v '^[[:space:]]*$' "$HOT/.batch-temp-deps" || true)
  CLEAN_DEPS=()
  for d in "${REM_DEPS[@]}"; do
    pacman -Qq "$d" >/dev/null 2>&1 && CLEAN_DEPS+=("$d")
  done
  if [[ ${#CLEAN_DEPS[@]} -gt 0 ]]; then
    echo "=== Removing ${#CLEAN_DEPS[@]} temporary makedepends ==="
    sudo pacman -Rns --noconfirm "${CLEAN_DEPS[@]}" || true
  fi
  rm -f "$HOT/.batch-temp-deps"
fi

# 4. Measure AFTER performance
echo "=== [AFTER] Capturing post-PGO micro-benchmarks ==="
A_RG=$(bench_ms rg_after rg -P -c '(?:function|struct|impl|async|pub\s+fn)\s+[A-Za-z_][A-Za-z0-9_]{2,}' "$HOME/src/ux581-rs/crates" "$HOME/Documents/Obsidian")
A_JAQ=$(bench_ms jaq_after jaq '[.[] | select(.ok) | {id, grp, s: (.val * 2)}] | group_by(.grp) | map({g: .[0].grp, n: length, sum: (map(.s) | add)})' "$BENCH_JSON")
A_GJS=$(bench_ms gjs_after gjs "$HOT/gfx-bench.js" all 80)
A_GTK=$(bench_ms gtk4_after env GSK_RENDERER=gl gtk4-rendernode-tool benchmark --renderer=gl --runs=15 "$HOT/gtk4-pgo.node")
[[ "$A_GTK" == *=ERR* ]] && A_GTK=$(bench_ms gtk4_after env GSK_RENDERER=cairo gtk4-rendernode-tool benchmark --renderer=cairo --runs=15 "$HOT/gtk4-pgo.node")
A_MESA=$(bench_ms mesa_after /tmp/ux581-bench-mesa)
echo "AFTER:  $A_RG | $A_JAQ | $A_GJS | $A_GTK | $A_MESA"

rm -f "$BENCH_JSON" /tmp/ux581-bench-mesa

# 5. Live verification & clean summary report
t_end=$(date +%s)
{
  echo "UX581GV PGO + Nightly Batch Report ($(date '+%F %T'), elapsed $((t_end - t_start))s)"
  echo "OK (${#OK_PKGS[@]}):   ${OK_PKGS[*]:-none}"
  echo "FAIL (${#FAIL_PKGS[@]}): ${FAIL_PKGS[*]:-none}"
  echo ""
  echo "Versions:"
  pacman -Q ripgrep jaq sudo-rs paru gjs gtk4 mesa vulkan-intel || true
  echo ""
  echo "Live checks:"
  echo "  rg:      $(rg --version | awk 'NR==1')"
  echo "  jaq:     $(jaq --version | awk 'NR==1')"
  echo "  sudo-rs: $(/usr/local/bin/sudo --version | awk 'NR==1') (sudo -n true: $(/usr/local/bin/sudo -n true && echo OK || echo FAIL))"
  echo "  paru:    $(paru --version | awk 'NR==1')"
  echo "  gjs:     $(gjs --version | awk 'NR==1')"
  echo "  vulkan:  $(vulkaninfo --summary 2>/dev/null | grep -E 'deviceName|driverInfo' | tr '\n' ' ' || echo n/a)"
  echo ""
  echo "Benchmarks (best of 3):"
  echo "  BEFORE: $B_RG | $B_JAQ | $B_GJS | $B_GTK | $B_MESA"
  echo "  AFTER:  $A_RG | $A_JAQ | $A_GJS | $A_GTK | $A_MESA"
} | tee "$REPORT"

if command -v notify-send >/dev/null 2>&1; then
  notify-send -u normal "UX581GV" "OK: ${#OK_PKGS[@]}/7 | FAIL: ${#FAIL_PKGS[@]} | Отчёт: ~/ux581-pgo-batch-report.txt" || true
fi

[[ ${#FAIL_PKGS[@]} -eq 0 ]]
