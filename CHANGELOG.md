# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.0] - 2026-12-30

### Added

- Optional SSH access in ZFSBootMenu, to unlock the pool remotely (disabled by default). The port and the authorized keys are asked, password logins are not possible, and the host keys are separate from those of Debian. The network settings of the installed system are reused.
- `zbm-ssh-update` command on the installed system, to rebuild, check and install the ZFSBootMenu image with SSH.

## [1.0.0] - 2026-12-30

First release.

### Added

- Installation of Debian 13 (trixie) with root on ZFS and ZFSBootMenu, from a Debian 13 live system, through `curl | sh` or `wget | sh`.
- POSIX `sh` script, tested for syntax with `dash` and `shellcheck`. The whole script is wrapped in functions, so an interrupted download runs nothing.
- All questions asked before any destructive action, read from `/dev/tty`, followed by a summary and a `YES` confirmation.
- Pool layouts: `single` (1 disk) or `mirror` (2 disks), with a warning when the mirror disks differ in size.
- Optional native ZFS encryption (aes-256-gcm, passphrase). The key file is embedded in the initramfs, and `org.zfsbootmenu:keysource` is set so the passphrase is asked only once.
- Host ID prompt with validation (8 hex digits, non-zero). The default is a random value.
- Prompts for the hostname, locale, time zone, keyboard layout and variant, root password and an optional sudo user.
- Optional OpenSSH server (installed by default), with the host key fingerprints shown at the end.
- Pool `zroot` with `ashift=12`, `compression=zstd`, `acltype=posixacl`, `xattr=sa`, `relatime=on`, `autotrim=on` and `compatibility=openzfs-2.2-linux`. Datasets: `zroot/ROOT/debian` (`/`) and `zroot/home`.
- APT sources in deb822 format, on the live system and on the installed system.
- ZFSBootMenu EFI image, with a backup copy, installed on the ESP of every disk, plus UEFI boot entries created with `efibootmgr` and a copy at the default UEFI path (`EFI/BOOT/BOOTX64.EFI`), used when the firmware loses these entries. In a mirror, both ESPs are mounted with `nofail`.
- Network prompt for the installed system: DHCP on wired interfaces, or a static IPv4 configuration (interface, address, gateway, DNS) with defaults taken from the live system. Uses systemd-networkd and systemd-resolved.
- Secure Boot detection: the script stops and offers to reboot into the UEFI firmware settings.
- Check that the encryption key is present in every initramfs.
- `zpool status`, ZFSBootMenu properties and the `@install` snapshots are shown during the installation.
- Recursive `zroot@install` snapshot at the end of the installation.
