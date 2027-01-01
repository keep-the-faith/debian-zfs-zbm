# Debian 13 on ZFS with ZFSBootMenu

Version 1.1.0. See the [changelog](CHANGELOG.md).

`install-zfs-zbm.sh` installs Debian 13 (trixie) with its root filesystem on ZFS, booted by [ZFSBootMenu](https://docs.zfsbootmenu.org/).
You run it from a Debian live system with a single `curl | sh` command.

It is based on the official [ZFSBootMenu Debian UEFI guide](https://docs.zfsbootmenu.org/en/latest/guides/debian/uefi.html).

> **Warning:** the selected disk(s) are **completely wiped**.

## Requirements

- A **Debian 13 live ISO**, preferably the latest point release. Download it from
  <https://cdimage.debian.org/debian-cd/current-live/amd64/iso-hybrid/>.
  Any flavour works (standard, GNOME, KDE…).
- The live system must be **booted in UEFI mode**. Legacy BIOS is not supported.
- An **x86_64** machine. The ZFSBootMenu EFI image is x86_64 only.
- **Secure Boot disabled** in the UEFI firmware settings. If Secure Boot is enabled, the script offers to reboot straight into the UEFI settings (`systemctl reboot --firmware-setup`), then stops. Secure Boot must be off for two reasons:
  - the ZFS module built by DKMS on the live system is signed with a key that is not enrolled, so the kernel refuses to load it;
  - the ZFSBootMenu image is unsigned.
- **Internet access** from the live system. Without DHCP, see [Static network configuration](#static-network-configuration-no-dhcp).
- One disk, or two disks for a mirror.

## Usage

Boot the live ISO, open a terminal, then run:

```sh
wget -qO- https://raw.githubusercontent.com/keep-the-faith/debian-zfs-zbm/main/install-zfs-zbm.sh | sudo sh
```

or, if `curl` is available on the live system:

```sh
curl -fsSL https://raw.githubusercontent.com/keep-the-faith/debian-zfs-zbm/main/install-zfs-zbm.sh | sudo sh
```

You can also download the script first and run it locally:

```sh
wget https://raw.githubusercontent.com/keep-the-faith/debian-zfs-zbm/main/install-zfs-zbm.sh
chmod +x install-zfs-zbm.sh
sudo ./install-zfs-zbm.sh
```

or clone the repository (`git` may need to be installed first on the live system):

```sh
git clone https://github.com/keep-the-faith/debian-zfs-zbm.git
cd debian-zfs-zbm
sudo ./install-zfs-zbm.sh
```

The questions are read from the terminal (`/dev/tty`), so they still work when the script is piped into `sh`.
If the download is cut off, nothing runs: the whole script is wrapped in functions and only called on its last line.

### Static network configuration (no DHCP)

If there is no DHCP server on your network, configure the live system by hand before running the script. Open a root shell with `sudo -i`, then find the name of your network interface:

```sh
ip -br a
```

Configure it, replacing the interface name (`ens18`), the address, the gateway and the DNS server with your own values:

```sh
pkill dhcpcd; sleep 2
ip link set ens18 up
ip addr flush dev ens18
ip addr add 192.168.1.100/24 dev ens18
ip route replace default via 192.168.1.1
echo "nameserver 1.1.1.1" > /etc/resolv.conf
```

The first line stops the DHCP client of the live system. Otherwise it keeps running and adds a link-local address (`169.254.x.x`) next to yours.

These settings only apply to the live system and are lost on reboot. For the installed system, answer `static` to the network question: the script suggests the values you just set.

## Questions asked

The script asks every question up front, before it touches any disk. It then shows a summary and asks you to type `YES` before it continues.

| Question | Default | Notes |
|---|---|---|
| Pool layout | `single` | `single` (1 disk) or `mirror` (2 disks) |
| Disk(s) | — | Picked from a numbered list. `/dev/disk/by-id` paths are used when available. |
| Encrypt the pool | `y` | aes-256-gcm with a passphrase of at least 8 characters, entered twice |
| Hostname | `debian` | |
| Host ID | random | 8 hex digits (optional `0x` prefix), must be non-zero |
| Network | `dhcp` or `static` | Defaults to `static` if the live system has a manually set address |
| Interface, IPv4 address, gateway, DNS | values of the live system | Only asked for `static`. The gateway must be in the same network as the address. |
| Locale | `fr_FR.UTF-8` | |
| Time zone | `Europe/Paris` | Warns if the zone is unknown |
| Keyboard layout / variant | `fr` / none | XKB names |
| Root password | — | Entered twice |
| Sudo user | none | Optional, with its own password |
| SSH server | `y` | The host key fingerprints are shown at the end |
| SSH access in ZFSBootMenu | `n` | Remote unlock, see [below](#ssh-access-in-zfsbootmenu). `n` installs the official ZFSBootMenu image. |
| Port, authorized keys | `222` / — | Only asked for SSH access in ZFSBootMenu |

## What it does

1. **Preflight checks**: root, UEFI, x86_64, terminal, no existing `zroot` pool, `/mnt` free, Secure Boot disabled.
2. **Live system**: adds the `contrib` APT source (deb822 format), then installs `zfs-dkms`, kernel headers, `debootstrap` and `gdisk`. It then loads the `zfs` module and writes the host ID with `zgenhostid`.
3. **Partitioning** of each disk:
   - partition 1: EFI System Partition (ESP), 512 MiB, FAT32
   - partition 2: ZFS, the rest of the disk
4. **Pool `zroot`** with `ashift=12`, `compression=zstd`, `acltype=posixacl`, `xattr=sa`, `relatime=on`, `autotrim=on` and `compatibility=openzfs-2.2-linux`. Encryption is optional.
5. **Datasets**:

   | Dataset | Mountpoint |
   |---|---|
   | `zroot/ROOT` | none |
   | `zroot/ROOT/debian` | `/` (`canmount=noauto`, `bootfs`) |
   | `zroot/home` | `/home` |

6. **Base system** installed with `debootstrap trixie`, then configured in a chroot:
   - hostname and `/etc/hosts`
   - APT sources in deb822 format (`main contrib non-free-firmware`, updates, security)
   - locale, time zone, keyboard
   - kernel, `zfs-initramfs`, ZFS services
   - network with systemd-networkd and systemd-resolved: DHCP on all wired interfaces, or a static IPv4 address on one interface (`/etc/systemd/network/20-wired.network`)
   - optional sudo user and OpenSSH server
7. **ZFSBootMenu**: the official EFI image from `get.zfsbootmenu.org` is copied to the ESP, with a backup copy, and UEFI boot entries are created with `efibootmgr`. It is also copied to the default path `EFI/BOOT/BOOTX64.EFI`, which the firmware uses if these entries are lost. With SSH access, the main entry and the default path use an image built locally instead.
8. **Passwords** are passed to `chpasswd` through stdin and never written to disk.
9. **Finalization**: a recursive snapshot `zroot@install` is taken, everything is unmounted, the pool is exported, and the script offers to reboot.

## Encryption

When encryption is enabled:

- the passphrase is stored in `/etc/zfs/zroot.key` (mode `000`) inside the encrypted root dataset and in the initramfs (`UMASK=0077`);
- `org.zfsbootmenu:keysource` is set, so **ZFSBootMenu asks for the passphrase only once** and the kernel then unlocks the pool with the key file.

## SSH access in ZFSBootMenu

This option lets you enter the ZFS passphrase, or repair the system, over the network before Debian boots. It is independent of the SSH server of the installed system.

The official ZFSBootMenu image has no SSH server, so the script builds one during the installation with `generate-zbm`, dracut, [dracut-crypt-ssh](https://github.com/dracut-crypt-ssh/dracut-crypt-ssh) and dropbear. The official image stays available as the "Backup" boot entry, without SSH. If the build fails, the installation continues with the official image only and a warning is shown at the end.

The script asks for:

- the **port** (default `222`). Avoid port 22: ZFSBootMenu and Debian have different host keys, so SSH clients would report a changed host key;
- the **authorized keys**: paste one public key, or give an `https://` URL such as `https://github.com/<user>.keys`. Passwords are never accepted. The keys are not added to any account of the installed system.

ZFSBootMenu uses the network settings chosen for the installed system: DHCP or the static address. With DHCP, reserve an address on your DHCP server to know where to connect.

### Connecting

```sh
ssh -p 222 root@192.168.1.100
zfsbootmenu
```

Enter the passphrase, then press Enter in the menu to boot Debian. The SSH session ends when Debian starts.

If the connection drops while the menu is open, `zfsbootmenu` keeps waiting for the previous instance the next time. Remove its lock first:

```sh
rm /zfsbootmenu/active
zfsbootmenu
```

Without encryption, ZFSBootMenu boots Debian by itself after 30 seconds: connect and run `zfsbootmenu` before that.

### Changing the authorized keys

The keys are in `/etc/dropbear/root_key`, one public key per line. As root on the installed system:

```sh
# Replace all the keys (use >> instead of > to add one)
echo 'ssh-ed25519 AAAA... user@host' > /etc/dropbear/root_key

ssh-keygen -lf /etc/dropbear/root_key   # check the file
zbm-ssh-update                          # rebuild and install the image
```

The new keys are used from the next boot. They are embedded in the image, so nothing changes until `zbm-ssh-update` has run.

With `mirror`, check that it prints `Installed on` for both `/boot/efi` and `/boot/efi2`: an ESP that is not mounted keeps the old image, which still accepts the old keys.

### Updating the image

The image is not rebuilt automatically. As root on the installed system, run:

```sh
zbm-ssh-update
```

It builds the image, checks it, and installs it on every ESP. Run it after:

- changing the authorized keys (`/etc/dropbear/root_key`), the port (`/etc/zfsbootmenu/dracut.conf.d/dropbear.conf`) or the network settings (`/etc/cmdline.d/dracut-network.conf`). With a static address, the network card is identified by its MAC address: update it if you replace the card;
- a security update of dropbear, ZFS or the kernel;
- and **before** running `zpool upgrade`.

A kernel update alone does not require it. To upgrade ZFSBootMenu itself, install the new sources first:

```sh
curl -fsSL https://get.zfsbootmenu.org/source | tar xz -C /usr/local/src/zfsbootmenu --strip-components=1
make -C /usr/local/src/zfsbootmenu core dracut
zbm-ssh-update
```

### Security

The ESP is not encrypted, so anyone with physical access to the disk can read the host key of ZFSBootMenu, impersonate it and capture the passphrase. This is why its host keys are separate from those of Debian. The ESP is mounted with `umask=0077`, so local users cannot read it. The pool key is never in the image.

## Mirror layout

With `mirror`:

- both disks get the same partitioning and the pool is created as `mirror <disk1>-part2 <disk2>-part2`;
- each disk has its own ESP, mounted on `/boot/efi` and `/boot/efi2` with `nofail`, so the system still boots when a disk is missing;
- four UEFI boot entries are created: `ZFSBootMenu disk1`, `ZFSBootMenu disk1 (Backup)`, `ZFSBootMenu disk2` and `ZFSBootMenu disk2 (Backup)`.

The two ESPs are **not** kept in sync automatically. When you upgrade ZFSBootMenu, update both:

```sh
curl -fsSL -o /tmp/zbm.efi https://get.zfsbootmenu.org/efi
for esp in /boot/efi /boot/efi2; do
    cp /tmp/zbm.efi "$esp/EFI/ZBM/VMLINUZ.EFI"
    cp /tmp/zbm.efi "$esp/EFI/BOOT/BOOTX64.EFI"
done
```

With [SSH access in ZFSBootMenu](#ssh-access-in-zfsbootmenu), do not use these commands: they would replace the image with the official one, without SSH. Use `zbm-ssh-update` instead.

Keep `VMLINUZ-BACKUP.EFI` as a known-good version, and only replace it once the new one boots.

## Configuration constants

These values are set at the top of the script:

| Variable | Default |
|---|---|
| `POOL` | `zroot` |
| `RELEASE` | `trixie` |
| `MIRROR` | `http://deb.debian.org/debian` |
| `MNT` | `/mnt` |
| `ZBM_URL` | `https://get.zfsbootmenu.org/efi` |
| `ZBM_SRC_URL`, `ZBM_SRC_SHA256` | ZFSBootMenu 3.1.0 sources, for the image with SSH |
| `CRYPTSSH_URL`, `CRYPTSSH_SHA256` | `dracut-crypt-ssh` sources, for the image with SSH |

## Troubleshooting

- **`modprobe: ERROR: could not insert 'zfs': Key was rejected by service`**: Secure Boot is enabled. DKMS signs the ZFS module with its own key (`/var/lib/dkms/mok.key`), and that key is not enrolled in the firmware. Enrolling it with `mokutil --import` requires a reboot, which wipes the live system, so this cannot be worked around there. Disable Secure Boot in the UEFI firmware settings and start again.
- **`Kernel headers for … not found`**: the live ISO is older than the current Debian point release, and its kernel headers are no longer in the archive. Download the latest ISO from the link above.
- **The installation stops with an error**: mounts are left in place so you can investigate. Clean up with:

  ```sh
  umount -n -R /mnt
  zpool export zroot
  ```

- **APT warns that a source is "configured multiple times"**: this is harmless. The live system already declares `trixie main`.

## Limitations

- UEFI and x86_64 only.
- Layouts: single disk or two-disk mirror. RAIDZ and mirrors of more than two disks are not supported.
- No swap.
- The locale, keyboard layout and hostname are not validated.

## License

[MIT](LICENSE). Copyright (c) 2026 Keep The Faith.
