#!/usr/bin/env bash
# UX581GV Hot Native Userspace Builder (-O3 -march=native -fno-semantic-interposition -flto=auto)
# Fast release-tarball builds tailored strictly to installed UX581GV subpackages (no docs/foreign GPU bloat).
# Usage: ./rebuild-hot.sh [pkg1 pkg2 ...]   (defaults: pixman cairo glib2 lsp-plugins pipewire wireplumber mutter gnome-shell mesa lib32-mesa gamescope)
set -euo pipefail

# One build at a time (hot packages / kernel / BOLT / bolt-restore): same lock as ux581-optimize.
# flock -o closes the lock fd for the script, so gpg-agent and other daemons cannot keep it held.
if [[ -z "${UX581_BUILD_LOCK_HELD:-}" ]]; then
  exec env UX581_BUILD_LOCK_HELD=1 flock --verbose -o -w 60 -E 75 "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ux581-build.lock" "$BASH" "$0" "$@"
fi

HOT_DIR="$HOME/src/ux581-hot"
mkdir -p "$HOT_DIR" "$HOT_DIR/_sources"
export SRCDEST="$HOT_DIR/_sources"
OFFLINE="${UX581_OFFLINE:-0}"
PKGS=()
for arg in "$@"; do
  if [[ "$arg" == "--offline" ]]; then
    OFFLINE=1
  else
    PKGS+=("$arg")
  fi
done
if [[ ${#PKGS[@]} -eq 0 ]]; then
  PKGS=(wayland egl-wayland egl-wayland2 egl-gbm egl-x11 libdecor libglvnd libva libdisplay-info libevdev gdk-pixbuf2 libxcb libx11 libxkbcommon dbus-broker zstd lz4 zlib-ng libdeflate xxhash bzip2 libffi vulkan-icd-loader sqlite pcre2 fribidi lcms2 libpng libwebp dav1d libdrm libepoxy graphene libinput fontconfig pixman cairo glib2 freetype2 harfbuzz pango gjs gtk4 libadwaita intel-media-driver alsa-lib opus libsndfile lsp-plugins pipewire wireplumber mutter gnome-shell xorg-xwayland expat libxml2 brotli libjpeg-turbo json-glib vte3 mesa lib32-mesa gamescope mangohud lib32-mangohud ripgrep jaq sudo-rs paru)
fi

# Upstream moved a git source: makepkg refuses a cached clone whose origin differs from the PKGBUILD, so repoint it
retarget_git_sources() {
  local entry url name cur
  while IFS= read -r entry; do
    url="${entry#*::}"
    [[ "$url" == git+* || "$url" == git://* ]] || continue
    url="${url#git+}"
    url="${url%%#*}"
    url="${url%%\?*}"
    if [[ "$entry" == *::* ]]; then
      name="${entry%%::*}"
    else
      name="${url%/}"
      name="${name##*/}"
      name="${name%%.git*}"
    fi
    [[ -d "$SRCDEST/$name" ]] || continue
    cur="$(git -C "$SRCDEST/$name" config --get remote.origin.url || true)"
    if [[ -n "$cur" && "${cur%%.git}" != "${url%%.git}" ]]; then
      echo "[$1] source $name moved: $cur -> $url"
      git -C "$SRCDEST/$name" remote set-url origin "$url"
    fi
  done < <(bash -c 'source PKGBUILD; printf "%s\n" "${source[@]}" "${source_x86_64[@]}"')
}

build_one() {
  local repo="$1"
  local dir="$HOT_DIR/$repo"
  echo "=== [$repo] Syncing PKGBUILD (offline=$OFFLINE) ==="
  if [[ -d "$dir/.git" ]]; then
    git -C "$dir" reset --hard -q
    git -C "$dir" clean -fdx -q
    if [[ "$OFFLINE" != "1" ]]; then
      git -C "$dir" pull --ff-only -q
    fi
  else
    if [[ "$OFFLINE" == "1" ]]; then
      echo "[$repo] Missing local git repo $dir in offline mode!" >&2
      return 1
    fi
    if [[ "$repo" == "paru" ]]; then
      (cd "$HOT_DIR" && git clone --quiet https://aur.archlinux.org/paru.git paru)
    else
      (cd "$HOT_DIR" && pkgctl repo clone --protocol=https "$repo")
    fi
  fi

  cd "$dir"
  mapfile -t built_names < <(bash -c 'source PKGBUILD; printf "%s\n" "${pkgname[@]}"')
  local inst_pkgs=()
  for sub in "${built_names[@]}"; do
    if pacman -Qq "$sub" &>/dev/null; then
      inst_pkgs+=("$sub")
    fi
  done
  if [[ ${#inst_pkgs[@]} -eq 0 ]]; then
    echo "[$repo] No subpackages currently installed; skipping."
    return 0
  fi

  local git_ver git_epoch git_pkgver git_rel base_rel new_rel fullver repo_ver repo_epoch repo_rel
  git_ver="$(bash -c 'source PKGBUILD; echo "${epoch:+$epoch:}${pkgver}-${pkgrel}"')"
  git_epoch="$(bash -c 'source PKGBUILD; echo "${epoch:-0}"')"
  git_pkgver="$(bash -c 'source PKGBUILD; echo "${pkgver}"')"
  git_rel="${git_ver##*-}"
  base_rel="${git_rel%%.*}"
  # Match highest epoch/pkgrel from enabled repos (e.g. cachyos-v3 mesa epoch=3) when pkgver matches
  repo_ver="$(LC_ALL=C pacman -Si "${inst_pkgs[0]}" 2>/dev/null | awk '/^Version[[:space:]]*:/ {print $3; exit}' || true)"
  if [[ -n "$repo_ver" ]]; then
    repo_epoch=0
    [[ "$repo_ver" == *:* ]] && repo_epoch="${repo_ver%%:*}"
    if [[ "$repo_epoch" =~ ^[0-9]+$ && "$git_epoch" =~ ^[0-9]+$ ]] && (( repo_epoch > git_epoch )); then
      git_epoch="$repo_epoch"
    fi
    local repo_noepoch="${repo_ver#*:}"
    if [[ "${repo_noepoch%-*}" == "$git_pkgver" ]]; then
      repo_rel="${repo_noepoch##*-}"
      local repo_base="${repo_rel%%.*}"
      if [[ "$repo_base" =~ ^[0-9]+$ && "$base_rel" =~ ^[0-9]+$ ]] && (( repo_base > base_rel )); then
        base_rel="$repo_base"
      fi
    fi
  fi
  new_rel="${base_rel}.10"
  if (( git_epoch > 0 )); then
    fullver="${git_epoch}:${git_pkgver}-${new_rel}"
  else
    fullver="${git_pkgver}-${new_rel}"
  fi

  if [[ "$repo" == "mangohud" || "$repo" == "lib32-mangohud" ]]; then
    local mpatch="$HOT_DIR/patches/ux581-mangohud-capsule.patch"
    if [[ ! -f "$mpatch" ]]; then
      echo "[$repo] Missing custom patch $mpatch!" >&2
      return 1
    fi
    cp -f "$mpatch" "$dir/ux581-capsule.patch"
  fi

  # Apply bespoke UX581GV speed/tarball adaptations per package
  python3 - "$repo" "$new_rel" "$git_epoch" "${inst_pkgs[*]}" "$HOT_DIR" <<'PY' || return 1
import pathlib, re, sys

repo, new_rel, target_epoch, inst_str, hot_dir = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
gfx_bench = f"{hot_dir}/gfx-bench.js"
mesa_bench = f"{hot_dir}/mesa-pgo-bench.c"
gtk4_node = f"{hot_dir}/gtk4-pgo.node"
inst = inst_str.split()
p = pathlib.Path("PKGBUILD")
s = p.read_text()

def sub1(src, pat, repl, desc, flags=0):
    out, n = re.subn(pat, repl, src, count=1, flags=flags)
    assert n == 1, f"{repo}: PKGBUILD patch failed ({desc}): matched {n}"
    return out

def skip_sums(src, key):
    m = re.search(r'^source=\(([\s\S]*?)\)', src, flags=re.M)
    assert m, f"{repo}: PKGBUILD missing source=() for {key}"
    # Strip comments and account for bash brace expansions like foo.tar.xz{,.sig}
    body = re.sub(r'#.*', '', m.group(1))
    import shlex
    n = 0
    for tok in shlex.split(body):
        cnt = 1
        for bm in re.finditer(r'(?<!\$)\{([^{}]*,[^{}]*)\}', tok):
            cnt *= len(bm.group(1).split(','))
        n += cnt
    assert n >= 1, f"{repo}: empty source=() for {key}"
    skips = ' '.join(["'SKIP'"] * n)
    return re.sub(rf'{key}=\([\s\S]*?\)', f'{key}=({skips})', src, count=1)

s = sub1(s, r'^pkgrel=.*$', f'pkgrel={new_rel}', 'pkgrel', flags=re.M)
if target_epoch > 0:
    if re.search(r'^epoch=', s, flags=re.M):
        s = re.sub(r'^epoch=.*$', f'epoch={target_epoch}', s, count=1, flags=re.M)
    else:
        s = re.sub(r'^pkgver=', f'epoch={target_epoch}\npkgver=', s, count=1, flags=re.M)

if repo == "mutter":
    # Use official GNOME release tarball (3.5 MB vs 300 MB slow git clone) & skip docs
    s = re.sub(
        r'source=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
        'source=("https://download.gnome.org/sources/mutter/${pkgver%%.*}/mutter-$pkgver.tar.xz")\nb2sums=("SKIP")',
        s, count=1,
    )
    s = s.replace('cd mutter', 'cd mutter-$pkgver')
    s = s.replace('arch-meson mutter build', 'arch-meson mutter-$pkgver build')
    s = s.replace('-D docs=true', '-D docs=false\n    -D profiler=false')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(mutter)', s, count=1)
    s = re.sub(r'\s*_pick docs .*\n', '\n', s)
    for drop in ('gi-docgen', 'sysprof'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "gnome-shell":
    # Use official GNOME release tarball (2.1 MB, bundles gvc/shew subprojects) & skip docs
    s = re.sub(
        r'source=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
        'source=("https://download.gnome.org/sources/gnome-shell/${pkgver%%.*}/gnome-shell-$pkgver.tar.xz")\nb2sums=("SKIP")',
        s, count=1,
    )
    s = re.sub(r'prepare\(\) \{[\s\S]*?\n\}', 'prepare() {\n  cd "$pkgbase-$pkgver"\n}', s, count=1)
    s = s.replace('arch-meson $pkgbase build', 'arch-meson "$pkgbase-$pkgver" build')
    s = s.replace('-D gtk_doc=true', '-D gtk_doc=false')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(gnome-shell)', s, count=1)
    s = re.sub(r'\s*mkdir -p doc/usr/share\n\s*mv \{"\$pkgdir",doc\}/usr/share/doc\n', '\n', s)
    for drop in ('gi-docgen', 'asciidoc'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "pipewire":
    # Fast archive tarball + drop unused optional backends (keep gstreamer/alsa/bluez5/pulse/jack)
    s = re.sub(
        r'"git\+https://gitlab\.freedesktop\.org/pipewire/pipewire\.git#tag=\$pkgver"',
        '"https://gitlab.freedesktop.org/pipewire/pipewire/-/archive/$pkgver/pipewire-$pkgver.tar.gz"',
        s, count=1,
    )
    s = re.sub(r'b2sums=\([\s\S]*?\)', lambda m: re.sub(r"'[0-9a-f]{128}'", "'SKIP'", m.group(0), count=1), s, count=1)
    s = s.replace('cd pipewire', 'ln -sfn "pipewire-$pkgver" pipewire\n  cd pipewire')
    s = s.replace('-D docs=enabled', '-D docs=disabled\n    -D jack=disabled\n    -D libffado=disabled\n    -D libcamera=disabled\n    -D onnxruntime=disabled\n    -D roc=disabled\n    -D avb=disabled\n    -D raop=disabled\n    -D v4l2=disabled\n    -D examples=disabled\n    -D tests=disabled')
    for drop in ('jack2', 'libcamera', 'libffado', 'onnxruntime', 'roc-toolkit', 'graphviz'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)
    s = s.replace('rm -rv etc usr/{bin,include,share}', 'rm -rfv etc usr/{bin,include,share}')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(' + ' '.join(inst) + ')', s, count=1)
    for dead in ('onnx', 'docs', 'ffado', 'jack-client', 'libcamera', 'roc', 'v4l2', 'zeroconf'):
        s = re.sub(rf'^\s*_pick {dead} .*\n', '', s, flags=re.M)

elif repo in ("mesa", "lib32-mesa"):
    # Bespoke UX581GV Intel UHD 630 (Coffee Lake Gen9.5): pure iris OpenGL, NO llvmpipe, NO 147 MiB libLLVM!
    # 64-bit keeps intel ANV Vulkan + device-select; 32-bit drops Vulkan (lib32-nvidia-utils serves Steam)
    s = s.replace('--optimization 2', '--optimization 3')
    s = s.replace('-D gallium-drivers=all', '-D gallium-drivers=iris\n    -D draw-use-llvm=false\n    -D gallium-va=disabled')
    s = s.replace('-D gallium-extra-hud=true', '-D gallium-extra-hud=false')
    s = s.replace('-D video-codecs=all', "-D video-codecs=''")
    if repo == "mesa":
        s, n_vd = re.subn(r'-D vulkan-drivers=[^\n]+', '-D vulkan-drivers=intel', s, count=1)
        s, n_vl = re.subn(r'-D vulkan-layers=[^\n]+', '-D vulkan-layers=device-select', s, count=1)
        assert n_vd == 1 and n_vl == 1, f"mesa: vulkan option patch failed ({n_vd},{n_vl})"
    else:
        s, n_vd = re.subn(r'-D vulkan-drivers=[^\n]+', "-D vulkan-drivers=''", s, count=1)
        s, n_vl = re.subn(r'-D vulkan-layers=[^\n]+', "-D vulkan-layers=''", s, count=1)
        assert n_vd == 1 and n_vl == 1, f"lib32-mesa: vulkan option patch failed ({n_vd},{n_vl})"
    s = s.replace('-D gallium-rusticl=true', '-D gallium-rusticl=false')
    s = s.replace('-D html-docs=enabled', '-D html-docs=disabled')
    s = s.replace('-D valgrind=enabled', '-D valgrind=disabled')
    s = s.replace('-D intel-rt=enabled', '-D intel-rt=disabled')
    s = s.replace('-D amdgpu-virtio=true', '-D amdgpu-virtio=false')
    s = s.replace('-D panfrost-virtio=true', '-D panfrost-virtio=false')
    s = s.replace('-D intel-virtio-experimental=true', '-D intel-virtio-experimental=false')
    s = re.sub(r'^\s*-D freedreno-kmds=.*\n', '', s, flags=re.M)
    s = re.sub(r'^\s*-D gallium-rusticl-enable-drivers=.*\n', '', s, flags=re.M)
    s = s.replace('rm -rv etc usr/{bin,include,share}', 'rm -rfv etc usr/{bin,include,share}')
    s = s.replace('libvulkan_intel{,_hasvk}.so', 'libvulkan_intel.so')
    s = s.replace('intel{,_hasvk}_icd.json', 'intel_icd.json')
    s = s.replace('intel{,_hasvk}_icd.i686.json', 'intel_icd.i686.json')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(' + ' '.join(inst) + ')', s, count=1)
    dead_picks = ['opencl', 'vkasahi', 'vkbrcom', 'vkd3d12', 'vkfdreno', 'vkgfxstr', 'vknvidia', 'vkpfrost', 'vkpowrvr', 'vkradeon', 'vkswrast', 'vkvirtio', 'vklayer', 'docs']
    if repo == "lib32-mesa":
        dead_picks += ['vkintel', 'vkdevice']
        s = re.sub(
            r'(package_lib32-mesa\(\)\s*\{[\s\S]*?depends=\([\s\S]*?)\n\s*lib32-llvm-libs\b',
            r'\1',
            s,
            count=1,
        )
    for dead in dead_picks:
        s = re.sub(rf'^\s*_pick {dead} .*\n', '', s, flags=re.M)
    for drop in ('valgrind', 'python-sphinx', 'python-sphinx-hawkmoth', 'cbindgen', 'rust-bindgen', 'directx-headers', 'lib32-directx-headers', 'lib32-rust-libs', 'venus-protocol'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)
    if repo == "mesa":
        # 2-pass GCC PGO for 64-bit Mesa (iris OpenGL + ANV Vulkan) via headless GBM/EGL trainer
        pgo_mesa = r"""  _pgo="/tmp/ux581-pgo-mesa"; rm -rf "$_pgo" build && mkdir -p "$_pgo"
  trap 'rm -rf "$_pgo"; trap - RETURN' RETURN
  _oc="$CFLAGS"; _ox="$CXXFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" CXXFLAGS="$_ox -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  arch-meson mesa-$_pkgver build "${meson_options[@]}"
  meson compile -C build
  meson install -C build --no-rebuild --destdir "$_pgo/stage" >/dev/null
  cc -O2 __UX581_MESA_BENCH__ -o "$_pgo/mesa-bench" -lEGL -lGL -lgbm -lm
  printf '{"file_format_version":"1.0.0","ICD":{"library_path":"%s"}}\n' "$_pgo/stage/usr/lib/libEGL_mesa.so.0" > "$_pgo/egl_mesa.json"
  for _i in 1 2 3; do
    env -u LD_PRELOAD \
      LD_LIBRARY_PATH="$_pgo/stage/usr/lib" \
      LIBGL_DRIVERS_PATH="$_pgo/stage/usr/lib/dri" \
      GBM_BACKENDS_PATH="$_pgo/stage/usr/lib/gbm" \
      MESA_LOADER_DRIVER_OVERRIDE=iris \
      __EGL_VENDOR_LIBRARY_FILENAMES="$_pgo/egl_mesa.json" \
      "$_pgo/mesa-bench"
  done
  if [[ -f "$_pgo/stage/usr/share/vulkan/icd.d/intel_icd.json" ]]; then
    sed "s|/usr/lib/|$_pgo/stage/usr/lib/|g" "$_pgo/stage/usr/share/vulkan/icd.d/intel_icd.json" > "$_pgo/intel_vk.json"
    env -u LD_PRELOAD LD_LIBRARY_PATH="$_pgo/stage/usr/lib" VK_ICD_FILENAMES="$_pgo/intel_vk.json" vulkaninfo --summary >/dev/null 2>&1 || true
    if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
      env -u LD_PRELOAD LD_LIBRARY_PATH="$_pgo/stage/usr/lib" VK_ICD_FILENAMES="$_pgo/intel_vk.json" timeout 3 vkcube --wsi wayland --c 90 >/dev/null 2>&1 || true
    fi
  fi
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "mesa PGO gcda files: $_gcda"
  test "$_gcda" -ge 40
  rm -rf build
  export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" CXXFLAGS="$_ox -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  arch-meson mesa-$_pkgver build "${meson_options[@]}"
  meson compile -C build
  rm -rf "$_pgo" """
        s = sub1(
            s,
            r'  arch-meson mesa-\$_pkgver build "\$\{meson_options\[@\]\}"\n  meson compile -C build',
            lambda _: pgo_mesa,
            'mesa PGO build',
        )

elif repo == "intel-media-driver":
    # Bespoke UX581GV Coffee Lake (Gen9.5 UHD 630 0x3e9b: CFL -> KBL -> SKL VDBOX base): strip BXT/GLK/CML/CMPV and all Gen8/Gen11/Gen12/Xe/MTL/ARL/BMG/LNL/NVL/CRI/PTL
    s = s.replace("-G 'Unix Makefiles'",
                  "-G Ninja -DGEN8=OFF -DGEN9=ON -DGEN9_CFL=ON -DGEN9_KBL=ON -DGEN9_SKL=ON -DGEN9_BXT=OFF -DGEN9_GLK=OFF -DGEN9_CML=OFF -DGEN9_CMPV=OFF -DGEN11=OFF -DGEN12=OFF -DMTL=OFF -DARL=OFF -DBMG=OFF -DLNL=OFF -DNVL=OFF -DCRI=OFF -DPTL=OFF")
    s = s.replace('cmake --build build', 'cmake --build build -j"$(nproc)"')

elif repo == "freetype2":
    # Build pure freetype2 without ft2demos/qt6-base/librsvg/docs
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(freetype2)', s, count=1)
    for drop in ('qt6-base', 'librsvg', 'cairo', 'glib2', 'harfbuzz', 'libx11'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)
    s = re.sub(r'^\s*https://download-mirror\.savannah\.gnu\.org/releases/freetype/(freetype-doc|ft2demos)-.*\n', '', s, flags=re.M)
    s = skip_sums(s, 'b2sums')
    s = re.sub(r'prepare\(\) \{[\s\S]*?\n\}',
               'prepare() {\n  cd freetype-$pkgver\n  patch -Np1 -i ../0001-Enable-table-validation-modules.patch\n  patch -Np1 -i ../0002-Enable-subpixel-rendering.patch\n  patch -Np1 -i ../0003-Enable-long-PCF-family-names.patch\n}',
               s, count=1)
    s = sub1(s, r'build\(\) \{[\s\S]*?\n\}',
               r"""build() {
  _pgo="/tmp/ux581-pgo-freetype2"; rm -rf "$_pgo" build && mkdir -p "$_pgo"
  _oc="$CFLAGS"; _ox="$CXXFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" CXXFLAGS="$_ox -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  arch-meson freetype-$pkgver build -D default_library=shared -D error_strings=true -D harfbuzz=dynamic -D hvf=disabled
  meson compile -C build
  _so="$(find build -maxdepth 3 -name 'libfreetype.so.*' -type f | awk 'NR==1')"
  env LD_PRELOAD="$_so" gjs __UX581_GFX_BENCH__ all 80 >/dev/null
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "freetype2 PGO gcda: $_gcda"
  test "$_gcda" -ge 10
  rm -rf build
  export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" CXXFLAGS="$_ox -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  arch-meson freetype-$pkgver build -D default_library=shared -D error_strings=true -D harfbuzz=dynamic -D hvf=disabled
  meson compile -C build
  rm -rf "$_pgo"
}""",
               'freetype2 PGO build')
    s = re.sub(r'^\s*_pick demos .*\n', '', s, flags=re.M)

elif repo == "harfbuzz":
    # Fast release tarball, no docs/utils/chafa/glfw/glew
    s = re.sub(r'source=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
               'source=("https://github.com/harfbuzz/harfbuzz/releases/download/$pkgver/harfbuzz-$pkgver.tar.xz")\nb2sums=("SKIP")',
               s, count=1)
    s = s.replace('cd harfbuzz', 'cd harfbuzz-$pkgver')
    pgo_hb = r"""  _pgo="/tmp/ux581-pgo-harfbuzz"; rm -rf "$_pgo" build && mkdir -p "$_pgo"
  _oc="$CFLAGS"; _ox="$CXXFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" CXXFLAGS="$_ox -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  arch-meson harfbuzz-$pkgver build -D docs=disabled -D tests=disabled -D utilities=disabled -D chafa=disabled "${meson_options[@]}"
  meson compile -C build
  _so="$(find build -maxdepth 3 -name 'libharfbuzz.so.*' -type f | awk 'NR==1')"
  env LD_PRELOAD="$_so" gjs __UX581_GFX_BENCH__ all 80 >/dev/null
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "harfbuzz PGO gcda: $_gcda"
  test "$_gcda" -ge 10
  rm -rf build
  export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" CXXFLAGS="$_ox -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  arch-meson harfbuzz-$pkgver build -D docs=disabled -D tests=disabled -D utilities=disabled -D chafa=disabled "${meson_options[@]}"
  meson compile -C build
  rm -rf "$_pgo" """
    s = sub1(s, r'  arch-meson harfbuzz build[\s\S]*?meson compile -C build', lambda _: pgo_hb, 'harfbuzz PGO build')
    s = s.replace('harfbuzz/COPYING', 'harfbuzz-$pkgver/COPYING')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(' + ' '.join(inst) + ')', s, count=1)
    for dead in ('hb-utils', 'hb-docs'):
        s = re.sub(rf'^\s*_pick {dead} .*\n', '', s, flags=re.M)
    for drop in ('chafa', 'glew', 'glfw', 'gtk-doc', 'help2man', 'ragel', 'git', 'libgl'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "pango":
    # Fast GNOME release tarball, no docs/man/sysprof
    s = re.sub(r'source=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
               'source=("https://download.gnome.org/sources/pango/${pkgver%.*}/pango-$pkgver.tar.xz")\nb2sums=("SKIP")',
               s, count=1)
    s = s.replace('cd pango', 'cd pango-$pkgver')
    s = s.replace('arch-meson pango build', 'arch-meson pango-$pkgver build')
    s = s.replace('-D documentation=true', '-D documentation=false')
    s = s.replace('-D man-pages=true', '-D man-pages=false')
    s = s.replace('-D sysprof=enabled', '-D sysprof=disabled')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(pango)', s, count=1)
    s = re.sub(r'\s*mkdir -p doc/usr/share\n\s*mv \{"\$pkgdir",doc\}/usr/share/doc\n', '\n', s)
    for drop in ('gi-docgen', 'help2man', 'python-docutils', 'git'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "cairo":
    # Fast official release tarball & skip gtk-doc/valgrind
    s = re.sub(
        r'source=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
        'source=("https://www.cairographics.org/releases/cairo-$pkgver.tar.xz")\nb2sums=("SKIP")',
        s, count=1,
    )
    s = s.replace('cd cairo', 'cd cairo-$pkgver')
    s = s.replace('arch-meson cairo build', 'arch-meson cairo-$pkgver build')
    s = s.replace('-D gtk_doc=true', '-D gtk_doc=false')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(cairo)', s, count=1)
    s = re.sub(r'\s*mkdir -p doc/usr/share\n\s*mv \{"\$pkgdir",doc\}/usr/share/gtk-doc\n', '\n', s)
    for drop in ('gtk-doc', 'valgrind'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "glib2":
    # Fast official GNOME tarball (bundles gvdb) & skip docs/sysprof/-g3
    s = re.sub(
        r'"git\+https://gitlab\.gnome\.org/GNOME/glib\.git\?signed#tag=\$pkgver"\n\s*"git\+https://gitlab\.gnome\.org/GNOME/gvdb\.git"',
        '"https://download.gnome.org/sources/glib/${pkgver%.*}/glib-$pkgver.tar.xz"',
        s, count=1,
    )
    s = re.sub(r"b2sums=\('[^']*'\n\s*'SKIP'", "b2sums=('SKIP'", s, count=1)
    s = re.sub(
        r'prepare\(\) \{[\s\S]*?\n\}',
        'prepare() {\n  cd glib-$pkgver\n  patch -Np1 < ../0001-glib-compile-schemas-Remove-noisy-deprecation-warnin.patch\n  patch -Np1 < ../0002-gdesktopappinfo-Add-more-known-terminals.patch\n}',
        s, count=1,
    )
    s = s.replace('arch-meson glib build', 'arch-meson glib-$pkgver build')
    s = s.replace('-D documentation=true', '-D documentation=false')
    s = s.replace('-D sysprof=enabled', '-D sysprof=disabled')
    s = s.replace('CFLAGS+=" -g3"\n  CXXFLAGS+=" -g3"', '# skip -g3')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(' + ' '.join(inst) + ')', s, count=1)
    s = re.sub(r'\s*_pick docs .*\n', '\n', s)
    for drop in ('gi-docgen',):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "lsp-plugins":
    # Build LV2-only (12x faster) + inject -Wl,--emit-relocs into SO_FLAGS for LLVM BOLT
    s = s.replace('$pkgname-src-$pkgver.tar.gz', '$pkgbase-src-$pkgver.tar.gz')
    s = s.replace("FEATURES='clap doc gst jack ladspa launcher lv2 pipewire standalone ui vst2 vst3 xdg'", "FEATURES='lv2'")
    s = s.replace('make "${config_options[@]}"', 'make "${config_options[@]}"\n  echo "SO_FLAGS += -Wl,--emit-relocs" >> "$_dir/.config.mk"')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(lsp-plugins-lv2)', s, count=1)
    for drop in ('gstreamer', 'gst-plugins-base', 'ladspa'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)
    s = re.sub(
        r'(package_lsp-plugins-lv2\(\) \{[\s\S]*?)mv -v \$pkgname/\* "\$pkgdir"',
        r'\1make FEATURES=lv2 PREFIX=/usr DESTDIR="$pkgdir" install -C $_dir',
        s, count=1,
    )

elif repo == "wayland":
    s = re.sub(r'pkgname=\([^)]*\)', 'pkgname=(wayland)', s, count=1)
    s = re.sub(r"makedepends=\([^)]*\)", "makedepends=('meson')", s, count=1)
    s = s.replace('arch-meson $pkgbase-$pkgver build', 'arch-meson $pkgbase-$pkgver build -D documentation=false -D tests=false')
    s = s.replace('  mkdir -p docs/share\n  mv "$pkgdir"/usr/share/{doc,man} docs/share\n', '')

elif repo == "libxkbcommon":
    s = s.replace('-D enable-docs=true', '-D enable-docs=false')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(' + ' '.join(inst) + ')', s, count=1)
    s = re.sub(r'^\s*_pick doc .*\n', '', s, flags=re.M)
    for drop in ('doxygen', 'graphviz'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "dbus-broker":
    # Kernel has CONFIG_AUDIT=n -> disable audit & docs
    s = s.replace('-D audit=true', '-D audit=false')
    s = s.replace('-D docs=true', '-D docs=false')
    s = s.replace('-D system-console-users=gdm,sddm,lightdm,lxdm', '-D system-console-users=gdm')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(' + ' '.join(inst) + ')', s, count=1)
    for drop in ('python-docutils', 'audit', 'libaudit.so'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "gjs":
    s = re.sub(
        r'source=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
        'source=("https://download.gnome.org/sources/gjs/${pkgver%.*}/gjs-$pkgver.tar.xz")\nb2sums=("SKIP")',
        s, count=1,
    )
    s = re.sub(r'prepare\(\) \{[\s\S]*?\n\}', 'prepare() {\n  cd "gjs-$pkgver"\n}', s, count=1)
    s = s.replace('-D installed_tests=false', '-D installed_tests=false\n    -D profiler=disabled\n    -D skip_dbus_tests=true\n    -D skip_gtk_tests=true')
    pgo_gjs = r"""  _pgo="/tmp/ux581-pgo-gjs"; rm -rf "$_pgo" build && mkdir -p "$_pgo"
  _oc="$CFLAGS"; _ox="$CXXFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" CXXFLAGS="$_ox -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  arch-meson "gjs-$pkgver" build "${meson_options[@]}"
  meson compile -C build
  env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build" ./build/gjs-console __UX581_GFX_BENCH__ all 120 >/dev/null
  env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build" ./build/gjs-console -c 'const GLib=imports.gi.GLib; const Gio=imports.gi.Gio; let m=new Map(); for(let i=0;i<25000;i++){const s=GLib.markup_escape_text("ux581_"+i,-1); m.set(i, JSON.parse(JSON.stringify({i,s})));} print("gjs-pgo:"+m.size);' >/dev/null
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "gjs PGO gcda files: $_gcda"
  test "$_gcda" -ge 5
  rm -rf build
  export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" CXXFLAGS="$_ox -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  arch-meson "gjs-$pkgver" build "${meson_options[@]}"
  meson compile -C build
  rm -rf "$_pgo" """
    s = sub1(
        s,
        r'  arch-meson gjs build "\$\{meson_options\[@\]\}"\n  meson compile -C build',
        lambda _: pgo_gjs,
        'gjs PGO build',
    )
    for drop in ('git',):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "gtk4":
    # Official GNOME tarball + strip broadway HTML5 backend, docs, man-pages, demos, sysprof + 2-pass GCC PGO
    s = re.sub(
        r'"git\+https://gitlab\.gnome\.org/GNOME/gtk\.git#tag=\$pkgver"',
        '"https://download.gnome.org/sources/gtk/${pkgver%.*}/gtk-$pkgver.tar.xz"',
        s, count=1,
    )
    s = re.sub(r"b2sums=\('[^']*'", "b2sums=('SKIP'", s, count=1)
    s = s.replace('cd gtk\n', 'cd "gtk-$pkgver"\n')
    s = s.replace('-D broadway-backend=true', '-D broadway-backend=false\n    -D build-demos=false\n    -D build-examples=false\n    -D build-tests=false\n    -D build-testsuite=false')
    s = s.replace('-D documentation=true', '-D documentation=false')
    s = s.replace('-D man-pages=true', '-D man-pages=false')
    s = s.replace('-D sysprof=enabled', '-D sysprof=disabled')
    pgo_gtk4 = r"""  _pgo="/tmp/ux581-pgo-gtk4"; rm -rf "$_pgo" build && mkdir -p "$_pgo"
  _oc="$CFLAGS"; _ox="$CXXFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" CXXFLAGS="$_ox -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  arch-meson "gtk-$pkgver" build "${meson_options[@]}"
  meson compile -C build
  env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build/gtk" ./build/tools/gtk4-rendernode-tool info __UX581_GTK4_NODE__ >/dev/null
  _gtk_wrap=()
  if [[ -z "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]] && command -v gamescope >/dev/null 2>&1; then
    _gtk_wrap=(gamescope --backend headless -W 1280 -H 720 --)
  fi
  env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build/gtk" GSK_RENDERER=gl "${_gtk_wrap[@]}" ./build/tools/gtk4-rendernode-tool benchmark --renderer=gl --runs=25 __UX581_GTK4_NODE__ >/dev/null 2>&1 || true
  env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build/gtk" GSK_RENDERER=cairo "${_gtk_wrap[@]}" ./build/tools/gtk4-rendernode-tool benchmark --renderer=cairo --runs=25 __UX581_GTK4_NODE__ >/dev/null 2>&1 || true
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "gtk4 PGO gcda files: $_gcda"
  rm -rf build
  if [[ "$_gcda" -ge 20 ]]; then
    export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" CXXFLAGS="$_ox -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  else
    echo "WARN: gtk4 headless PGO collected only $_gcda .gcda (<20); falling back to clean native -O3"
    export CFLAGS="$_oc" CXXFLAGS="$_ox" LDFLAGS="$_ol"
  fi
  arch-meson "gtk-$pkgver" build "${meson_options[@]}"
  meson compile -C build
  rm -rf "$_pgo" """
    s = sub1(
        s,
        r'  arch-meson gtk build "\$\{meson_options\[@\]\}"\n  meson compile -C build',
        lambda _: pgo_gtk4,
        'gtk4 PGO build',
    )
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(' + ' '.join(inst) + ')', s, count=1)
    for dead in ('demo', 'docs'):
        s = re.sub(rf'^\s*_pick {dead} .*\n', '', s, flags=re.M)
    s = re.sub(r'^\s*_pick guic usr/share/man/.*\n', '', s, flags=re.M)
    s = re.sub(r'^\s*ln -sr "\$pkgdir"/usr/share/man/.*\n', '', s, flags=re.M)
    for drop in ('docbook-xsl', 'gi-docgen', 'python-docutils', 'git'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "sqlite":
    # Build sqlite library & CLI tools only (skip sqlite-doc zip & tclsh analyzer)
    s = re.sub(r"pkgname=\([^)]*\)", "pkgname=('sqlite')", s, count=1)
    s = re.sub(r"^\s*https://www\.sqlite\.org/20\d{2}/sqlite-doc-.*\n", '', s, flags=re.M)
    s = skip_sums(s, 'sha256sums')
    s = s.replace('showstat4 showwal sqldiff sqlite3_analyzer \\\n       sqlite3_expert sqlite3_rsync sqltclsh',
                  'showstat4 showwal sqldiff \\\n       sqlite3_expert sqlite3_rsync')
    s = re.sub(r'  # split out tcl extension[\s\S]*?mv "\$pkgdir"/usr/lib/tcl8\.6/sqlite\* "\$srcdir"/tcl\n',
               '  rm -rf "$pkgdir"/usr/lib/tcl*\n', s, count=1)
    # 2-pass GCC PGO for BOTH libsqlite3.so (via python3) and sqlite3 CLI (profile in RAM /tmp)
    pgo_sq = r"""  _pgo="/tmp/ux581-pgo-sqlite"
  rm -rf "$_pgo" && mkdir -p "$_pgo"
  cat > "$_pgo/train.sql" <<'SQL'
CREATE TABLE t(id INTEGER PRIMARY KEY, k INT, grp TEXT, val REAL, payload TEXT);
WITH RECURSIVE c(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM c WHERE x<150000)
  INSERT INTO t(k,grp,val,payload) SELECT x%2000, 'g'||(x%50), x*1.25, printf('row_%06d_%s', x, hex(randomblob(16))) FROM c;
CREATE INDEX idx_k ON t(k);
CREATE INDEX idx_grp ON t(grp, val);
SELECT grp, COUNT(*), SUM(val), AVG(k) FROM t GROUP BY grp ORDER BY 3 DESC;
SELECT t1.id, t2.val FROM t t1 JOIN t t2 ON t1.k = t2.k WHERE t1.id < 3000 LIMIT 4000;
UPDATE t SET val = val + 1.0 WHERE k < 300;
DELETE FROM t WHERE id % 7 = 0;
CREATE VIRTUAL TABLE ft USING fts5(body);
INSERT INTO ft(body) SELECT payload FROM t LIMIT 20000;
SELECT COUNT(*) FROM ft WHERE ft MATCH 'row_00*';
SELECT json_extract(json_object('a', id, 'b', grp), '$.a') FROM t LIMIT 5000;
VACUUM;
SQL
  _oc="$CFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  ./configure --prefix=/usr --disable-static --enable-session --enable-fts3 --fts4 --fts5 --rtree --soname=legacy
  sed -i -e 's/$(LDFLAGS.libsqlite3)/ -Wl,-O1,--as-needed &/g' main.mk
  make libsqlite3.so sqlite3
  env -u LD_PRELOAD ./sqlite3 :memory: < "$_pgo/train.sql" >/dev/null
  env LD_PRELOAD="$PWD/libsqlite3.so" python3 -c "import sqlite3; sqlite3.connect(':memory:').executescript(open('$_pgo/train.sql').read())"
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "sqlite PGO gcda files: $_gcda"
  test "$(find "$_pgo" -name '*sqlite3.gcda' | wc -l)" -ge 2
  make clean
  export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  ./configure --prefix=/usr --disable-static --enable-session --enable-fts3 --fts4 --fts5 --rtree --soname=legacy
  sed -i -e 's/$(LDFLAGS.libsqlite3)/ -Wl,-O1,--as-needed &/g' main.mk
  make
  rm -rf "$_pgo" """
    s = sub1(s, r'  \./configure --prefix=/usr[\s\S]*?\n  make\n', lambda _: pgo_sq + '\n', 'sqlite PGO build')

elif repo == "zstd":
    s = s.replace('-DZSTD_BUILD_CONTRIB=ON', '-DZSTD_BUILD_CONTRIB=OFF')
    s = s.replace('-DZSTD_BUILD_TESTS=ON', '-DZSTD_BUILD_TESTS=OFF')
    for drop in ('gtest',):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)
    # 2-pass GCC PGO in dedicated 'build-ux581' dir (never touches source build/cmake, 100% .gcda path match)
    pgo_zs = r"""  _pgo="/tmp/ux581-pgo-zstd"
  rm -rf "$_pgo" build-ux581 && mkdir -p "$_pgo"
  cmake -S build/cmake -B build-ux581 -G Ninja \
    -DCMAKE_BUILD_TYPE=None -DCMAKE_INSTALL_PREFIX=/usr \
    -DBUILD_SHARED_LIBS=ON -DZSTD_ZLIB_SUPPORT=ON -DZSTD_LZMA_SUPPORT=ON -DZSTD_LZ4_SUPPORT=ON \
    -DZSTD_BUILD_CONTRIB=OFF -DZSTD_BUILD_STATIC=OFF -DZSTD_BUILD_SHARED=ON \
    -DZSTD_BUILD_TESTS=OFF -DZSTD_PROGRAMS_LINK_SHARED=ON \
    -DCMAKE_C_FLAGS="$CFLAGS -fprofile-generate=$_pgo" \
    -DCMAKE_CXX_FLAGS="$CXXFLAGS -fprofile-generate=$_pgo" \
    -DCMAKE_EXE_LINKER_FLAGS="$LDFLAGS -fprofile-generate=$_pgo" \
    -DCMAKE_SHARED_LINKER_FLAGS="$LDFLAGS -fprofile-generate=$_pgo"
  cmake --build build-ux581
  cat lib/compress/*.c lib/decompress/*.c build-ux581/lib/libzstd.so > "$_pgo/corpus.bin"
  for lvl in 1 3 6 9 15; do
    env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build-ux581/lib" ./build-ux581/programs/zstd -q -f -T1 -"$lvl" "$_pgo/corpus.bin" -o "$_pgo/c.zst"
    env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build-ux581/lib" ./build-ux581/programs/zstd -q -f -T0 -"$lvl" "$_pgo/corpus.bin" -o "$_pgo/c.zst"
    env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/build-ux581/lib" ./build-ux581/programs/zstd -q -dc "$_pgo/c.zst" > /dev/null
  done
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "zstd PGO gcda files: $_gcda"
  test "$_gcda" -ge 15
  rm -rf build-ux581 "$_pgo/corpus.bin" "$_pgo/c.zst"
  cmake -S build/cmake -B build-ux581 -G Ninja \
    -DCMAKE_BUILD_TYPE=None -DCMAKE_INSTALL_PREFIX=/usr \
    -DBUILD_SHARED_LIBS=ON -DZSTD_ZLIB_SUPPORT=ON -DZSTD_LZMA_SUPPORT=ON -DZSTD_LZ4_SUPPORT=ON \
    -DZSTD_BUILD_CONTRIB=OFF -DZSTD_BUILD_STATIC=OFF -DZSTD_BUILD_SHARED=ON \
    -DZSTD_BUILD_TESTS=OFF -DZSTD_PROGRAMS_LINK_SHARED=ON \
    -DCMAKE_C_FLAGS="$CFLAGS -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" \
    -DCMAKE_CXX_FLAGS="$CXXFLAGS -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" \
    -DCMAKE_EXE_LINKER_FLAGS="$LDFLAGS -fprofile-use=$_pgo" \
    -DCMAKE_SHARED_LINKER_FLAGS="$LDFLAGS -fprofile-use=$_pgo"
  cmake --build build-ux581
  rm -rf "$_pgo" """
    s = sub1(s, r'  cmake -S build/cmake -B build[\s\S]*?cmake --build build', lambda _: pgo_zs, 'zstd PGO build')
    s = s.replace('cmake --install build', 'cmake --install build-ux581', 1)

elif repo == "lz4":
    s = s.replace('-Dcontrib=true -Dexamples=true', '-Dcontrib=false -Dexamples=false')

elif repo == "zlib-ng":
    s = s.replace('-DBUILD_SHARED_LIBS=ON', '-DBUILD_SHARED_LIBS=ON\n    -DWITH_NATIVE_INSTRUCTIONS=ON')
    pgo_zn = r"""  echo "Building zlib-ng-compat (2-pass PGO)"
  _pgo="/tmp/ux581-pgo-zlib-ng"; rm -rf "$_pgo" build-compat && mkdir -p "$_pgo"
  _oc="$CFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  cmake -B build-compat "${_options[@]}" -DZLIB_COMPAT=ON
  cmake --build build-compat
  _so="$(find build-compat -maxdepth 2 -name 'libz.so.*' -type f | awk 'NR==1')"
  env LD_PRELOAD="$_so" python3 -c "import zlib; d=open('/usr/lib/libgtk-4.so.1','rb').read()*2; [zlib.decompress(zlib.compress(d,l)) for l in (1,3,6,9)]; zlib.crc32(d); zlib.adler32(d)"
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "zlib-ng PGO gcda: $_gcda"
  test "$_gcda" -ge 10
  rm -rf build-compat
  export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  cmake -B build-compat "${_options[@]}" -DZLIB_COMPAT=ON
  cmake --build build-compat
  rm -rf "$_pgo" """
    s = sub1(s, r'  echo "Building zlib-ng-compat"[\s\S]*?cmake --build build-compat', lambda _: pgo_zn, 'zlib-ng PGO build')

elif repo == "pcre2":
    pgo_pc = r"""  _pgo="/tmp/ux581-pgo-pcre2"; rm -rf "$_pgo" && mkdir -p "$_pgo"
  _oc="$CFLAGS"; _ox="$CXXFLAGS"; _ol="$LDFLAGS"
  ./configure "${configure_options[@]}"
  make CFLAGS="$_oc -fprofile-generate=$_pgo" CXXFLAGS="$_ox -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  _so="$(find .libs -maxdepth 1 -name 'libpcre2-8.so.[0-9]*' -type f | awk 'NR==1')"
  env LD_PRELOAD="$PWD/$_so" rg -P -c '(?:function|struct|impl|async|pub\s+fn|let\s+mut)\s+[A-Za-z_][A-Za-z0-9_]{2,}' "$HOME/src/ux581-rs/crates" >/dev/null || true
  env -u LD_PRELOAD LD_LIBRARY_PATH="$PWD/.libs" ./pcre2grep -r '(?:[A-Za-z_][A-Za-z0-9_]+)\s*\([^)]*\)' src/ >/dev/null || true
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "pcre2 PGO gcda: $_gcda"
  test "$_gcda" -ge 5
  make clean
  make CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" CXXFLAGS="$_ox -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  rm -rf "$_pgo" """
    s = sub1(s, r'  \./configure "\$\{configure_options\[@\]\}"\n  make', lambda _: pgo_pc, 'pcre2 PGO build')

elif repo == "pixman":
    pgo_px = r"""  _pgo="/tmp/ux581-pgo-pixman"; rm -rf "$_pgo" build && mkdir -p "$_pgo"
  _oc="$CFLAGS"; _ox="$CXXFLAGS"; _ol="$LDFLAGS"
  export CFLAGS="$_oc -fprofile-generate=$_pgo" CXXFLAGS="$_ox -fprofile-generate=$_pgo" LDFLAGS="$_ol -fprofile-generate=$_pgo"
  arch-meson $pkgname-$pkgver build "${_mesonopts[@]}"
  ninja -C build
  _so="$(find build/pixman -maxdepth 1 -name 'libpixman-1.so.[0-9]*' -type f | awk 'NR==1')"
  env LD_PRELOAD="$_so" gjs __UX581_GFX_BENCH__ all 80 >/dev/null
  _gcda="$(find "$_pgo" -name '*.gcda' | wc -l)"
  echo "pixman PGO gcda: $_gcda"
  test "$_gcda" -ge 8
  rm -rf build
  export CFLAGS="$_oc -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" CXXFLAGS="$_ox -fprofile-use=$_pgo -fprofile-correction -Wno-missing-profile" LDFLAGS="$_ol -fprofile-use=$_pgo"
  arch-meson $pkgname-$pkgver build "${_mesonopts[@]}"
  ninja -C build
  rm -rf "$_pgo" """
    s = sub1(s, r'  arch-meson \$pkgname-\$pkgver build "\$\{_mesonopts\[@\]\}"\n  ninja -C build', lambda _: pgo_px, 'pixman PGO build')

elif repo == "dav1d":
    # Pure native libdav1d + CLI without doxygen/graphviz docs or dav1d-test-data repo
    s = re.sub(r"pkgname=\([^)]*\)", "pkgname=('dav1d')", s, count=1)
    s = re.sub(r"makedepends=\([^)]*\)", "makedepends=('glibc' 'meson' 'nasm' 'ninja')", s, count=1)
    s = re.sub(
        r'source=\([\s\S]*?\)\nsha512sums=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
        'source=("https://downloads.videolan.org/pub/videolan/${pkgbase}/${pkgver}/${pkgbase}-${pkgver}.tar.xz")\nsha512sums=("SKIP")\nb2sums=("SKIP")',
        s, count=1,
    )
    s = re.sub(r'prepare\(\) \{[\s\S]*?\n\}', 'prepare() {\n  :\n}', s, count=1)
    s = s.replace("-Dtestdata_tests='true'", "-Dtestdata_tests='false'")
    s = s.replace("-Denable_docs='true'", "-Denable_docs='false'")
    s = s.replace('ninja -C build all doc/html', 'ninja -C build all')

elif repo == "libepoxy":
    # Pure native libepoxy without doxygen/graphviz docs
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(libepoxy)', s, count=1)
    s = s.replace('-D docs=true', '-D docs=false')
    s = re.sub(r'\s*mkdir -p doc/usr/share\n\s*mv \{"\$pkgdir",doc\}/usr/share/doc\n', '\n', s)
    for drop in ('doxygen', 'graphviz'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "libx11":
    # GCC 16 -O3 -flto triggers false -Werror=array-bounds in imDefLkup.c via XORG_CWARNFLAGS
    s = s.replace('--disable-xf86bigfont', '--disable-xf86bigfont \\\n    --disable-selective-werror')

elif repo == "opus":
    # Pure opus without doxygen docs
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(opus)', s, count=1)
    s = s.replace('-D asm=disabled', '-D asm=disabled\n    -D docs=disabled')
    s = re.sub(r'\s*mkdir -p doc/usr/share\n\s*mv \{"\$pkgdir",doc\}/usr/share/doc\n', '\n', s)
    for drop in ('doxygen',):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "gdk-pixbuf2":
    # Official GNOME tarball without gi-docgen/man/docs (keeps gobject-introspection for GJS/GNOME Shell)
    s = re.sub(
        r'"git\+https://gitlab\.gnome\.org/GNOME/gdk-pixbuf\.git#tag=\$pkgver"',
        '"https://download.gnome.org/sources/gdk-pixbuf/${pkgver%.*}/gdk-pixbuf-$pkgver.tar.xz"',
        s, count=1,
    )
    s = re.sub(r"b2sums=\('[^']*'", "b2sums=('SKIP'", s, count=1)
    s = s.replace('cd gdk-pixbuf', 'cd "gdk-pixbuf-$pkgver"')
    s = s.replace('arch-meson gdk-pixbuf build', 'arch-meson "gdk-pixbuf-$pkgver" build')
    s = s.replace('-D documentation=true', '-D documentation=false')
    s = s.replace('-D gtk_doc=true', '-D gtk_doc=false')
    s = s.replace('-D man=true', '-D man=false')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(gdk-pixbuf2)', s, count=1)
    s = re.sub(r'\s*mkdir -p doc/usr/share\n\s*mv \{"\$pkgdir",doc\}/usr/share/doc\n', '\n', s)
    for drop in ('gi-docgen', 'python-docutils', 'git'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo == "libadwaita":
    # Official GNOME tarball without gi-docgen/demos/docs (keeps introspection+sassc+vala)
    s = re.sub(
        r'source=\([\s\S]*?\)\nb2sums=\([\s\S]*?\)',
        'source=("https://download.gnome.org/sources/libadwaita/${pkgver%.*}/libadwaita-$pkgver.tar.xz")\nb2sums=("SKIP")',
        s, count=1,
    )
    s = s.replace('cd $pkgname', 'cd "libadwaita-$pkgver"')
    s = s.replace('arch-meson $pkgname build', 'arch-meson "libadwaita-$pkgver" build')
    s = s.replace('-D documentation=true', '-D documentation=false\n    -D examples=false\n    -D tests=false')
    s = re.sub(r'pkgname=\([\s\S]*?\)', 'pkgname=(libadwaita)', s, count=1)
    for dead in ('demo', 'docs'):
        s = re.sub(rf'^\s*_pick {dead} .*\n', '', s, flags=re.M)
    for drop in ('gi-docgen', 'git'):
        s = re.sub(rf'^\s*{drop}\s*\n', '', s, flags=re.M)

elif repo in ("mangohud", "lib32-mangohud"):
    # Inject bespoke UX581GV capsule patch (i915 RC6/RAPL/sys_mem + 6-col 4K layout)
    s, n1 = re.subn(r'^(source=\([^\n)]+)\)', r"\1 'ux581-capsule.patch')", s, count=1, flags=re.M)
    s, n2 = re.subn(r'^(b2sums=\([^\n)]+)\)', r"\1 'SKIP')", s, count=1, flags=re.M)
    s, n3 = re.subn(
        r'(cd "\$_pkgname-v\$pkgver"\n)',
        r'\1    patch -Np1 -i "$srcdir/ux581-capsule.patch"\n',
        s, count=1,
    )
    assert n1 == 1 and n2 == 1 and n3 == 1, f"{repo}: failed to inject ux581-capsule.patch ({n1},{n2},{n3})"

elif repo in ("ripgrep", "jaq", "sudo-rs", "paru"):
    # Nightly Rust + -Z build-std + Fat LTO + cgu=12 + ld.lld + 100%-matched 2-pass PGO (online + offline ready)
    rust_pgo_helper = r'''  _sys="$(rustc +nightly --print sysroot)"
  _profdata="$_sys/lib/rustlib/x86_64-unknown-linux-gnu/bin/llvm-profdata"
  _rlib="$(ls -1 "$_sys/lib/rustlib/x86_64-unknown-linux-gnu/lib"/libprofiler_builtins-*.rlib | awk 'NR==1')"
  _rlib_stem="$(basename "$_rlib" .rlib)"
  _profrt="/tmp/ux581-rs-prof-rt-${_rlib_stem}.a"
  if [[ ! -s "$_profrt" ]]; then
    _pw="/tmp/ux581-profrt-$$"; rm -rf "$_pw" && mkdir -p "$_pw"
    (cd "$_pw" && ar x "$_rlib" && rm -f *.rmeta *.rcgu.o && ar rcs "$_pw/libprof.a" *.o && mv -f "$_pw/libprof.a" "$_profrt")
    rm -rf "$_pw"
  fi
  _pgo="/tmp/ux581-pgo-__REPO__"
  rm -rf "$_pgo" && mkdir -p "$_pgo"
  trap 'rm -rf "$_pgo"; trap - RETURN' RETURN
  export CFLAGS="${CFLAGS:-} -fno-lto"
  export CXXFLAGS="${CXXFLAGS:-} -fno-lto"
  export CARGO_PROFILE_RELEASE_OPT_LEVEL=3
  export CARGO_PROFILE_RELEASE_LTO=fat
  export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=12
  export CARGO_PROFILE_RELEASE_DEBUG=0
  export CARGO_PROFILE_RELEASE_STRIP=none
  export CARGO_PROFILE_RELEASE_PANIC=__PANIC_CFG__
  _cargo_net=(--locked)
  if [[ "${UX581_OFFLINE:-0}" == "1" ]]; then
    _cargo_net=(--offline --frozen)
  fi
  _base="-Z threads=12 __PANIC_FLAG__ -Z location-detail=none -Z no-profiler-runtime -C target-cpu=native -C link-arg=-fuse-ld=lld"
  echo "=== [__REPO__ 1/2] Nightly build-std PGO generate ==="
  RUSTFLAGS="$_base -C profile-generate=$_pgo -C link-arg=$_profrt" \
    cargo +nightly build "${_cargo_net[@]}" --release --target x86_64-unknown-linux-gnu -Z build-std=__BUILD_STD__ __EXTRA_CARGO__
  __TRAIN_CMD__
  _nraw="$(ls -1 "$_pgo"/*.profraw 2>/dev/null | wc -l)"
  echo "__REPO__ PGO profraw count: $_nraw"
  test "$_nraw" -ge 1
  "$_profdata" merge -o "$_pgo/merged.profdata" "$_pgo"/*.profraw
  rm -rf target/x86_64-unknown-linux-gnu/release
  echo "=== [__REPO__ 2/2] Nightly build-std PGO use + Fat LTO ==="
  RUSTFLAGS="$_base -C profile-use=$_pgo/merged.profdata" \
    cargo +nightly build "${_cargo_net[@]}" --release --target x86_64-unknown-linux-gnu -Z build-std=__BUILD_STD__ __EXTRA_CARGO__
  mkdir -p target/release
  __COPY_BINS__
  rm -rf "$_pgo"'''

    if repo == "ripgrep":
        s, n_pr = re.subn(r'prepare\(\) \{[\s\S]*?\n\}', 'prepare() {\n  cd "$pkgname-$pkgver"\n  if [[ "${UX581_OFFLINE:-0}" != "1" ]]; then cargo +nightly fetch --locked; fi\n}', s, count=1)
        assert n_pr == 1, "ripgrep: prepare() patch failed"
        body = (rust_pgo_helper
            .replace("__REPO__", "ripgrep")
            .replace("__PANIC_CFG__", "abort")
            .replace("__PANIC_FLAG__", "-Z unstable-options -C panic=immediate-abort")
            .replace("__BUILD_STD__", "std,panic_abort")
            .replace("__EXTRA_CARGO__", "--features pcre2")
            .replace("__TRAIN_CMD__", r'''_rg="target/x86_64-unknown-linux-gnu/release/rg"
  env -u LD_PRELOAD "$_rg" -c 'pub fn|struct |impl ' "$HOME/src/ux581-rs/crates" >/dev/null || true
  env -u LD_PRELOAD "$_rg" -i -c 'ux581|nvidia|gnome|wayland' "$HOME/Documents/Obsidian" >/dev/null || true
  env -u LD_PRELOAD "$_rg" -P -c '(?:function|struct|impl|async|pub\s+fn)\s+[A-Za-z_][A-Za-z0-9_]{2,}' "$HOME/src/ux581-rs/crates" >/dev/null || true
  env -u LD_PRELOAD "$_rg" --json 'define ' /usr/include/linux >/dev/null 2>&1 || true
  env -u LD_PRELOAD "$_rg" --files "$HOME/src/ux581-rs/crates" >/dev/null || true''')
            .replace("__COPY_BINS__", 'cp -f target/x86_64-unknown-linux-gnu/release/rg target/release/rg'))
        s, n_bd = re.subn(r'build\(\) \{[\s\S]*?\n\}', lambda _: 'build() {\n  cd "$pkgname-$pkgver"\n' + body + '\n}', s, count=1)
        assert n_bd == 1, "ripgrep: build() patch failed"

    elif repo == "jaq":
        s = s.replace('export CARGO_HOME="$srcdir"\n', '')
        s, n_pr = re.subn(r'prepare\(\) \{[\s\S]*?\n\}', 'prepare() {\n  cd "$_archive"\n  if [[ "${UX581_OFFLINE:-0}" != "1" ]]; then cargo +nightly fetch --locked; fi\n}', s, count=1)
        assert n_pr == 1, "jaq: prepare() patch failed"
        body = (rust_pgo_helper
            .replace("__REPO__", "jaq")
            .replace("__PANIC_CFG__", "abort")
            .replace("__PANIC_FLAG__", "-Z unstable-options -C panic=immediate-abort")
            .replace("__BUILD_STD__", "std,panic_abort")
            .replace("__EXTRA_CARGO__", "")
            .replace("__TRAIN_CMD__", r'''_jaq="target/x86_64-unknown-linux-gnu/release/jaq"
  python3 -c 'import json; print(json.dumps([{"id":i,"grp":"g"+str(i%32),"val":i*1.25,"tags":["ux581","pgo","k"+str(i%7)],"ok":(i%3==0)} for i in range(15000)]))' > "$_pgo/big.json"
  env -u LD_PRELOAD "$_jaq" '[.[] | select(.ok) | {id, grp, s: (.val * 2)}] | group_by(.grp) | map({g: .[0].grp, n: length, sum: (map(.s) | add)})' "$_pgo/big.json" >/dev/null
  env -u LD_PRELOAD "$_jaq" -r '.[] | "\(.grp):\(.id)=\(.val)"' "$_pgo/big.json" >/dev/null
  env -u LD_PRELOAD "$_jaq" -c '.. | strings?' "$_pgo/big.json" >/dev/null''')
            .replace("__COPY_BINS__", 'cp -f target/x86_64-unknown-linux-gnu/release/jaq target/release/jaq'))
        # Pass JAQ=... explicitly so docs/Makefile never runs `cargo run --release` (stable) over our nightly PGO binary!
        s, n_bd = re.subn(r'build\(\) \{[\s\S]*?\n\}', lambda _: 'build() {\n  cd "$_archive"\n' + body + '\n  make -C docs JAQ="$PWD/target/release/jaq" "$pkgname.1"\n}', s, count=1)
        assert n_bd == 1, "jaq: build() patch failed"

    elif repo == "sudo-rs":
        # sudo-rs uses catch_unwind (4 sites) for safe TTY/PAM teardown -> keep panic=unwind with build-std!
        s, n_src = re.subn(
            r'source=\([\s\S]*?\)\nsha256sums=\([\s\S]*?\)',
            'source=("$pkgname-$pkgver.tar.gz::https://github.com/trifectatechfoundation/sudo-rs/archive/refs/tags/v$pkgver.tar.gz")\nsha256sums=("SKIP")',
            s, count=1,
        )
        assert n_src == 1, "sudo-rs: source/sha256sums patch failed"
        s = s.replace('cd "$pkgname"', 'cd "$pkgname-$pkgver"')
        s, n_pr = re.subn(r'prepare\(\) \{[\s\S]*?\n\}', 'prepare() {\n  cd "$pkgname-$pkgver"\n  if [[ "${UX581_OFFLINE:-0}" != "1" ]]; then cargo +nightly fetch --locked; fi\n}', s, count=1)
        assert n_pr == 1, "sudo-rs: prepare() patch failed"
        body = (rust_pgo_helper
            .replace("__REPO__", "sudo-rs")
            .replace("__PANIC_CFG__", "unwind")
            .replace("__PANIC_FLAG__", "")
            .replace("__BUILD_STD__", "std,panic_unwind")
            .replace("__EXTRA_CARGO__", "--features apparmor")
            .replace("__TRAIN_CMD__", r'''_bd="target/x86_64-unknown-linux-gnu/release"
  cat > "$_pgo/test.sudoers" <<'EOF'
Defaults env_reset, secure_path="/usr/local/sbin:/usr/local/bin:/usr/bin"
root ALL=(ALL:ALL) ALL
%wheel ALL=(ALL:ALL) NOPASSWD: ALL
EOF
  for _i in 1 2 3 4 5; do
    env -u LD_PRELOAD "$_bd/sudo" --version >/dev/null
    env -u LD_PRELOAD "$_bd/sudo" --help >/dev/null
    env -u LD_PRELOAD "$_bd/su" --version >/dev/null
    env -u LD_PRELOAD "$_bd/su" --help >/dev/null
    env -u LD_PRELOAD "$_bd/visudo" --version >/dev/null
    env -u LD_PRELOAD "$_bd/visudo" --help >/dev/null
    env -u LD_PRELOAD "$_bd/visudo" -c -f "$_pgo/test.sudoers" >/dev/null
  done''')
            .replace("__COPY_BINS__", 'cp -f target/x86_64-unknown-linux-gnu/release/{sudo,su,visudo} target/release/'))
        s, n_bd = re.subn(r'build\(\) \{[\s\S]*?\n\}', lambda _: 'build() {\n  cd "$pkgname-$pkgver"\n' + body + '\n}', s, count=1)
        assert n_bd == 1, "sudo-rs: build() patch failed"

    elif repo == "paru":
        s, n_pr = re.subn(r'prepare\(\) \{[\s\S]*?\n\}', 'prepare() {\n  cd "$pkgname-$pkgver"\n  if [[ "${UX581_OFFLINE:-0}" != "1" ]]; then cargo +nightly fetch --locked; fi\n}', s, count=1)
        assert n_pr == 1, "paru: prepare() patch failed"
        body = (rust_pgo_helper
            .replace("__REPO__", "paru")
            .replace("__PANIC_CFG__", "abort")
            .replace("__PANIC_FLAG__", "-Z unstable-options -C panic=immediate-abort")
            .replace("__BUILD_STD__", "std,panic_abort")
            .replace("__EXTRA_CARGO__", '--features "${_features:-}" --target-dir target')
            .replace("__TRAIN_CMD__", r'''_p="target/x86_64-unknown-linux-gnu/release/paru"
  env -u LD_PRELOAD "$_p" --version >/dev/null
  env -u LD_PRELOAD "$_p" --help >/dev/null
  env -u LD_PRELOAD "$_p" -Qi >/dev/null 2>&1 || true
  env -u LD_PRELOAD "$_p" -Qs linux >/dev/null 2>&1 || true
  env -u LD_PRELOAD "$_p" -Qs rust >/dev/null 2>&1 || true
  env -u LD_PRELOAD "$_p" -Ql mesa >/dev/null 2>&1 || true
  env -u LD_PRELOAD "$_p" -Qm >/dev/null 2>&1 || true
  env -u LD_PRELOAD "$_p" -Qe >/dev/null 2>&1 || true''')
            .replace("__COPY_BINS__", 'cp -f target/x86_64-unknown-linux-gnu/release/paru target/release/paru'))
        s, n_bd = re.subn(
            r'build\s*\(\)\s*\{[\s\S]*?\n\}',
            lambda _: 'build() {\n  cd "$srcdir/$pkgname-$pkgver"\n  _features=""\n  if pacman -T pacman-git >/dev/null 2>&1; then _features+="git,"; fi\n' + body + '\n  ./scripts/mkmo locale/\n}',
            s, count=1,
        )
        assert n_bd == 1, "paru: build() patch failed"

s = s.replace('__UX581_GFX_BENCH__', gfx_bench)
s = s.replace('__UX581_MESA_BENCH__', mesa_bench)
s = s.replace('__UX581_GTK4_NODE__', gtk4_node)

# Emit static relocations strictly WITHOUT .relr.dyn (-z nopack-relative-relocs) and WITHOUT GCC .cold splitting
# ONLY for curated non-boot-critical BOLT targets (NEVER freetype2/wayland/pixman/glib2/harfbuzz/gtk4/gjs/dbus-broker/mesa!)
if repo in ("cairo", "mutter", "pipewire", "lsp-plugins", "gamescope", "pcre2", "zlib-ng", "sqlite", "zstd", "libdrm", "libinput", "xorg-xwayland", "graphene", "libpng", "libwebp", "lz4", "expat", "libjpeg-turbo", "brotli"):
    s = sub1(
        s,
        r'(^build\s*\(\)\s*\{\n)',
        r'\1  export CFLAGS="${CFLAGS:-} -fno-reorder-blocks-and-partition"\n  export CXXFLAGS="${CXXFLAGS:-} -fno-reorder-blocks-and-partition"\n  export LDFLAGS="${LDFLAGS:-} -fno-reorder-blocks-and-partition -Wl,--emit-relocs -Wl,-z,nopack-relative-relocs"\n',
        'BOLT flags injection',
        flags=re.M,
    )
    s += '\noptions+=(!strip)\n'

# Eliminate .rodata R_X86_64_PC32 switch jump tables for gamescope & Xwayland so llvm-bolt stays clean
if repo in ("gamescope", "xorg-xwayland"):
    s = sub1(
        s,
        r'(^build\s*\(\)\s*\{\n)',
        r'\1  export CFLAGS="${CFLAGS:-} -fno-jump-tables"\n  export CXXFLAGS="${CXXFLAGS:-} -fno-jump-tables"\n',
        'fno-jump-tables injection',
        flags=re.M,
    )

# Preload mimalloc strictly inside C/C++ build() (never over fakeroot/package, lib32-*, mesa, or rustc which links jemalloc!)
if not repo.startswith("lib32-") and repo not in ("ripgrep", "jaq", "sudo-rs", "paru", "mesa"):
    mimalloc_snippet = (
        f'  _ux581_pgo_dir="/tmp/ux581-pgo-{repo}"\n'
        '  if [[ -r /usr/lib/libmimalloc.so ]]; then\n'
        '    _ux581_prev_ld="${LD_PRELOAD-}"\n'
        '    export LD_PRELOAD="/usr/lib/libmimalloc.so${_ux581_prev_ld:+:$_ux581_prev_ld}"\n'
        "    trap 'rm -rf \"${_ux581_pgo_dir:-}\"; if [[ -n \"${_ux581_prev_ld:-}\" ]]; then export LD_PRELOAD=\"$_ux581_prev_ld\"; else unset LD_PRELOAD; fi; trap - RETURN' RETURN\n"
        '  else\n'
        "    trap 'rm -rf \"${_ux581_pgo_dir:-}\"; trap - RETURN' RETURN\n"
        '  fi\n'
    )
    s = sub1(
        s,
        r'(^build\s*\(\)\s*\{\n)',
        lambda m: m.group(1) + mimalloc_snippet,
        'mimalloc preload injection',
        flags=re.M,
    )

p.write_text(s)
PY

  retarget_git_sources "$repo" || return 1
  echo "[$repo] Building ${fullver} for installed subpackages: ${inst_pkgs[*]}"
  local pkgdest="/tmp/ux581-pkgdest"
  mkdir -p "$pkgdest"
  local mk_flags=(-srf)
  if [[ "$OFFLINE" == "1" ]]; then
    mk_flags=(-f)
  fi
  UX581_OFFLINE="$OFFLINE" PKGDEST="$pkgdest" ionice -c 2 -n 6 nice -n 10 makepkg "${mk_flags[@]}" --noconfirm --nocheck --skippgpcheck --cleanbuild --clean || return 1

  mapfile -t patched_names < <(bash -c 'source PKGBUILD; printf "%s\n" "${pkgname[@]}"')
  local expected_subs=()
  for sub in "${inst_pkgs[@]}"; do
    local pn
    for pn in "${patched_names[@]}"; do
      if [[ "$pn" == "$sub" ]]; then
        expected_subs+=("$sub")
        break
      fi
    done
  done
  local to_install=()
  local missing_subs=()
  for sub in "${expected_subs[@]}"; do
    local f
    f="$(ls -1 "$pkgdest/${sub}-${fullver}-"*.pkg.tar.zst 2>/dev/null | awk 'NR==1' || true)"
    if [[ -n "$f" ]]; then
      to_install+=("$f")
    else
      missing_subs+=("$sub")
    fi
  done
  if [[ ${#missing_subs[@]} -gt 0 ]]; then
    echo "[$repo] Missing built subpackages for ${fullver} in $pkgdest: ${missing_subs[*]}" >&2
    return 1
  fi
  if [[ ${#to_install[@]} -eq 0 ]]; then
    echo "[$repo] No matching .pkg.tar.zst found for ${fullver} in $pkgdest!" >&2
    return 1
  fi
  sudo pacman -U --noconfirm "${to_install[@]}" || return 1
  rm -f "$pkgdest/"*.pkg.tar.zst ./*.pkg.tar.zst
  git -C "$dir" checkout -- PKGBUILD
}

BUILT=()
FAILED=()
for p in "${PKGS[@]}"; do
  set +e
  ( set -euo pipefail; build_one "$p" )
  rc=$?
  set -e
  if (( rc == 0 )); then
    BUILT+=("$p")
  else
    echo "!!! [$p] FAILED — continuing with remaining packages" >&2
    FAILED+=("$p")
    git -C "$HOT_DIR/$p" checkout -- PKGBUILD 2>/dev/null || true
    rm -rf "$HOT_DIR/$p/src" "$HOT_DIR/$p/pkg" "$HOT_DIR/$p/"*.pkg.tar.zst "/tmp/ux581-pgo-$p" "/tmp/ux581-pkgdest/"*.pkg.tar.zst 2>/dev/null || true
  fi
done
echo "=== Hot native userspace rebuild summary ==="
echo "BUILT:  ${BUILT[*]:-none}"
echo "FAILED: ${FAILED[*]:-none}"
[[ ${#FAILED[@]} -eq 0 ]]
