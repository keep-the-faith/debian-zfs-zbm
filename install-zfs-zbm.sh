#!/usr/bin/env sh
# =============================================================================
#  Debian 13 (trixie) installation on ZFS (root on ZFS) + ZFSBootMenu
#
#  Copyright (c) 2026 Keep The Faith
#  SPDX-License-Identifier: MIT
#
#  Run from a Debian 13 live CD, booted in UEFI mode:
#     curl -fsSL https://raw.githubusercontent.com/keep-the-faith/debian-zfs-zbm/main/install-zfs-zbm.sh | sudo sh
#     wget -qO-  https://raw.githubusercontent.com/keep-the-faith/debian-zfs-zbm/main/install-zfs-zbm.sh | sudo sh
#
#  Based on the official guide: https://docs.zfsbootmenu.org/en/latest/guides/debian/uefi.html
#
#  WARNING: the selected disk is COMPLETELY wiped.
# =============================================================================

# Everything lives in functions and `main` is only called at the very end:
# an interrupted download (curl | sh) therefore executes nothing.

set -eu

VERSION=1.1.0

POOL=zroot
RELEASE=trixie
MIRROR=http://deb.debian.org/debian
MNT=/mnt
KEYFILE=/etc/zfs/${POOL}.key
ZBM_URL=https://get.zfsbootmenu.org/efi

# Sources used to build the ZFSBootMenu image with SSH (only if requested)
ZBM_SRC_URL=https://github.com/zbm-dev/zfsbootmenu/archive/refs/tags/v3.1.0.tar.gz
ZBM_SRC_SHA256=55aa61ff7450131348dcfe45c2b7ea01bec84b559f0e8e149b3dc8dbd093eaff
CRYPTSSH_URL=https://github.com/dracut-crypt-ssh/dracut-crypt-ssh/archive/58af66bcd2169d6ed6a3728de7cb1b41979f60a1.tar.gz
CRYPTSSH_SHA256=2f577b95a98f0acd388dbf70937a9bb29f6a2c4337985e329eff8ae5321d5603

# ----------------------------------------------------------------------------
#  Helpers
# ----------------------------------------------------------------------------
if [ -t 1 ]; then
	C_B=$(printf '\033[1m'); C_R=$(printf '\033[31m'); C_G=$(printf '\033[32m')
	C_Y=$(printf '\033[33m'); C_0=$(printf '\033[0m')
else
	C_B=''; C_R=''; C_G=''; C_Y=''; C_0=''
fi

step() { printf '\n%s==> %s%s\n' "$C_B$C_G" "$*" "$C_0"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '%s[!] %s%s\n' "$C_Y" "$*" "$C_0" >&2; }
die()  { printf '%s[ERROR] %s%s\n' "$C_R" "$*" "$C_0" >&2; exit 1; }

# stdin is the script itself (curl | sh): always read from /dev/tty.
# ask "Question" "default"  -> prints the answer on stdout
ask() {
	if [ -n "${2:-}" ]; then
		printf '%s [%s]: ' "$1" "$2" >/dev/tty
	else
		printf '%s: ' "$1" >/dev/tty
	fi
	_ans=''
	IFS= read -r _ans </dev/tty || true
	[ -n "$_ans" ] || _ans=${2:-}
	printf '%s' "$_ans"
}

# ask_yn "Question" y|n  -> return code 0 = yes
ask_yn() {
	while :; do
		case $(ask "$1 (y/n)" "$2") in
			[yY]*) return 0 ;;
			[nN]*) return 1 ;;
		esac
	done
}

# ask_secret "Question" min_len -> prints the secret on stdout
ask_secret() {
	while :; do
		stty -echo </dev/tty
		printf '%s: ' "$1" >/dev/tty
		_s1=''; IFS= read -r _s1 </dev/tty || true
		printf '\n%s (confirm): ' "$1" >/dev/tty
		_s2=''; IFS= read -r _s2 </dev/tty || true
		stty echo </dev/tty
		printf '\n' >/dev/tty
		if [ "$_s1" != "$_s2" ]; then
			printf 'Entries do not match.\n' >/dev/tty
		elif [ "${#_s1}" -lt "${2:-1}" ]; then
			printf 'At least %s characters required.\n' "${2:-1}" >/dev/tty
		else
			printf '%s' "$_s1"
			return 0
		fi
	done
}

# Never prompt on conffiles: keep existing files, use defaults otherwise
apt_install() {
	apt-get install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

# Quote a value so it can be written into a sourced shell file
shquote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# Path of partition N of a disk (by-id or kernel name)
part_path() {
	case $1 in
		/dev/disk/by-id/*) printf '%s-part%s' "$1" "$2" ;;
		*[0-9]) printf '%sp%s' "$1" "$2" ;;
		*) printf '%s%s' "$1" "$2" ;;
	esac
}

# Secure Boot state, from mokutil if available, otherwise from the EFI variable
# (4 bytes of attributes followed by 1 byte of data: 1 = enabled)
secure_boot_enabled() {
	if command -v mokutil >/dev/null 2>&1; then
		mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled' && return 0
	fi
	_sb=$(find /sys/firmware/efi/efivars -name 'SecureBoot-*' 2>/dev/null | head -n1)
	[ -n "$_sb" ] && [ "$(od -An -t u1 "$_sb" | awk '{print $NF}')" = 1 ]
}

# Does the firmware support "boot to firmware UI"?
# (OsIndicationsSupported: 4 bytes of attributes, then a 64-bit little-endian mask; bit 0)
firmware_setup_supported() {
	_oi=$(find /sys/firmware/efi/efivars -name 'OsIndicationsSupported-*' 2>/dev/null | head -n1)
	[ -n "$_oi" ] || return 1
	[ $(($(od -An -t u1 -j4 -N1 "$_oi" | tr -d ' ') % 2)) -eq 1 ]
}

# Secure Boot is enabled: explain, offer to reboot into the UEFI settings, then stop
handle_secure_boot() {
	printf '\n%s[!] Secure Boot is ENABLED and must be disabled before installing:%s\n' "$C_Y" "$C_0" >/dev/tty
	printf '    - the ZFS module built by DKMS is signed with a key that is not enrolled (MOK),\n' >/dev/tty
	printf '      so the kernel refuses to load it ("Key was rejected by service");\n' >/dev/tty
	printf '    - the ZFSBootMenu EFI image is unsigned and would not boot anyway.\n' >/dev/tty
	printf '    Disable Secure Boot in the UEFI settings, then boot the live system again\n' >/dev/tty
	printf '    and re-run this script.\n\n' >/dev/tty

	if command -v systemctl >/dev/null 2>&1 && firmware_setup_supported; then
		if ask_yn "Reboot now into the UEFI firmware settings?" y; then
			systemctl reboot --firmware-setup ||
				die "Unable to reboot into the firmware settings: reboot and enter them manually (F2, Del, Esc...)."
			exit 0
		fi
	else
		warn "This firmware does not support rebooting into its settings: enter them manually at boot (F2, Del, Esc...)."
	fi
	die "Secure Boot is enabled: installation aborted."
}

on_exit() {
	_rc=$?
	stty echo </dev/tty 2>/dev/null || true
	if [ "$_rc" -ne 0 ]; then
		printf '\n%s[ERROR] Installation aborted (exit code %s).%s\n' "$C_R" "$_rc" "$C_0" >&2
		# Cleanup hints only if something was actually mounted or imported
		if mountpoint -q "$MNT" 2>/dev/null ||
			{ command -v zpool >/dev/null 2>&1 && zpool list "$POOL" >/dev/null 2>&1; }; then
			printf 'Mounts under %s are left in place for troubleshooting.\n' "$MNT" >&2
			printf 'Manual cleanup: umount -n -R %s ; zpool export %s\n' "$MNT" "$POOL" >&2
		fi
	fi
}

# ----------------------------------------------------------------------------
#  Preflight checks
# ----------------------------------------------------------------------------
preflight() {
	printf '%sinstall-zfs-zbm %s%s\n' "$C_B" "$VERSION" "$C_0"
	step "Preflight checks"
	[ "$(id -u)" -eq 0 ] || die "Must be run as root (curl ... | sudo sh)."
	[ -r /dev/tty ] || die "No interactive terminal (/dev/tty) available."
	[ -d /sys/firmware/efi ] || die "The live system is not booted in UEFI mode."
	[ "$(uname -m)" = x86_64 ] || die "Only x86_64 is supported (ZFSBootMenu EFI image)."
	[ -r /etc/os-release ] && . /etc/os-release
	[ "${ID:-}" = debian ] || warn "Non-Debian live system detected (${ID:-unknown}): untested."

	secure_boot_enabled && handle_secure_boot

	if command -v zpool >/dev/null 2>&1 && zpool list "$POOL" >/dev/null 2>&1; then
		die "A pool named '$POOL' is already imported. Export it first (zpool export $POOL)."
	fi
	if mountpoint -q "$MNT"; then
		die "$MNT is already a mount point."
	fi
	info "OK"
}

# ----------------------------------------------------------------------------
#  Questions (all asked before any destructive action)
# ----------------------------------------------------------------------------
# select_disk "Prompt" [excluded kernel device]  -> sets SELECTED
select_disk() {
	_list=''
	_n=0
	printf '\nAvailable disks:\n' >/dev/tty
	for _dev in $(lsblk -dnpo NAME,TYPE | awk '$2 == "disk" {print $1}'); do
		case $_dev in /dev/loop* | /dev/sr* | /dev/zram* | /dev/ram*) continue ;; esac
		[ "$_dev" != "${2:-}" ] || continue
		# Prefer a stable /dev/disk/by-id link (excluding wwn-)
		_id=''
		for _l in /dev/disk/by-id/*; do
			[ -L "$_l" ] || continue
			case $_l in *-part[0-9]* | */wwn-*) continue ;; esac
			if [ "$(readlink -f "$_l")" = "$_dev" ]; then _id=$_l; break; fi
		done
		_n=$((_n + 1))
		_list="$_list${_id:-$_dev}
"
		printf '  %s) %-10s %8s  %s\n' "$_n" "$_dev" \
			"$(lsblk -dno SIZE "$_dev" | tr -d ' ')" \
			"$(lsblk -dno MODEL "$_dev" | sed 's/ *$//') ${_id:+($_id)}" >/dev/tty
	done
	[ "$_n" -gt 0 ] || die "No (other) disk available."

	while :; do
		_c=$(ask "$1" "")
		case $_c in '' | *[!0-9]*) continue ;; esac
		if [ "$_c" -ge 1 ] && [ "$_c" -le "$_n" ]; then
			SELECTED=$(printf '%s' "$_list" | sed -n "${_c}p")
			return 0
		fi
	done
}

# Random non-zero 32-bit host ID, formatted as 0xXXXXXXXX
random_hostid() {
	while :; do
		_h=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
		[ "$_h" != 00000000 ] && break
	done
	printf '0x%s' "$_h"
}

# Sets HOSTID: 8 hex digits (optional 0x prefix), non-zero; empty = random
ask_hostid() {
	while :; do
		_h=$(ask "Host ID (8 hex digits, e.g. 0x00bab10c; empty = random)" "")
		if [ -z "$_h" ]; then
			HOSTID=$(random_hostid)
			printf 'Generated host ID: %s\n' "$HOSTID" >/dev/tty
			return 0
		fi
		_h=${_h#0[xX]}
		case $_h in
			[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
				if [ "$_h" = 00000000 ]; then
					printf 'Host ID must not be zero.\n' >/dev/tty
				else
					HOSTID=0x$(printf '%s' "$_h" | tr 'A-F' 'a-f')
					return 0
				fi
				;;
			*) printf 'Invalid host ID: expected exactly 8 hexadecimal digits.\n' >/dev/tty ;;
		esac
	done
}

# is_ipv4 <address>: dotted quad, no leading zeros
is_ipv4() {
	printf '%s\n' "$1" | grep -Eqx '((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
}

# is_cidr <address/prefix>: IPv4 address with a prefix length from 1 to 32
is_cidr() {
	case $1 in */*) ;; *) return 1 ;; esac
	is_ipv4 "${1%/*}" && printf '%s\n' "${1#*/}" | grep -Eqx '[1-9]|[12][0-9]|3[0-2]'
}

# ipv4_network <address> <prefix>: prints the network address as an integer
ipv4_network() {
	printf '%s\n' "$1" | awk -F. -v p="$2" '{
		n = (($1 * 256 + $2) * 256 + $3) * 256 + $4
		printf "%.0f", n - n % 2 ^ (32 - p)
	}'
}

# live_ipv4 <interface>: IPv4 addresses of the live system, one "ip -o" line each.
# Link-local addresses (169.254.0.0/16) are skipped: Debian adds one by itself when DHCP fails.
live_ipv4() {
	ip -4 -o addr show dev "$1" scope global | awk '$4 !~ /^169\.254\./'
}

# prefix_to_netmask <prefix>: 24 -> 255.255.255.0
prefix_to_netmask() {
	awk -v p="$1" 'BEGIN {
		for (i = 0; i < 4; i++) {
			b = p > 8 ? 8 : p; p -= b
			printf "%s%d", (i ? "." : ""), 256 - 2 ^ (8 - b)
		}
	}'
}

# Reads public keys on stdin, keeps the valid ones: type, key and a sanitized comment
filter_ssh_keys() {
	tr -d '\r' | sed -nE 's/^((ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+\/]{60,}={0,2})( +([A-Za-z0-9@._+-]+).*| *)$/\1 \7/p' |
		while IFS= read -r _k; do
			# Full check when ssh-keygen is available on the live system
			if ! command -v ssh-keygen >/dev/null 2>&1 ||
				printf '%s\n' "$_k" | ssh-keygen -lf - >/dev/null 2>&1; then
				printf '%s\n' "${_k% }"
			fi
		done
}

# Describe public keys, one line each: fingerprint, or type and comment without ssh-keygen
describe_ssh_keys() {
	if command -v ssh-keygen >/dev/null 2>&1; then
		printf '%s\n' "$1" | ssh-keygen -lf -
	else
		printf '%s\n' "$1" | awk '{print $1, $3}'
	fi
}

# Sets ZBM_SSH (0 or 1), ZBM_SSH_PORT and ZBM_SSH_KEYS
ask_zbm_ssh() {
	ZBM_SSH=0; ZBM_SSH_PORT=''; ZBM_SSH_KEYS=''
	ask_yn "Enable SSH access in ZFSBootMenu (remote unlock)?" n || return 0

	while :; do
		ZBM_SSH_PORT=$(ask "SSH port in ZFSBootMenu" "222")
		case $ZBM_SSH_PORT in
			'' | 0* | *[!0-9]* | ??????*) ;;
			*) [ "$ZBM_SSH_PORT" -le 65535 ] && break ;;
		esac
		printf 'Invalid port: expected a number from 1 to 65535.\n' >/dev/tty
	done
	if [ "$ZBM_SSH_PORT" = 22 ]; then
		warn "ZFSBootMenu and Debian have different host keys: on the same port, SSH clients will report a changed host key."
	fi

	while :; do
		_k=$(ask "Authorized public key, or https:// URL (e.g. https://github.com/<user>.keys; empty = no SSH)" "")
		case $_k in
			'') return 0 ;;
			https://*)
				if command -v curl >/dev/null 2>&1; then
					ZBM_SSH_KEYS=$(curl -fsSL --max-time 30 -- "$_k" | filter_ssh_keys)
				else
					ZBM_SSH_KEYS=$(wget -qO- -T 30 -- "$_k" | filter_ssh_keys)
				fi
				;;
			*) ZBM_SSH_KEYS=$(printf '%s\n' "$_k" | filter_ssh_keys) ;;
		esac
		if [ -z "$ZBM_SSH_KEYS" ]; then
			printf 'No valid public key found.\n' >/dev/tty
			continue
		fi
		printf 'Authorized keys:\n' >/dev/tty
		describe_ssh_keys "$ZBM_SSH_KEYS" | sed 's/^/  /' >/dev/tty
		ask_yn "Use these keys?" y && break
	done
	ZBM_SSH=1
	if [ "$NET_MODE" = dhcp ]; then
		warn "ZFSBootMenu will use DHCP: reserve an address for this machine on the DHCP server to know where to connect."
	fi
}

# Sets NET_MODE (dhcp or static) and, for static, NET_IFACE, NET_ADDR, NET_GW and NET_DNS.
# The defaults come from the network configuration of the live system.
ask_network() {
	NET_IFACE=''; NET_ADDR=''; NET_GW=''; NET_DNS=''

	_ifaces=''
	for _l in /sys/class/net/en* /sys/class/net/eth*; do
		[ -e "$_l" ] && _ifaces="$_ifaces ${_l##*/}"
	done
	_ifaces=${_ifaces# }

	# Interface of the default route (with a gateway) if it is a wired one, otherwise the first wired interface
	_if=$(ip -4 route show default | awk '/ via / {for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
	case " $_ifaces " in *" ${_if:-none} "*) ;; *) _if=${_ifaces%% *} ;; esac

	# An address without the "dynamic" flag was set by hand: suggest static
	_mode=dhcp
	if [ -n "$_if" ] && live_ipv4 "$_if" | grep -qv ' dynamic '; then
		_mode=static
	fi

	while :; do
		NET_MODE=$(ask "Network of the installed system: dhcp or static" "$_mode")
		case $NET_MODE in
			dhcp) return 0 ;;
			static) break ;;
		esac
	done

	[ -n "$_ifaces" ] || die "No wired network interface found: static configuration is not possible."
	printf 'Wired interfaces: %s\n' "$_ifaces" >/dev/tty
	while :; do
		NET_IFACE=$(ask "Network interface" "$_if")
		case $NET_IFACE in *' '*) continue ;; esac
		case " $_ifaces " in *" $NET_IFACE "*) break ;; esac
	done

	_def=$(live_ipv4 "$NET_IFACE" | awk '{print $4; exit}')
	while :; do
		NET_ADDR=$(ask "IPv4 address with prefix length (e.g. 192.168.1.100/24)" "$_def")
		is_cidr "$NET_ADDR" && break
		printf 'Invalid address: expected a.b.c.d/prefix.\n' >/dev/tty
	done

	_def=$(ip -4 route show default dev "$NET_IFACE" | awk '{for (i = 1; i < NF; i++) if ($i == "via") {print $(i + 1); exit}}')
	while :; do
		NET_GW=$(ask "Gateway" "$_def")
		if ! is_ipv4 "$NET_GW"; then
			printf 'Invalid gateway address.\n' >/dev/tty
		elif [ "$(ipv4_network "$NET_GW" "${NET_ADDR#*/}")" != "$(ipv4_network "${NET_ADDR%/*}" "${NET_ADDR#*/}")" ]; then
			printf 'The gateway is not in the network of %s.\n' "$NET_ADDR" >/dev/tty
		elif [ "$NET_GW" = "${NET_ADDR%/*}" ]; then
			printf 'The gateway must differ from the address of this machine.\n' >/dev/tty
		else
			break
		fi
	done

	# IPv4 servers only, without local stubs such as 127.0.0.53
	_def=$(awk '$1 == "nameserver" && $2 !~ /^127\./ && $2 !~ /:/ {printf "%s%s", s, $2; s = " "}' /etc/resolv.conf 2>/dev/null || true)
	while :; do
		NET_DNS=$(ask "DNS servers (IPv4, separated by spaces)" "${_def:-1.1.1.1}")
		_ok=0
		case $NET_DNS in
			*[!0-9.\ ]*) ;;
			*)
				for _d in $NET_DNS; do
					if is_ipv4 "$_d"; then _ok=1; else _ok=0; break; fi
				done
				;;
		esac
		[ "$_ok" = 1 ] && break
		printf 'Invalid DNS server address.\n' >/dev/tty
	done
}

questions() {
	step "Configuration"
	while :; do
		LAYOUT=$(ask "Pool layout: single (1 disk) or mirror (2 disks)" "single")
		case $LAYOUT in single | mirror) break ;; esac
	done

	DISK2=''; BOOT_DEVICE2=''; POOL_DEVICE2=''
	if [ "$LAYOUT" = mirror ]; then
		select_disk "First disk number"
		DISK=$SELECTED
		select_disk "Second disk number (mirror)" "$(readlink -f "$DISK")"
		DISK2=$SELECTED
		BOOT_DEVICE2=$(part_path "$DISK2" 1)
		POOL_DEVICE2=$(part_path "$DISK2" 2)
		if [ "$(lsblk -bdno SIZE "$DISK")" != "$(lsblk -bdno SIZE "$DISK2")" ]; then
			warn "Disks have different sizes: the mirror will be limited to the smallest one."
		fi
	else
		select_disk "Target disk number"
		DISK=$SELECTED
	fi
	BOOT_DEVICE=$(part_path "$DISK" 1)
	POOL_DEVICE=$(part_path "$DISK" 2)

	printf '\n' >/dev/tty
	if ask_yn "Encrypt the ZFS pool (aes-256-gcm, passphrase asked at boot)?" y; then
		ENCRYPT=1
		PASSPHRASE=$(ask_secret "ZFS passphrase (min. 8 characters)" 8)
	else
		ENCRYPT=0
		PASSPHRASE=''
	fi

	NEW_HOSTNAME=$(ask "Hostname" "debian")
	ask_hostid
	ask_network
	LOCALE=$(ask "Locale" "fr_FR.UTF-8")
	TIMEZONE=$(ask "Time zone" "Europe/Paris")
	[ -e "/usr/share/zoneinfo/$TIMEZONE" ] || warn "Time zone '$TIMEZONE' unknown to the live system, check the spelling."
	KEYMAP=$(ask "Keyboard layout (XKB)" "fr")
	KEYVARIANT=$(ask "Keyboard variant (empty = none, e.g. latin9, oss)" "")

	ROOT_PW=$(ask_secret "Root password" 1)

	NEW_USER=$(ask "Create a sudo user (empty = no)" "")
	USER_PW=''
	if [ -n "$NEW_USER" ]; then
		printf '%s' "$NEW_USER" | grep -Eq '^[a-z_][a-z0-9_-]*$' || die "Invalid user name: $NEW_USER"
		USER_PW=$(ask_secret "Password for $NEW_USER" 1)
	fi

	if ask_yn "Install the SSH server?" y; then SSH=1; else SSH=0; fi
	ask_zbm_ssh

	printf '\n%sSummary%s\n' "$C_B" "$C_0" >/dev/tty
	printf '  Layout      : %s\n' "$LAYOUT" >/dev/tty
	printf '  Disk        : %s (%s)\n' "$DISK" "$(readlink -f "$DISK")" >/dev/tty
	printf '  ESP         : %s (512 MiB)\n' "$BOOT_DEVICE" >/dev/tty
	if [ -n "$DISK2" ]; then
		printf '  Disk 2      : %s (%s)\n' "$DISK2" "$(readlink -f "$DISK2")" >/dev/tty
		printf '  ESP 2       : %s (512 MiB)\n' "$BOOT_DEVICE2" >/dev/tty
		printf '  Pool        : %s, mirror of %s and %s\n' "$POOL" "$POOL_DEVICE" "$POOL_DEVICE2" >/dev/tty
	else
		printf '  Pool        : %s on %s\n' "$POOL" "$POOL_DEVICE" >/dev/tty
	fi
	printf '  Encryption  : %s\n' "$([ "$ENCRYPT" = 1 ] && echo yes || echo no)" >/dev/tty
	printf '  Hostname    : %s\n' "$NEW_HOSTNAME" >/dev/tty
	printf '  Host ID     : %s\n' "$HOSTID" >/dev/tty
	if [ "$NET_MODE" = static ]; then
		printf '  Network     : static, %s on %s\n' "$NET_ADDR" "$NET_IFACE" >/dev/tty
		printf '  Gateway     : %s\n' "$NET_GW" >/dev/tty
		printf '  DNS         : %s\n' "$NET_DNS" >/dev/tty
	else
		printf '  Network     : DHCP on all wired interfaces\n' >/dev/tty
	fi
	printf '  Locale / TZ : %s / %s\n' "$LOCALE" "$TIMEZONE" >/dev/tty
	printf '  Keyboard    : %s %s\n' "$KEYMAP" "$KEYVARIANT" >/dev/tty
	printf '  User        : %s\n' "${NEW_USER:-(none)}" >/dev/tty
	printf '  SSH         : %s\n' "$([ "$SSH" = 1 ] && echo yes || echo no)" >/dev/tty
	if [ "$ZBM_SSH" = 1 ]; then
		printf '  ZBM SSH     : port %s, %s key(s)\n' "$ZBM_SSH_PORT" "$(printf '%s\n' "$ZBM_SSH_KEYS" | grep -c .)" >/dev/tty
	else
		printf '  ZBM SSH     : no\n' >/dev/tty
	fi
	printf '\n%sALL DATA ON %s WILL BE DESTROYED.%s\n' "$C_R" "$DISK${DISK2:+ AND $DISK2}" "$C_0" >/dev/tty
	[ "$(ask "Type YES in uppercase to continue" "")" = YES ] || die "Aborted by user."
}

# ----------------------------------------------------------------------------
#  Live environment preparation
# ----------------------------------------------------------------------------
# Add the contrib source. APT rejects two entries for the same repository when their Signed-By
# values differ, even if both paths lead to the same keyring: use the value the live system uses
# (.pgp, .gpg, or none, which means the default APT keyrings).
add_live_source() {
	for _key in /usr/share/keyrings/debian-archive-keyring.pgp /usr/share/keyrings/debian-archive-keyring.gpg ''; do
		[ -z "$_key" ] || [ -e "$_key" ] || continue
		cat >/etc/apt/sources.list.d/zfs-installer.sources <<-EOF
			Types: deb
			URIs: $MIRROR
			Suites: $RELEASE
			Components: main contrib${_key:+
			Signed-By: $_key}
		EOF
		# Only parses the sources, no network access
		if apt-get indextargets >/dev/null 2>&1; then return 0; fi
	done
	# No value accepted: the next apt-get update shows the error
}

prepare_live() {
	step "Preparing the live environment (ZFS via DKMS, may take a few minutes)"
	export DEBIAN_FRONTEND=noninteractive
	add_live_source
	apt-get update
	apt_install "linux-headers-$(uname -r)" ||
		die "Kernel headers for $(uname -r) not found: use the latest Debian 13 live ISO."
	apt_install dkms debootstrap gdisk dosfstools zfsutils-linux zfs-dkms
	if ! modprobe zfs; then
		if grep -qs '\[integrity\]\|\[confidentiality\]' /sys/kernel/security/lockdown; then
			die "Unable to load the zfs module: the kernel is in lockdown mode (Secure Boot).
        Disable Secure Boot in the UEFI firmware settings, then reboot the live system."
		fi
		die "Unable to load the zfs module (see: dmesg | tail)."
	fi
	zgenhostid -f "$HOSTID"
	info "ZFS $(zfs version 2>/dev/null | head -n1)"
}

# ----------------------------------------------------------------------------
#  Disk + pool
# ----------------------------------------------------------------------------
# partition_disk <disk>: wipe, then ESP (512 MiB) + ZFS partition
partition_disk() {
	step "Partitioning $1"
	umount "$(readlink -f "$1")"* 2>/dev/null || true
	zpool labelclear -f "$1" 2>/dev/null || true
	for _p in "$(readlink -f "$1")"?*; do
		if [ -b "$_p" ]; then zpool labelclear -f "$_p" 2>/dev/null || true; fi
	done
	wipefs -a "$1"
	sgdisk --zap-all "$1"
	sgdisk -n "1:1m:+512m" -t "1:ef00" -c "1:EFI" "$1"
	sgdisk -n "2:0:-10m" -t "2:bf00" -c "2:zfs" "$1"
	partprobe "$1" 2>/dev/null || true
}

partition_disks() {
	swapoff -a || true
	partition_disk "$DISK"
	[ -z "$DISK2" ] || partition_disk "$DISK2"
	udevadm settle
	set -- "$BOOT_DEVICE" "$POOL_DEVICE"
	[ -z "$DISK2" ] || set -- "$@" "$BOOT_DEVICE2" "$POOL_DEVICE2"
	for _d in "$@"; do
		_i=0
		while [ ! -b "$_d" ]; do
			_i=$((_i + 1)); [ "$_i" -le 10 ] || die "Partition not found: $_d"
			sleep 1
		done
	done
}

create_pool() {
	step "Creating pool $POOL"
	set --
	if [ "$ENCRYPT" = 1 ]; then
		umask 077
		mkdir -p /etc/zfs
		printf '%s\n' "$PASSPHRASE" >"$KEYFILE"
		chmod 000 "$KEYFILE"
		umask 022
		set -- -O encryption=aes-256-gcm -O keyformat=passphrase -O "keylocation=file://$KEYFILE"
	fi
	set -- "$@" -m none "$POOL"
	if [ -n "$DISK2" ]; then
		set -- "$@" mirror "$POOL_DEVICE" "$POOL_DEVICE2"
	else
		set -- "$@" "$POOL_DEVICE"
	fi

	zpool create -f \
		-o ashift=12 \
		-o autotrim=on \
		-o compatibility=openzfs-2.2-linux \
		-O compression=zstd \
		-O acltype=posixacl \
		-O xattr=sa \
		-O relatime=on \
		-O dnodesize=auto \
		-O normalization=formD \
		"$@"

	zfs create -o mountpoint=none "$POOL/ROOT"
	zfs create -o mountpoint=/ -o canmount=noauto "$POOL/ROOT/debian"
	zfs create -o mountpoint=/home "$POOL/home"
	zpool set bootfs="$POOL/ROOT/debian" "$POOL"

	zpool export "$POOL"
	zpool import -N -R "$MNT" "$POOL"
	[ "$ENCRYPT" = 1 ] && zfs load-key "$POOL"
	zfs mount "$POOL/ROOT/debian"
	zfs mount "$POOL/home"
	udevadm trigger
	udevadm settle

	zpool status "$POOL"
}

# ----------------------------------------------------------------------------
#  Base system
# ----------------------------------------------------------------------------
bootstrap() {
	step "debootstrap $RELEASE"
	debootstrap "$RELEASE" "$MNT" "$MIRROR"

	cp /etc/hostid "$MNT/etc/hostid"
	cp -L /etc/resolv.conf "$MNT/etc/resolv.conf"
	mkdir -p "$MNT/etc/zfs"
	if [ "$ENCRYPT" = 1 ]; then
		cp -p "$KEYFILE" "$MNT$KEYFILE"
	fi

	mount -t proc proc "$MNT/proc"
	mount -t sysfs sys "$MNT/sys"
	mount -B /dev "$MNT/dev"
	mount -t devpts pts "$MNT/dev/pts"
	mount -t efivarfs efivarfs "$MNT/sys/firmware/efi/efivars"
}

# Kernel command line that brings up the network in ZFSBootMenu (see dracut.cmdline(7)).
# The interface is matched by MAC address: its name may differ from the one in Debian.
zbm_net_cmdline() {
	if [ "$NET_MODE" = static ]; then
		printf 'ifname=zbm0:%s ip=%s::%s:%s::zbm0:none rd.neednet=1' \
			"$(cat "/sys/class/net/$NET_IFACE/address")" "${NET_ADDR%/*}" "$NET_GW" "$(prefix_to_netmask "${NET_ADDR#*/}")"
	else
		printf 'ip=single-dhcp rd.neednet=1'
	fi
}

# ZFSBootMenu with SSH: setup script (run once in the chroot) and zbm-ssh-update (kept on the system)
write_zbm_ssh_files() {
	cat >"$MNT/root/zbm-ssh-setup.sh" <<-'SETUP'
		#!/usr/bin/env sh
		# shellcheck disable=SC2153 # variables are defined in zbm-install.conf
		set -eu
		umask 022
		. /root/zbm-install.conf
		export DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8

		# dracut-core, not dracut: the latter conflicts with initramfs-tools
		echo 'kexec-tools kexec-tools/load_kexec boolean false' | debconf-set-selections
		apt-get install -y --no-install-recommends \
			libsort-versions-perl libboolean-perl libyaml-pp-perl fzf mbuffer kexec-tools \
			dracut-core dracut-network systemd-boot-efi bsdextrautils binutils cpio zstd make \
			isc-dhcp-client iputils-arping dropbear-bin openssh-client

		# fetch <url> <sha256> <directory>
		fetch() {
			curl -fsSL -o /root/zbm-src.tar.gz "$1"
			echo "$2  /root/zbm-src.tar.gz" | sha256sum -c -
			mkdir -p "$3"
			tar xzf /root/zbm-src.tar.gz -C "$3" --strip-components=1 --no-same-owner
			rm -f /root/zbm-src.tar.gz
		}
		fetch "$ZBM_SRC_URL" "$ZBM_SRC_SHA256" /usr/local/src/zfsbootmenu
		fetch "$CRYPTSSH_URL" "$CRYPTSSH_SHA256" /usr/local/src/dracut-crypt-ssh
		make -s -C /usr/local/src/zfsbootmenu core dracut

		# The compiled helpers are not needed by ZFSBootMenu: leave them out
		MOD=/usr/lib/dracut/modules.d/60crypt-ssh
		mkdir -p "$MOD"
		for f in 50-udev-pty.rules dropbear-start.sh dropbear-stop.sh module-setup.sh; do
			cp "/usr/local/src/dracut-crypt-ssh/modules/60crypt-ssh/$f" "$MOD/$f"
		done
		sed -i '/\$moddir"\/helper\//d' "$MOD/module-setup.sh"

		# Dedicated host keys: the image is on the ESP, which is not encrypted
		mkdir -p -m 700 /etc/dropbear
		for t in rsa ecdsa ed25519; do
			ssh-keygen -q -N '' -m PEM -t "$t" -C "zfsbootmenu@$NEW_HOSTNAME" -f "/etc/dropbear/ssh_host_${t}_key"
		done
		printf '%s\n' "$ZBM_SSH_KEYS" >/etc/dropbear/root_key
		chmod 600 /etc/dropbear/root_key

		mkdir -p /etc/cmdline.d
		echo "$ZBM_NET" >/etc/cmdline.d/dracut-network.conf

		# ZFSBootMenu has no systemd: network-legacy is the only usable network module
		cat >/etc/zfsbootmenu/dracut.conf.d/dropbear.conf <<EOF
		add_dracutmodules+=" crypt-ssh network-legacy "
		omit_dracutmodules+=" systemd-networkd network-manager connman "
		install_optional_items+=" /etc/cmdline.d/dracut-network.conf "
		dropbear_rsa_key=/etc/dropbear/ssh_host_rsa_key
		dropbear_ecdsa_key=/etc/dropbear/ssh_host_ecdsa_key
		dropbear_ed25519_key=/etc/dropbear/ssh_host_ed25519_key
		dropbear_acl=/etc/dropbear/root_key
		dropbear_port=$ZBM_SSH_PORT
		EOF

		# Not encrypted: nothing blocks the automatic boot, leave time to connect
		CMDLINE="ro quiet loglevel=0"
		[ "$ENCRYPT" = 1 ] || CMDLINE="$CMDLINE zbm.timeout=30"
		# Not named config.yaml: "make core" overwrites that one when ZFSBootMenu is upgraded
		cat >/etc/zfsbootmenu/config-ssh.yaml <<EOF
		Global:
		  ManageImages: true
		  DracutConfDir: /etc/zfsbootmenu/dracut.conf.d
		Components:
		  Enabled: false
		EFI:
		  ImageDir: /var/lib/zbm-ssh
		  Versions: false
		  Enabled: true
		Kernel:
		  CommandLine: $CMDLINE
		  Prefix: zbm
		EOF

		/usr/local/sbin/zbm-ssh-update
	SETUP

	mkdir -p "$MNT/usr/local/sbin"
	cat >"$MNT/usr/local/sbin/zbm-ssh-update" <<'UPDATE'
#!/usr/bin/env sh
# Rebuild the ZFSBootMenu image with SSH access and install it on every mounted ESP.
# Run it after changing /etc/dropbear, /etc/cmdline.d/dracut-network.conf or
# /etc/zfsbootmenu, or after upgrading ZFSBootMenu, dropbear or ZFS.
# The backup image (VMLINUZ-BACKUP.EFI) is never modified.
#
# Usage: zbm-ssh-update [kernel version]   (default: latest installed kernel)

set -eu
umask 077

die() { printf 'zbm-ssh-update: %s\n' "$*" >&2; exit 1; }

DIR=/var/lib/zbm-ssh
IMG=$DIR/zbm.EFI

[ "$(id -u)" -eq 0 ] || die "must be run as root."
KVER=${1:-$(linux-version list | linux-version sort | tail -n1)}
[ -f "/boot/vmlinuz-$KVER" ] || die "kernel not found: $KVER"
modinfo -k "$KVER" zfs >/dev/null 2>&1 || die "no zfs module for kernel $KVER."

mkdir -p "$DIR"
rm -f "$IMG"
echo "Building the image with kernel $KVER (log: $DIR/build.log)"
if ! generate-zbm --config /etc/zfsbootmenu/config-ssh.yaml --kver "$KVER" >"$DIR/build.log" 2>&1; then
	tail -n 20 "$DIR/build.log" >&2
	die "generate-zbm failed."
fi
[ -s "$IMG" ] || die "generate-zbm did not create $IMG."

# Never install an incomplete image, nor one that contains the pool key
lsinitrd "$IMG" >"$DIR/content.txt" 2>/dev/null || die "unable to read $IMG."
for f in 'sbin/dropbear$' 'bin/ip$' '/zfs\.ko' 'root/\.ssh/authorized_keys$' \
	'etc/cmdline\.d/dracut-network\.conf$' 'etc/dropbear/dropbear_ed25519_host_key$'; do
	grep -q "$f" "$DIR/content.txt" || die "missing from the image: $f"
done
if grep -q 'etc/zfs/.*\.key$' "$DIR/content.txt"; then
	die "the image contains a pool key: not installed."
fi

n=0
for esp in /boot/efi /boot/efi2; do
	mountpoint -q "$esp" || continue
	# BOOTX64.EFI: default path, used by the firmware when the boot entries are lost
	for f in EFI/ZBM/VMLINUZ.EFI EFI/BOOT/BOOTX64.EFI; do
		mkdir -p "$esp/${f%/*}"
		cp "$IMG" "$esp/${f%.EFI}.NEW"
		sync -f "$esp"
		cmp -s "$IMG" "$esp/${f%.EFI}.NEW" || die "copy to $esp failed."
		mv -f "$esp/${f%.EFI}.NEW" "$esp/$f"
		sync -f "$esp"
	done
	echo "Installed on $esp"
	n=$((n + 1))
done
[ "$n" -gt 0 ] || die "no ESP mounted on /boot/efi or /boot/efi2."
if grep -q ' /boot/efi2 ' /etc/fstab && [ "$n" -lt 2 ]; then
	echo "zbm-ssh-update: warning: only one of the two ESPs was updated." >&2
fi
UPDATE
	chmod 755 "$MNT/usr/local/sbin/zbm-ssh-update"
}

write_chroot_files() {
	{
		echo "POOL=$(shquote "$POOL")"
		echo "RELEASE=$(shquote "$RELEASE")"
		echo "MIRROR=$(shquote "$MIRROR")"
		echo "ENCRYPT=$(shquote "$ENCRYPT")"
		echo "KEYFILE=$(shquote "$KEYFILE")"
		echo "NEW_HOSTNAME=$(shquote "$NEW_HOSTNAME")"
		echo "NET_MODE=$(shquote "$NET_MODE")"
		echo "NET_IFACE=$(shquote "$NET_IFACE")"
		echo "NET_ADDR=$(shquote "$NET_ADDR")"
		echo "NET_GW=$(shquote "$NET_GW")"
		echo "NET_DNS=$(shquote "$NET_DNS")"
		echo "LOCALE=$(shquote "$LOCALE")"
		echo "TIMEZONE=$(shquote "$TIMEZONE")"
		echo "KEYMAP=$(shquote "$KEYMAP")"
		echo "KEYVARIANT=$(shquote "$KEYVARIANT")"
		echo "NEW_USER=$(shquote "$NEW_USER")"
		echo "SSH=$(shquote "$SSH")"
		echo "DISK=$(shquote "$DISK")"
		echo "BOOT_DEVICE=$(shquote "$BOOT_DEVICE")"
		echo "DISK2=$(shquote "$DISK2")"
		echo "BOOT_DEVICE2=$(shquote "$BOOT_DEVICE2")"
		echo "ZBM_URL=$(shquote "$ZBM_URL")"
		echo "ZBM_SSH=$(shquote "$ZBM_SSH")"
		if [ "$ZBM_SSH" = 1 ]; then
			echo "ZBM_SSH_PORT=$(shquote "$ZBM_SSH_PORT")"
			echo "ZBM_SSH_KEYS=$(shquote "$ZBM_SSH_KEYS")"
			echo "ZBM_NET=$(shquote "$(zbm_net_cmdline)")"
			echo "ZBM_SRC_URL=$(shquote "$ZBM_SRC_URL")"
			echo "ZBM_SRC_SHA256=$(shquote "$ZBM_SRC_SHA256")"
			echo "CRYPTSSH_URL=$(shquote "$CRYPTSSH_URL")"
			echo "CRYPTSSH_SHA256=$(shquote "$CRYPTSSH_SHA256")"
		fi
	} >"$MNT/root/zbm-install.conf"
	[ "$ZBM_SSH" = 0 ] || write_zbm_ssh_files

	cat >"$MNT/root/zbm-chroot.sh" <<-'CHROOT'
		#!/usr/bin/env sh
		# shellcheck disable=SC2153 # variables are defined in zbm-install.conf
		set -eu
		. /root/zbm-install.conf
		export DEBIAN_FRONTEND=noninteractive
		# The live system's locale does not exist in the chroot until locale-gen runs:
		# C.UTF-8 is always available and avoids "Cannot set LC_*" warnings
		export LANG=C.UTF-8 LC_ALL=C.UTF-8
		unset LANGUAGE

		# Never prompt on conffiles: keep existing files, use defaults otherwise
		apt_install() {
			apt-get install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
		}

		echo "==> Hostname / APT sources"
		echo "$NEW_HOSTNAME" >/etc/hostname
		cat >/etc/hosts <<EOF
		127.0.0.1	localhost
		127.0.1.1	$NEW_HOSTNAME
		::1		localhost ip6-localhost ip6-loopback
		ff02::1		ip6-allnodes
		ff02::2		ip6-allrouters
		EOF

		# deb822 format; remove the legacy one-line sources.list created by debootstrap
		rm -f /etc/apt/sources.list
		cat >/etc/apt/sources.list.d/debian.sources <<EOF
		Types: deb
		URIs: $MIRROR
		Suites: $RELEASE $RELEASE-updates
		Components: main contrib non-free-firmware
		Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

		Types: deb
		URIs: http://security.debian.org/debian-security
		Suites: $RELEASE-security
		Components: main contrib non-free-firmware
		Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
		EOF
		apt-get update

		echo "==> Locale / time zone / keyboard"
		debconf-set-selections <<EOF
		keyboard-configuration keyboard-configuration/xkb-keymap select $KEYMAP
		keyboard-configuration keyboard-configuration/layoutcode string $KEYMAP
		keyboard-configuration keyboard-configuration/variantcode string $KEYVARIANT
		EOF
		apt_install locales tzdata keyboard-configuration console-setup
		grep -q "^$LOCALE " /etc/locale.gen || echo "$LOCALE UTF-8" >>/etc/locale.gen
		locale-gen
		update-locale LANG="$LOCALE"
		ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
		echo "$TIMEZONE" >/etc/timezone
		dpkg-reconfigure -f noninteractive tzdata
		cat >/etc/default/keyboard <<EOF
		XKBMODEL="pc105"
		XKBLAYOUT="$KEYMAP"
		XKBVARIANT="$KEYVARIANT"
		XKBOPTIONS=""
		BACKSPACE="guess"
		EOF

		echo "==> Kernel + ZFS"
		# Encryption: embed the key file in the initramfs, readable by root only.
		# Use conf.d drop-ins: initramfs.conf is a conffile of initramfs-tools-core,
		# creating it before the package is installed triggers a conffile prompt.
		if [ "$ENCRYPT" = 1 ]; then
			mkdir -p /etc/initramfs-tools/conf.d
			echo "UMASK=0077" >/etc/initramfs-tools/conf.d/umask.conf
			echo "FILES=$KEYFILE" >/etc/initramfs-tools/conf.d/zfs-key.conf
		fi
		apt_install linux-headers-amd64 linux-image-amd64 zfs-initramfs zfsutils-linux \
			dosfstools efibootmgr curl ca-certificates sudo systemd-timesyncd
		systemctl enable zfs.target zfs-import-cache zfs-mount zfs-import.target
		update-initramfs -u -k all
		if [ "$ENCRYPT" = 1 ]; then
			# grep -c reads the whole listing: grep -q would exit on the first match,
			# and the zstd decompressor would get SIGPIPE ("unmkinitramfs: zstd failed")
			for i in /boot/initrd.img-*; do
				[ "$(lsinitramfs "$i" | grep -c "^${KEYFILE#/}\$")" -gt 0 ] ||
					{ echo "ERROR: $KEYFILE missing from $i" >&2; exit 1; }
			done
		fi

		echo "==> ESP + ZFSBootMenu"
		curl -fsSL -o /root/zbm.efi "$ZBM_URL"
		# Mirror: nofail so the system still boots with a missing disk
		ESP_OPTS=defaults
		[ -z "$DISK2" ] || ESP_OPTS=defaults,nofail
		# The image with SSH contains private host keys: root only
		[ "$ZBM_SSH" = 0 ] || ESP_OPTS="$ESP_OPTS,umask=0077"

		# setup_esp <device> <mountpoint>: format, add to fstab, install ZBM
		setup_esp() {
			mkfs.vfat -F32 -n EFI "$1"
			mkdir -p "$2"
			echo "UUID=$(blkid -s UUID -o value "$1") $2 vfat $ESP_OPTS 0 0" >>/etc/fstab
			mount "$2"
			mkdir -p "$2/EFI/ZBM" "$2/EFI/BOOT"
			cp /root/zbm.efi "$2/EFI/ZBM/VMLINUZ.EFI"
			cp /root/zbm.efi "$2/EFI/ZBM/VMLINUZ-BACKUP.EFI"
			# Default path, used by the firmware when the boot entries are lost (e.g. VM without persistent NVRAM)
			cp /root/zbm.efi "$2/EFI/BOOT/BOOTX64.EFI"
		}

		# add_boot_entries <disk> <label>: -c prepends to BootOrder,
		# so the backup entry is created first and the main entry ends up before it
		add_boot_entries() {
			efibootmgr -q -c -d "$(readlink -f "$1")" -p 1 -L "$2 (Backup)" -l '\EFI\ZBM\VMLINUZ-BACKUP.EFI'
			efibootmgr -q -c -d "$(readlink -f "$1")" -p 1 -L "$2" -l '\EFI\ZBM\VMLINUZ.EFI'
		}

		setup_esp "$BOOT_DEVICE" /boot/efi
		[ -z "$DISK2" ] || setup_esp "$BOOT_DEVICE2" /boot/efi2
		rm -f /root/zbm.efi

		# Remove any existing ZFSBootMenu entries
		for n in $(efibootmgr | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\)\*\{0,1\} ZFSBootMenu.*/\1/p'); do
			efibootmgr -q -b "$n" -B || true
		done
		if [ -n "$DISK2" ]; then
			# Disk 2 first, so disk 1 ends up first in BootOrder
			add_boot_entries "$DISK2" "ZFSBootMenu disk2"
			add_boot_entries "$DISK" "ZFSBootMenu disk1"
		else
			add_boot_entries "$DISK" "ZFSBootMenu"
		fi
		efibootmgr

		# The official image is already in place: a failure here must not stop the installation
		if [ "$ZBM_SSH" = 1 ]; then
			echo "==> ZFSBootMenu image with SSH access"
			if sh /root/zbm-ssh-setup.sh; then
				touch /root/zbm-ssh.ok
			else
				echo "WARNING: ZFSBootMenu image with SSH not installed, keeping the official image" >&2
			fi
		fi

		echo "==> Users / services"
		if [ -n "$NEW_USER" ]; then
			useradd -m -s /bin/bash -G sudo,adm "$NEW_USER"
		fi
		if [ "$SSH" = 1 ]; then
			apt_install openssh-server
		fi

		# Network: static address on one interface, or DHCP on all wired interfaces.
		# Done last: systemd-resolved replaces /etc/resolv.conf (breaks DNS in the chroot).
		mkdir -p /etc/systemd/network
		if [ "$NET_MODE" = static ]; then
			cat >/etc/systemd/network/20-wired.network <<EOF
			[Match]
			Name=$NET_IFACE

			[Network]
			Address=$NET_ADDR
			Gateway=$NET_GW
			DNS=$NET_DNS
			EOF
		else
			cat >/etc/systemd/network/20-wired.network <<EOF
			[Match]
			Name=en* eth*

			[Network]
			DHCP=yes
			EOF
		fi
		apt_install systemd-resolved
		systemctl enable systemd-networkd systemd-resolved

		apt-get clean
	CHROOT
	chmod 700 "$MNT/root/zbm-chroot.sh"
}

configure_system() {
	step "Configuring the system in the chroot"
	write_chroot_files
	# stdin from /dev/null: with curl | sh, stdin is the script pipe, never let dpkg read it
	chroot "$MNT" /bin/sh /root/zbm-chroot.sh </dev/null

	# Passwords are passed through stdin: never written to disk
	printf 'root:%s\n' "$ROOT_PW" | chroot "$MNT" chpasswd
	if [ -n "$NEW_USER" ]; then
		printf '%s:%s\n' "$NEW_USER" "$USER_PW" | chroot "$MNT" chpasswd
	fi

	# Host key fingerprint of ZFSBootMenu; ZBM_SSH=failed if the image could not be built
	ZBM_FP=''
	if [ "$ZBM_SSH" = 1 ]; then
		if [ -f "$MNT/root/zbm-ssh.ok" ]; then
			ZBM_FP=$(chroot "$MNT" ssh-keygen -lf /etc/dropbear/ssh_host_ed25519_key.pub)
		else
			ZBM_SSH=failed
		fi
	fi
	rm -f "$MNT/root/zbm-chroot.sh" "$MNT/root/zbm-install.conf" "$MNT/root/zbm-ssh-setup.sh" "$MNT/root/zbm-ssh.ok"

	# SSH host key fingerprints (keys are generated by the openssh-server postinst)
	SSH_FP=''
	if [ "$SSH" = 1 ]; then
		for _k in "$MNT"/etc/ssh/ssh_host_*_key.pub; do
			[ -f "$_k" ] || continue
			SSH_FP="$SSH_FP$(chroot "$MNT" ssh-keygen -lf "${_k#"$MNT"}")
"
		done
		[ -n "$SSH_FP" ] || warn "No SSH host key found in $MNT/etc/ssh."
	fi

	step "ZFSBootMenu properties"
	zfs set org.zfsbootmenu:commandline="quiet loglevel=4" "$POOL/ROOT"
	if [ "$ENCRYPT" = 1 ]; then
		zfs set org.zfsbootmenu:keysource="$POOL/ROOT/debian" "$POOL"
	fi
	zpool get -H -o name,property,value bootfs "$POOL"
	zfs get -r -s local -H -o name,property,value \
		org.zfsbootmenu:commandline,org.zfsbootmenu:keysource "$POOL"
}

finish() {
	step "Finalizing"
	info "Creating recursive snapshot $POOL@install"
	zfs snapshot -r "$POOL@install"
	zfs list -t snapshot -r -o name,used,refer "$POOL"
	info "Unmounting $MNT"
	umount "$MNT/sys/firmware/efi/efivars" 2>/dev/null || true
	umount -n -R "$MNT"
	info "Exporting pool $POOL"
	zpool export "$POOL"

	printf '\n%sInstallation complete.%s\n' "$C_B$C_G" "$C_0"
	info "Initial snapshot: $POOL@install (recursive)"
	[ "$ENCRYPT" = 1 ] && info "The ZFS passphrase will be asked only once, by ZFSBootMenu."
	[ -n "$DISK2" ] && info "Mirror: ZFSBootMenu is on both ESPs (/boot/efi, /boot/efi2); update both when upgrading it."
	if [ -n "$SSH_FP" ]; then
		info "SSH host key fingerprints of $NEW_HOSTNAME:"
		printf '%s' "$SSH_FP" | while IFS= read -r _l; do info "  $_l"; done
	fi
	case $ZBM_SSH in
		1)
			_host=${NET_ADDR%/*}
			info "ZFSBootMenu over SSH: ssh -p $ZBM_SSH_PORT root@${_host:-<address>}, then run: zfsbootmenu"
			info "  Host key: $ZBM_FP"
			;;
		failed) warn "ZFSBootMenu has NO SSH access: building the image failed (see the messages above). The official image is installed." ;;
	esac
	[ "$SSH" = 1 ] && [ -z "$NEW_USER" ] && warn "SSH: root password login is refused by default."
	if ask_yn "Reboot now?" y; then
		reboot
	fi
}

main() {
	trap on_exit EXIT
	trap 'exit 130' INT TERM
	preflight
	questions
	prepare_live
	partition_disks
	create_pool
	bootstrap
	configure_system
	finish
}

main "$@"
