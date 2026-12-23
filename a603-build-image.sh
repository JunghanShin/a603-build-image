#!/bin/bash
# Build a Seeed A603 carrier board image for Jetson Orin NX.
# JetPack 6.2 (L4T 36.4.3), the newest JetPack 6 that Seeed supports on the A603 (603_jp62).
# The target name is jetson-orin-nano-devkit-super (Orin NX uses it too).
# The image also gets the JetPack 6.2 runtime and development packages (versions from
# jetpack-6.2.list, the same set as the a603-dev-env sysroot; see jetson-install-dev.sh),
# a default user, English locale and keyboard, and CAN (can0) up at boot,
# so the board is usable right after flashing.
#
# This script only generates images. It never writes the board, and by default it
# does not need the board connected: the board identity is passed as environment
# variables below, so the long USB session that caused write errors is avoided.
# Writing is done separately by a603-flash-image.sh with the same work directory.
#
# Usage:
#   a603-build-image.sh [-w DIR] [--force] [--with-board]
#     -w DIR        work directory for downloads, Linux_for_Tegra and images
#                   (default: WORK_DIR, else the current directory)
#     --force       delete existing images and generate again
#     --with-board  generate while reading the board in REC at 480 Mbps
#                   (use once to learn CHIP_SKU and RAMCODE_ID)
# The Seeed driver package 603_jp62.tar.gz must be in the work directory (see README).
# The full log is saved to build-image.log in the work directory.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET="jetson-orin-nano-devkit-super"
BSP_URL="https://developer.nvidia.com/downloads/embedded/l4t/r36_release_v4.3/release/Jetson_Linux_r36.4.3_aarch64.tbz2"
ROOTFS_URL="https://developer.nvidia.com/downloads/embedded/l4t/r36_release_v4.3/release/Tegra_Linux_Sample-Root-Filesystem_r36.4.3_aarch64.tbz2"
BSP_TBZ="Jetson_Linux_r36.4.3_aarch64.tbz2"
ROOTFS_TBZ="Tegra_Linux_Sample-Root-Filesystem_r36.4.3_aarch64.tbz2"

# Seeed A603 driver package for JetPack 6.2. It is shared from SharePoint, which does not
# allow a plain download, so it is placed in the work directory by hand.
# Set PATCH_SHA256 to the value Seeed publishes to check the file.
PATCH_TGZ="603_jp62.tar.gz"
PATCH_DIR="603_jp62"
PATCH_PAGE="https://wiki.seeedstudio.com/reComputer_A603_Flash_System/"
PATCH_SHA256="${PATCH_SHA256:-}"

# JetPack runtime. The NVIDIA r36.4 repository also has 6.2.1 (L4T 36.4.4, 36.4.7), so every
# version is pinned. The list is the same file a603-dev-env builds its sysroot from.
JETPACK_VERSION="6.2+b77"
PIN_LIST="${SCRIPT_DIR}/jetpack-6.2.list"
PIN_FILE_NAME="jetpack-6.2.pref"
DEV_SCRIPT="${SCRIPT_DIR}/jetson-install-dev.sh"

# Default user and system settings written into the image.
JETSON_USER="${JETSON_USER:-dev}"
JETSON_PASSWORD="${JETSON_PASSWORD:-roqkf}"
JETSON_HOSTNAME="${JETSON_HOSTNAME:-jetson-a603}"
JETSON_TIMEZONE="${JETSON_TIMEZONE:-Asia/Seoul}"

# CAN (can0) brought up at boot by can-setup.service. Change it later on the board in
# /etc/default/can-setup.
CAN_BITRATE="${CAN_BITRATE:-1000000}"

# Board identity for generating without the board. Override with environment variables.
# The values describe the module, not the carrier, so they are the Orin NX 16GB values
# read for holybro-build-image:
#   BOARDID, FAB, BOARDSKU, BOARDREV  /etc/nv_boot_control.conf TNSPEC 3767-303-0000-F.1-1-1
#   CHIP_SKU                          kernel log "Tegra Revision: A01 SKU: 211" (211 = 0xD3)
#   FUSELEVEL                         TNSPEC fuse level 1 = production
#   RAMCODE_ID                        flash.sh --no-flash in REC: "Ram code: 0x1"
# RAMCODE_ID comes from strap pins and is not visible on the running board. For another
# module, run once with --with-board and copy the values printed at the end of that run.
BOARDID="${BOARDID:-3767}"
FAB="${FAB:-303}"
BOARDSKU="${BOARDSKU:-0000}"
BOARDREV="${BOARDREV:-F.1}"
CHIP_SKU="${CHIP_SKU:-00:00:00:D3}"
FUSELEVEL="${FUSELEVEL:-fuselevel_production}"
RAMCODE_ID="${RAMCODE_ID:-00:00:00:01}"

WORK_DIR="${WORK_DIR:-$(pwd)}"
force=0
with_board=0
args=("$@")
while [[ $# -gt 0 ]]; do
	case "$1" in
		-w) WORK_DIR="${2:?-w needs a directory}"; shift ;;
		--force) force=1 ;;
		--with-board) with_board=1 ;;
		-h|--help) sed -n '2,23p' "$0"; exit 0 ;;
		*) echo "unknown option: $1" >&2; exit 2 ;;
	esac
	shift
done

mkdir -p "$WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
IMAGE_DIR="${WORK_DIR}/Linux_for_Tegra/tools/kernel_flash/images"
IMAGE="${IMAGE_DIR}/external/system.img"
LOG="${WORK_DIR}/build-image.log"

if [[ -f "$IMAGE" && "$force" -eq 0 ]]; then
	echo "Flash images are already in ${IMAGE_DIR}."
	echo "Run with --force to generate them again, or write them with:"
	echo "  a603-flash-image.sh -w ${WORK_DIR}"
	exit 0
fi

if [[ "$with_board" -eq 0 && ( -z "$CHIP_SKU" || -z "$RAMCODE_ID" ) ]]; then
	echo "CHIP_SKU or RAMCODE_ID is not set, so images cannot be generated without the board." >&2
	echo "Run once with the board in REC at 480 Mbps:  $0 -w ${WORK_DIR} --with-board" >&2
	echo "then set the printed values at the top of this script (or as environment variables)." >&2
	exit 1
fi

for f in "$PIN_LIST" "$DEV_SCRIPT"; do
	if [[ ! -f "$f" ]]; then
		echo "Missing ${f}. Keep it next to this script." >&2
		exit 1
	fi
done

# Check the Seeed package before anything long starts.
if [[ ! -f "${WORK_DIR}/${PATCH_TGZ}" && ! -d "${WORK_DIR}/${PATCH_DIR}/Linux_for_Tegra" ]]; then
	echo "Missing ${WORK_DIR}/${PATCH_TGZ} (Seeed A603 driver package for JetPack 6.2)." >&2
	echo "Download it from the JP6.2 row of ${PATCH_PAGE}" >&2
	echo "and put it in ${WORK_DIR}." >&2
	exit 1
fi

if [[ "$(id -u)" -ne 0 ]]; then
	exec sudo WORK_DIR="$WORK_DIR" BOARDID="$BOARDID" FAB="$FAB" BOARDSKU="$BOARDSKU" \
		BOARDREV="$BOARDREV" CHIP_SKU="$CHIP_SKU" FUSELEVEL="$FUSELEVEL" RAMCODE_ID="$RAMCODE_ID" \
		JETSON_USER="$JETSON_USER" JETSON_PASSWORD="$JETSON_PASSWORD" \
		JETSON_HOSTNAME="$JETSON_HOSTNAME" JETSON_TIMEZONE="$JETSON_TIMEZONE" \
		CAN_BITRATE="$CAN_BITRATE" PATCH_SHA256="$PATCH_SHA256" \
		bash "$0" "${args[@]}"
fi

exec > >(tee "$LOG") 2>&1
echo "Work directory: ${WORK_DIR}"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y wget tar bzip2 lbzip2 libxml2 python3 bc ca-certificates python-is-python3 \
	qemu-user-static binfmt-support
if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
	systemctl restart systemd-binfmt || true
fi

cd "$WORK_DIR"

download() {
	local url="$1"
	local out="$2"
	if [[ -f "$out" ]]; then
		echo "Already downloaded: $out"
		return 0
	fi
	echo "Downloading $out"
	wget -c --show-progress -O "${out}.part" "$url"
	mv "${out}.part" "$out"
}

# chroot into the aarch64 root filesystem through qemu-user-static.
ROOTFS="${WORK_DIR}/Linux_for_Tegra/rootfs"
added_qemu=0

in_rootfs() {
	chroot "$ROOTFS" /usr/bin/env DEBIAN_FRONTEND=noninteractive LC_ALL=C "$@"
}

enter_rootfs() {
	mount -t proc proc "${ROOTFS}/proc"
	mount -t sysfs sys "${ROOTFS}/sys"
	mount --bind /dev "${ROOTFS}/dev"
	mount --bind /dev/pts "${ROOTFS}/dev/pts"
	# Name resolution for apt. The image keeps its own resolv.conf (a systemd-resolved link).
	# A .a603 copy left by an interrupted run is the original, so keep it.
	if [[ -e "${ROOTFS}/etc/resolv.conf.a603" || -L "${ROOTFS}/etc/resolv.conf.a603" ]]; then
		rm -f "${ROOTFS}/etc/resolv.conf"
	elif [[ -e "${ROOTFS}/etc/resolv.conf" || -L "${ROOTFS}/etc/resolv.conf" ]]; then
		mv "${ROOTFS}/etc/resolv.conf" "${ROOTFS}/etc/resolv.conf.a603"
	fi
	if [[ -f /run/systemd/resolve/resolv.conf ]]; then
		cp /run/systemd/resolve/resolv.conf "${ROOTFS}/etc/resolv.conf"
	else
		cp -L /etc/resolv.conf "${ROOTFS}/etc/resolv.conf"
	fi
	# Keep package scripts from starting services inside the chroot.
	printf '#!/bin/sh\nexit 101\n' > "${ROOTFS}/usr/sbin/policy-rc.d"
	chmod +x "${ROOTFS}/usr/sbin/policy-rc.d"
	if [[ ! -e "${ROOTFS}/usr/bin/qemu-aarch64-static" ]]; then
		cp /usr/bin/qemu-aarch64-static "${ROOTFS}/usr/bin/"
		added_qemu=1
	fi
}

leave_rootfs() {
	local m
	for m in dev/pts dev sys proc; do
		if mountpoint -q "${ROOTFS}/${m}"; then
			umount -l "${ROOTFS}/${m}"
		fi
	done
	rm -f "${ROOTFS}/usr/sbin/policy-rc.d"
	if [[ -e "${ROOTFS}/etc/resolv.conf.a603" || -L "${ROOTFS}/etc/resolv.conf.a603" ]]; then
		rm -f "${ROOTFS}/etc/resolv.conf"
		mv "${ROOTFS}/etc/resolv.conf.a603" "${ROOTFS}/etc/resolv.conf"
	fi
	if [[ "$added_qemu" -eq 1 ]]; then
		rm -f "${ROOTFS}/usr/bin/qemu-aarch64-static"
		added_qemu=0
	fi
}

# Seeed A603 package: unpack once, then copy its Linux_for_Tegra over NVIDIA's.
# Seeed applies it before apply_binaries.sh, so this does the same.
apply_seeed_patch() {
	if [[ ! -d "${WORK_DIR}/${PATCH_DIR}/Linux_for_Tegra" ]]; then
		if [[ -n "$PATCH_SHA256" ]]; then
			echo "${PATCH_SHA256}  ${WORK_DIR}/${PATCH_TGZ}" | sha256sum -c -
		else
			echo "PATCH_SHA256 not set; ${PATCH_TGZ} sha256: $(sha256sum "${WORK_DIR}/${PATCH_TGZ}" | cut -d' ' -f1)"
		fi
		echo "Extracting ${PATCH_TGZ}"
		tar zxpf "${WORK_DIR}/${PATCH_TGZ}" -C "$WORK_DIR"
	fi
	if [[ ! -d "${WORK_DIR}/${PATCH_DIR}/Linux_for_Tegra" ]]; then
		echo "${PATCH_TGZ} did not unpack to ${PATCH_DIR}/Linux_for_Tegra. Its top level is:" >&2
		tar tzf "${WORK_DIR}/${PATCH_TGZ}" | cut -d/ -f1-2 | sort -u | head -20 >&2
		return 1
	fi
	cp -r "${WORK_DIR}/${PATCH_DIR}/Linux_for_Tegra/." "${WORK_DIR}/Linux_for_Tegra/"
	echo "Applied Seeed A603 package ${PATCH_DIR}"
}

install_jetpack_runtime() {
	local l4t_installed l4t_pinned
	l4t_installed="$(in_rootfs dpkg-query -W -f '${Version}' nvidia-l4t-core)"
	l4t_pinned="$(sed -n 's/^nvidia-l4t-core=//p' "$PIN_LIST")"
	if [[ "$l4t_installed" != "$l4t_pinned" ]]; then
		echo "L4T in the image is ${l4t_installed} but ${PIN_LIST} expects ${l4t_pinned}." >&2
		echo "The BSP and the JetPack version list do not match." >&2
		return 1
	fi

	local source_list="${ROOTFS}/etc/apt/sources.list.d/nvidia-l4t-apt-source.list"
	if [[ ! -f "$source_list" ]]; then
		echo "Missing ${source_list}; apply_binaries.sh did not install the NVIDIA apt source." >&2
		return 1
	fi
	sed -i 's/<SOC>/t234/g' "$source_list"

	# Pin every JetPack package, and keep all other L4T packages at the BSP version.
	# The pins stay in the image so a later apt upgrade does not move the board off this version.
	# apt ignores files in preferences.d unless they have no extension or end in .pref.
	{
		echo "# JetPack ${JETPACK_VERSION} on L4T ${l4t_pinned}, written by a603-build-image.sh."
		echo "# Delete this file to allow upgrades to a newer JetPack."
		echo
		grep -vE '^(#|$)' "$PIN_LIST" | awk -F= '{print "Package: "$1"\nPin: version "$2"\nPin-Priority: 1001\n"}'
		printf 'Package: nvidia-l4t-*\nPin: version %s\nPin-Priority: 1001\n' "$l4t_pinned"
	} > "${ROOTFS}/etc/apt/preferences.d/${PIN_FILE_NAME}"

	in_rootfs apt-get update
	in_rootfs apt-get install -y "nvidia-jetpack-runtime=${JETPACK_VERSION}"
	in_rootfs apt-get clean
	echo "Installed nvidia-jetpack-runtime $(in_rootfs dpkg-query -W -f '${Version}' nvidia-jetpack-runtime)"
}

# Development packages, the same set as the a603-dev-env sysroot, through the script
# that is also run by hand on boards flashed earlier.
install_jetpack_dev() {
	cp "$DEV_SCRIPT" "${ROOTFS}/tmp/jetson-install-dev.sh"
	in_rootfs JETPACK_VERSION="$JETPACK_VERSION" bash /tmp/jetson-install-dev.sh
	rm -f "${ROOTFS}/tmp/jetson-install-dev.sh"
}

# The board answers to <host name>.local on the same network, so it can be reached without its IP.
install_mdns() {
	in_rootfs apt-get update
	in_rootfs apt-get install -y avahi-daemon
	in_rootfs apt-get clean
	rm -rf "${ROOTFS}/var/lib/apt/lists/"*
}

configure_system() {
	in_rootfs locale-gen en_US.UTF-8
	echo "LANG=en_US.UTF-8" > "${ROOTFS}/etc/default/locale"
	cat > "${ROOTFS}/etc/default/keyboard" <<-'EOF'
		XKBMODEL="pc105"
		XKBLAYOUT="us"
		XKBVARIANT=""
		XKBOPTIONS=""
		BACKSPACE="guess"
	EOF
	if [[ ! -f "${ROOTFS}/usr/share/zoneinfo/${JETSON_TIMEZONE}" ]]; then
		echo "Unknown time zone: ${JETSON_TIMEZONE}" >&2
		return 1
	fi
	ln -sf "/usr/share/zoneinfo/${JETSON_TIMEZONE}" "${ROOTFS}/etc/localtime"
	echo "$JETSON_TIMEZONE" > "${ROOTFS}/etc/timezone"
	echo "Locale en_US.UTF-8, keyboard us, time zone ${JETSON_TIMEZONE}"
}

# CAN (can0) up at boot. The A603 has the CAN transceiver on board, but the module's CAN pins
# are not muxed to CAN after boot. Seeed's procedure writes the pinmux registers with devmem2,
# loads mttcan and sets the bitrate by hand, and all of it is lost on reboot.
# can-setup.service does the same at every boot; can-setup changes the setting.
install_can_setup() {
	in_rootfs apt-get update
	in_rootfs apt-get install -y devmem2 can-utils
	in_rootfs apt-get clean
	rm -rf "${ROOTFS}/var/lib/apt/lists/"*

	cat > "${ROOTFS}/etc/default/can-setup" <<EOF
# CAN at boot (can-setup.service). Change it with: sudo can-setup on|off|bitrate N
ENABLE=on
IFACE=can0
BITRATE=${CAN_BITRATE}
# Restart after bus-off, in ms (0 = stay off until brought down and up again).
RESTART_MS=100
# Orin NX pinmux for can0 (Seeed A603 wiki): register=value
PINMUX="0x0c303010=0xc400 0x0c303018=0xc458"
EOF
	cat > "${ROOTFS}/usr/local/sbin/can-setup" <<'EOF'
#!/bin/bash
# CAN at boot on the Seeed A603. The setting is kept in /etc/default/can-setup.
#   can-setup                  show the current state
#   sudo can-setup on          bring CAN up now and at every boot
#   sudo can-setup off         bring CAN down now and at boot
#   sudo can-setup bitrate N   change the bitrate (e.g. 500000, 1000000) and apply it
#   can-setup --apply          apply the saved setting (can-setup.service at boot)
set -euo pipefail

CONF=/etc/default/can-setup
ENABLE=on
IFACE=can0
BITRATE=1000000
RESTART_MS=100
PINMUX=""
[[ -f "$CONF" ]] && . "$CONF"

need_root() {
	if [[ "$(id -u)" -ne 0 ]]; then
		echo "Run as root: sudo can-setup $*" >&2
		exit 1
	fi
}

up() {
	local reg i
	for reg in $PINMUX; do
		devmem2 "${reg%%=*}" w "${reg#*=}" > /dev/null
	done
	modprobe can
	modprobe can_raw
	modprobe mttcan
	for i in $(seq 1 20); do
		[[ -e "/sys/class/net/${IFACE}" ]] && break
		sleep 0.5
	done
	[[ -e "/sys/class/net/${IFACE}" ]] || { echo "${IFACE} not found after loading mttcan" >&2; exit 1; }
	ip link set "$IFACE" down
	ip link set "$IFACE" type can bitrate "$BITRATE" restart-ms "$RESTART_MS"
	ip link set "$IFACE" up
}

down() {
	if [[ -e "/sys/class/net/${IFACE}" ]]; then
		ip link set "$IFACE" down
	fi
}

show() {
	if [[ -e "/sys/class/net/${IFACE}" ]]; then
		ip -details link show "$IFACE" | sed -n '1p;/can state/p;/bitrate/p'
	else
		echo "${IFACE}: not present (mttcan not loaded)"
	fi
	echo "saved setting: ENABLE=${ENABLE} BITRATE=${BITRATE} (${CONF})"
}

save() {
	sed -i "s/^$1=.*/$1=$2/" "$CONF"
}

case "${1:-}" in
	"") show ;;
	--apply)
		if [[ "$ENABLE" == on ]]; then up; else down; fi
		;;
	on)
		need_root on
		save ENABLE on
		up
		show
		;;
	off)
		need_root off
		save ENABLE off
		down
		show
		;;
	bitrate)
		need_root bitrate
		[[ "${2:-}" =~ ^[0-9]+$ ]] || { echo "usage: can-setup bitrate N" >&2; exit 2; }
		save BITRATE "$2"
		BITRATE="$2"
		if [[ "$ENABLE" == on ]]; then up; fi
		show
		;;
	*)
		echo "usage: can-setup [on|off|bitrate N]" >&2
		exit 2
		;;
esac
EOF
	chmod 755 "${ROOTFS}/usr/local/sbin/can-setup"
	cat > "${ROOTFS}/etc/systemd/system/can-setup.service" <<'EOF'
[Unit]
Description=CAN at boot on the Seeed A603 (can-setup)
After=systemd-modules-load.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/can-setup --apply

[Install]
WantedBy=multi-user.target
EOF
	mkdir -p "${ROOTFS}/etc/systemd/system/multi-user.target.wants"
	ln -sf /etc/systemd/system/can-setup.service \
		"${ROOTFS}/etc/systemd/system/multi-user.target.wants/can-setup.service"
	echo "CAN ${CAN_BITRATE} bit/s on can0 at boot (can-setup on|off|bitrate N)"
}

create_default_user() {
	if grep -q "^${JETSON_USER}:" "${ROOTFS}/etc/passwd"; then
		# apply_binaries.sh (nv_customize_rootfs.sh) links default.target to nv-oem-config.target
		# again on every run when it is missing, so a rerun brings back the first-boot setup.
		# Redo the bypass that l4t_create_default_user.sh does.
		rm -f "${ROOTFS}/etc/systemd/system/default.target"
		touch "${ROOTFS}/etc/nv/nvautoconfig"
		# The host name is written when the user is created, so apply a changed one here.
		echo "$JETSON_HOSTNAME" > "${ROOTFS}/etc/hostname"
		sed -i '/^127\.0\.1\.1[[:space:]]/d' "${ROOTFS}/etc/hosts"
		printf '127.0.1.1\t%s\n' "$JETSON_HOSTNAME" >> "${ROOTFS}/etc/hosts"
		echo "User ${JETSON_USER} already exists in the image; keeping it and skipping first-boot setup."
		return 0
	fi
	./tools/l4t_create_default_user.sh -u "$JETSON_USER" -p "$JETSON_PASSWORD" \
		-n "$JETSON_HOSTNAME" -a --accept-license
	echo "User ${JETSON_USER}, host name ${JETSON_HOSTNAME}, automatic login"
}

download "$BSP_URL" "$BSP_TBZ"
download "$ROOTFS_URL" "$ROOTFS_TBZ"

if [[ ! -x Linux_for_Tegra/flash.sh ]]; then
	echo "Extracting ${BSP_TBZ}"
	tar xf "$BSP_TBZ"
fi

if [[ ! -d Linux_for_Tegra/rootfs/etc ]]; then
	echo "Extracting root filesystem"
	tar xpf "$ROOTFS_TBZ" -C Linux_for_Tegra/rootfs/
fi

apply_seeed_patch
cd Linux_for_Tegra
./tools/l4t_flash_prerequisites.sh
./apply_binaries.sh

trap leave_rootfs EXIT
enter_rootfs
install_jetpack_runtime
install_jetpack_dev
configure_system
install_mdns
install_can_setup
leave_rootfs
trap - EXIT
create_default_user
if [[ -e "${ROOTFS}/etc/systemd/system/default.target" ]]; then
	echo "First-boot setup (oem-config) is still enabled in the image: ${ROOTFS}/etc/systemd/system/default.target" >&2
	exit 1
fi

if [[ "$force" -eq 1 ]]; then
	rm -rf "$IMAGE_DIR"
fi

if [[ "$with_board" -eq 1 ]]; then
	apx_speed=""
	for vendor in /sys/bus/usb/devices/*/idVendor; do
		[[ -f "$vendor" ]] || continue
		[[ "$(cat "$vendor")" == "0955" ]] || continue
		dir="$(dirname "$vendor")"
		prod="$(cat "${dir}/idProduct")"
		case "$prod" in
			7323|7423|7523|7623)
				apx_speed="$(cat "${dir}/speed")"
				echo "Found NVIDIA APX 0955:${prod} at $(basename "$dir") speed=${apx_speed}"
				break
				;;
		esac
	done
	if [[ "$apx_speed" != "480" ]]; then
		echo "--with-board needs the board in REC at 480 Mbps. Connect it and run again." >&2
		lsusb -t || true
		exit 1
	fi
	echo 2048 > /sys/module/usbcore/parameters/usbfs_memory_mb
	echo -1 > /sys/module/usbcore/parameters/autosuspend
	# The identity values reach this point as environment variables, and flash.sh uses them
	# instead of reading the board when they are set.
	unset BOARDID FAB BOARDSKU BOARDREV CHIP_SKU FUSELEVEL RAMCODE_ID RAMCODE
else
	# flash.sh takes RAMCODE as a decimal number made from the RAMCODE_ID bits.
	# RAMCODE_ID must not reach flash.sh: it wins over RAMCODE and is passed on as is,
	# and tegraflash then fails on int('00:00:00:01').
	RAMCODE="$(echo "ibase=2; ${RAMCODE_ID//:/}" | bc)"
	echo "Generating without the board: BOARDID=${BOARDID} FAB=${FAB} BOARDSKU=${BOARDSKU}" \
		"BOARDREV=${BOARDREV} CHIP_SKU=${CHIP_SKU} FUSELEVEL=${FUSELEVEL}" \
		"RAMCODE_ID=${RAMCODE_ID} RAMCODE=${RAMCODE}"
	unset RAMCODE_ID
	export BOARDID FAB BOARDSKU BOARDREV CHIP_SKU FUSELEVEL RAMCODE
fi

./tools/kernel_flash/l4t_initrd_flash.sh \
	--no-flash \
	--external-device nvme0n1p1 \
	-c tools/kernel_flash/flash_l4t_t234_nvme.xml \
	-p "-c bootloader/generic/cfg/flash_t234_qspi.xml" \
	--showlogs \
	--network usb0 \
	"$TARGET" \
	internal

if [[ ! -f "$IMAGE" ]]; then
	echo "Image generation finished but ${IMAGE} is missing. Check ${LOG}." >&2
	exit 1
fi

if [[ "$with_board" -eq 1 ]]; then
	echo
	# The board read leaves cvm.bin (EEPROM) and chip_info.bin_bak (chip) in bootloader/.
	echo "Board identity read during this run. Put RAMCODE_ID (and any value that differs) at the top of this script:"
	cd bootloader
	if [[ -f cvm.bin && -f chip_info.bin_bak ]]; then
		echo "  BOARDID=$(./chkbdinfo -i cvm.bin)"
		echo "  FAB=$(./chkbdinfo -f cvm.bin)"
		echo "  BOARDSKU=$(./chkbdinfo -k cvm.bin)"
		echo "  BOARDREV=$(./chkbdinfo -r cvm.bin)"
		echo "  CHIP_SKU=$(./chkbdinfo -C chip_info.bin_bak)"
		echo "  RAMCODE_ID=$(./chkbdinfo -R chip_info.bin_bak)"
	else
		echo "  cvm.bin or chip_info.bin_bak is missing in $(pwd). Check ${LOG}." >&2
	fi
fi

echo
echo "Images are ready. Turn the board off, short W7 pin 3 (FORCE_RECOVERY) to pin 4 (GND), power it on until lsusb -t shows 480 Mbps, then run:"
echo "  a603-flash-image.sh -w ${WORK_DIR}"
