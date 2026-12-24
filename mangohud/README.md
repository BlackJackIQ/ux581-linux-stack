# MangoHud Optimus Capsule (`ux581-capsule.patch`)

Deterministic dual-GPU ordering patch and 5-row capsule configs for **MangoHud 0.8.4** on hybrid **Intel iGPU + NVIDIA dGPU** laptops (tested on ASUS ZenBook Pro Duo UX581GV: UHD 630 + RTX 2060 Mobile).

## Root Cause & Fix

On Linux Optimus systems, DRM/PCI probe order between `i915`/`xe` and `nvidia` is not guaranteed across boots or kernels. In stock MangoHud, `gpu_list` indexes whatever order devices were discovered, intermittently swapping `GPU` and `iGPU` telemetry rows.

`ux581-capsule.patch` adds:
- Deterministic `std::stable_sort` in `src/gpu.cpp` placing `i915`/`xe` at index `0` and discrete GPUs at index `1` (tie-broken by `pci_dev`).
- `i915` RC6 residency load, `intel-rapl` uncore power, and `drm_fdinfo` system-memory readout (`src/gpu_fdinfo.cpp`).
- Compact 5-row capsule layout styling matching the bundled `MangoHud.conf` and `mangoapp.conf`.

## Configs

Both `MangoHud.conf` and `mangoapp.conf` share identical ordering (`gpu_list=0,1`, `gpu_text=iGPU,GPU`: the integrated GPU is the first row), `Shift_L+F4` hot-reload, and process blacklists for embedded WebView/Python launchers.

Replace `font_file=/home/ux581/.config/MangoHud/UbuntuMono-B.ttf` with your own monospace font path if deploying on another host.
