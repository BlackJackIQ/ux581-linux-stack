# Where these files come from

This folder starts from the [Arch Linux `systemd` package](https://gitlab.archlinux.org/archlinux/packaging/packages/systemd), so it keeps the licenses used there.

- `0001-Use-Arch-Linux-device-access-groups.patch` is a patch to systemd, LGPL-2.1-or-later. It is unchanged.
- `arch.conf`, `loader.conf` and `systemd-user.pam` are Arch packaging files, 0BSD. They are unchanged.
- `PKGBUILD`, `systemd-hook` and `systemd.install` are Arch packaging files, 0BSD, with my changes.
