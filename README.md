# ux581-linux-stack

The kernel, `systemd` and everyday packages of one laptop, an ASUS ZenBook Pro Duo UX581GV, rebuilt for its exact hardware. Here are the scripts, patches and settings that build them on Arch Linux. Start here if you want to see how far a single laptop can be tuned.

## Before you run anything

Nothing here checks the laptop model. The kernel script installs its own package and writes a boot entry without asking, and a kernel trimmed for this laptop will most likely not start on another one. Two of the settings files also act on other hardware: `80-ux581-hw.rules` raises the processor power limits to 75 and 95 W, and `80-nvidia-pm.rules` switches off the USB-C controller of any NVIDIA card. Read a file first, take the part you need, change the numbers, and keep a stock kernel in the boot menu.

## What is inside

**`kernel/`** builds Linux 7.4 from the CachyOS sources with only the drivers this laptop uses, 1246 options built in and 157 as modules. Clang then arranges the code by a profile that was recorded on the laptop itself under a scripted load: disk, scheduler, network, video, sound. After every build the script compares 828 settings with the ones it asked for. It also carries a small fix for two touchscreens that reported a stylus battery at 0 % although there is no stylus.

**`systemd/`** builds `systemd` 262 without the parts a laptop does not need, such as containers, servers and hibernation. The package shrinks from 2010 files to 838 and from 41 MB to 28 MB. Together with the kernel above, the time from the kernel to the desktop target fell from 523 to 320 ms.

**`userspace/`** rebuilds 69 packages for this processor, among them Mesa, GTK, font and compression libraries. Fourteen of them run a short benchmark first and are then compiled again with what was learned from it.

**`mangohud/`** is a MangoHud patch for laptops with two graphics chips. Stock MangoHud numbers the chips in the order the kernel found them, so the Intel and NVIDIA rows can swap after a reboot. The patch sorts them, and the two configs next to it show a compact panel.

**`etc-configs/`** holds the system settings: udev rules, sysctl, NVIDIA options, units and pacman hooks.

Version history is in [CHANGELOG.md](CHANGELOG.md).

## Related

- [ux581-ec-rs](https://github.com/BlackJackIQ/ux581-ec-rs), the kernel module for the second fan
- [ux581-efi](https://github.com/BlackJackIQ/ux581-efi), the bootloader
- [ux581-gnome-shell-51](https://github.com/BlackJackIQ/ux581-gnome-shell-51), the desktop extensions
- [hp250-linux-stack](https://github.com/BlackJackIQ/hp250-linux-stack), the same work for a budget laptop

## License

My own files are under [MIT](LICENSE). `systemd/` starts from the Arch Linux package and keeps its licenses, listed in [systemd/README.md](systemd/README.md). The MangoHud patch changes MangoHud code, which is MIT too. The kernel script edits the CachyOS `PKGBUILD` (GPL-3.0) after downloading it, the file itself is not stored here.

Written together with Claude and tested on the laptop itself.
