#!/usr/bin/env bash
# Boot a disposable systemd VM and verify both the SageFS /tmp mount and the
# tmpfs fallback across real reboots. This uses the host kernel with a cloud
# image root filesystem, so the module under test matches the running kernel.
set -euo pipefail

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cache=${SAGEFS_VM_CACHE:-"$HOME/.cache/sagefs-test"}
image_url=${SAGEFS_VM_IMAGE_URL:-https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img}
image="$cache/$(basename "$image_url")"
base_raw="$cache/sagefs-systemd-base.raw"
kver=$(uname -r)
kernel="/boot/vmlinuz-$kver"
initrd="$cache/initrd-$kver-sagefs.img"
disk="$cache/sagefs-systemd-disk.qcow2"
seed_dir="$cache/sagefs-systemd-seed"
http_port=${SAGEFS_VM_HTTP_PORT:-18080}
http_pid=
key="$cache/sagefs-systemd-key"
log="$cache/sagefs-systemd-vm.log"
port=${SAGEFS_VM_PORT:-2222}
use_packages=${SAGEFS_VM_USE_PACKAGES:-0}
qemu_pid=

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

cleanup() {
	if [ -n "$qemu_pid" ] && kill -0 "$qemu_pid" 2>/dev/null; then
		kill "$qemu_pid" 2>/dev/null || true
		wait "$qemu_pid" 2>/dev/null || true
	fi
	if [ -n "$http_pid" ] && kill -0 "$http_pid" 2>/dev/null; then
		kill "$http_pid" 2>/dev/null || true
		wait "$http_pid" 2>/dev/null || true
	fi
}
trap cleanup EXIT

ssh_opts=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	  -o ConnectTimeout=3 -o BatchMode=yes)
ssh_run() {
	ssh "${ssh_opts[@]}" -i "$key" -p "$port" ubuntu@127.0.0.1 "$@"
}
scp_to() {
	scp "${ssh_opts[@]}" -i "$key" -P "$port" "$@" ubuntu@127.0.0.1:/home/ubuntu/
}
wait_ssh() {
	local i
	for i in $(seq 1 60); do
		if ssh_run true >/dev/null 2>&1; then
			return 0
		fi
		if [ -n "$qemu_pid" ] && ! kill -0 "$qemu_pid" 2>/dev/null; then
			return 1
		fi
		sleep 2
	done
	return 1
}
start_vm() {
	local tries=0

	while [ "$tries" -lt 2 ]; do
		tries=$((tries + 1))
		qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m 2048 \
			-kernel "$kernel" -initrd "$initrd" \
			-append "root=/dev/vda1 ro console=ttyS0 panic=-1 ds=nocloud;s=http://10.0.2.2:$http_port/" \
			-drive "file=$disk,format=qcow2,if=virtio" \
			-netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" \
			-device virtio-net-pci,netdev=n0 \
			-nographic -no-reboot >"$log" 2>&1 &
		qemu_pid=$!
		if wait_ssh; then
			return 0
		fi
		kill "$qemu_pid" 2>/dev/null || true
		wait "$qemu_pid" 2>/dev/null || true
		qemu_pid=
		say "boot did not reach SSH, retrying"
	done
	die "timed out waiting for SSH; see $log"
}
wait_vm_exit() {
	local i
	for i in $(seq 1 60); do
		if ! kill -0 "$qemu_pid" 2>/dev/null; then
			wait "$qemu_pid" 2>/dev/null || true
			qemu_pid=
			return 0
		fi
		sleep 2
	done
	die "VM did not shut down; see $log"
}
reboot_vm() {
	ssh_run 'sudo systemctl reboot' >/dev/null 2>&1 || true
	wait_vm_exit
	start_vm
}

command -v qemu-system-x86_64 >/dev/null || die "qemu-system-x86_64 is required"
command -v qemu-img >/dev/null || die "qemu-img is required"
command -v debugfs >/dev/null || die "debugfs is required"
command -v sfdisk >/dev/null || die "sfdisk is required"
command -v python3 >/dev/null || die "python3 is required"
command -v ssh-keygen >/dev/null || die "ssh-keygen is required"
command -v dracut >/dev/null || die "dracut is required"
if [ "$use_packages" = 1 ]; then
	command -v dpkg-buildpackage >/dev/null || die "dpkg-buildpackage is required"
fi
[ -r "$kernel" ] || die "cannot read $kernel"
[ -e /dev/kvm ] || die "/dev/kvm is required"

mkdir -p "$cache"
chmod 700 "$cache"

if [ ! -s "$image" ]; then
	say "downloading $image_url"
	curl -L --fail --progress-bar -o "$image.part" "$image_url"
	mv "$image.part" "$image"
fi

if [ ! -f "$initrd" ] || [ "$kernel" -nt "$initrd" ]; then
	say "building a host-kernel initramfs"
	dracut --force --kver "$kver" --no-hostonly --no-hostonly-cmdline \
		--add-drivers 'virtio_blk virtio_pci virtio_net virtio_scsi ext4 isofs sr_mod' \
		"$initrd" >/dev/null 2>&1 || true
	[ -s "$initrd" ] || die "dracut did not create $initrd"
fi

if [ ! -s "$base_raw" ]; then
	say "converting the cloud image to raw"
	qemu-img convert -O raw "$image" "$base_raw.part"
	mv "$base_raw.part" "$base_raw"
fi

if [ ! -f "$base_raw.fstab-fixed" ]; then
	say "removing the cloud image's /boot/efi mount"
	read -r start sectors <<<"$(sfdisk -d "$base_raw" |
		sed -n 's/^[^:]*1 : start= *\([0-9]*\), size= *\([0-9]*\).*/\1 \2/p')"
	[ -n "$start" ] && [ -n "$sectors" ] || die "cannot find root partition in $base_raw"
	root_part="$cache/sagefs-systemd-root.part"
	fstab="$cache/sagefs-systemd-fstab"
	dd if="$base_raw" of="$root_part" bs=512 skip="$start" \
		count="$sectors" status=none
	debugfs -R "dump /etc/fstab $fstab" "$root_part" >/dev/null 2>&1 ||
		die "cannot extract /etc/fstab from the cloud image"
	sed -i '\#/boot/efi#d' "$fstab"
	debugfs -w -R "rm /etc/fstab" "$root_part" >/dev/null 2>&1
	debugfs -w -R "write $fstab /etc/fstab" "$root_part" >/dev/null 2>&1
	debugfs -w -R "set_inode_field /etc/fstab mode 0100644" "$root_part" >/dev/null 2>&1
	debugfs -w -R "set_inode_field /etc/fstab uid 0" "$root_part" >/dev/null 2>&1
	debugfs -w -R "set_inode_field /etc/fstab gid 0" "$root_part" >/dev/null 2>&1
	dd if="$root_part" of="$base_raw" bs=512 seek="$start" \
		conv=notrunc status=none
	rm -f "$root_part" "$fstab"
	touch "$base_raw.fstab-fixed"
fi

if [ ! -f "$key" ]; then
	ssh-keygen -q -t ed25519 -N '' -f "$key"
fi
pub=$(cat "$key.pub")
cat >"$cache/sagefs-systemd-meta-data" <<META
instance-id: sagefs-systemd-test
local-hostname: sagefs-systemd-test
META
cat >"$cache/sagefs-systemd-user-data" <<USER
#cloud-config
users:
  - default
ssh_authorized_keys:
  - $pub
ssh_pwauth: false
USER
rm -rf "$seed_dir"
	mkdir -p "$seed_dir"
	mv "$cache/sagefs-systemd-user-data" "$seed_dir/user-data"
	mv "$cache/sagefs-systemd-meta-data" "$seed_dir/meta-data"
	python3 -m http.server "$http_port" --bind 127.0.0.1 \
		--directory "$seed_dir" >/dev/null 2>&1 &
	http_pid=$!

rm -f "$disk"
qemu-img create -q -f qcow2 -F raw -b "$base_raw" "$disk" 20G

say "building sagefs.ko for $kver"
make -C "$repo_root/src/kernel" CC="${CC:-clang}" LD="${LD:-ld.lld}" \
	-j"$(nproc)" >/dev/null
[ -s "$repo_root/src/kernel/sagefs.ko" ] || die "sagefs.ko was not built"

if [ "$use_packages" = 1 ]; then
	command -v dpkg-parsechangelog >/dev/null || die "dpkg-parsechangelog is required"
	version=$(dpkg-parsechangelog -l "$repo_root/debian/changelog" -SVersion)
	upstream_version=${version%-*}
	say "building Debian packages"
	(cd "$repo_root" && dpkg-buildpackage -b -us -uc >/dev/null 2>&1) ||
		die "dpkg-buildpackage failed"
	deb_dkms="$repo_root/../sagefs-dkms_${version}_all.deb"
	deb_tmp="$repo_root/../sagefs-tmp_${version}_all.deb"
	[ -s "$deb_dkms" ] && [ -s "$deb_tmp" ] || die "Debian packages were not built"
fi

say "booting disposable systemd VM"
start_vm

say "installing module and unit"
scp_to "$repo_root/src/kernel/sagefs.ko" >/dev/null
if [ "$use_packages" = 1 ]; then
	scp_to "$deb_dkms" "$deb_tmp" >/dev/null
	ssh_run "set -e
		echo 'installing Debian packages'
		sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y \\
			/home/ubuntu/$(basename "$deb_dkms") \\
			/home/ubuntu/$(basename "$deb_tmp") >/dev/null 2>&1 || \\
		{ echo 'retrying package install after apt update'; \\
		  sudo apt-get update >/dev/null 2>&1; \\
		  sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y \\
			/home/ubuntu/$(basename "$deb_dkms") \\
			/home/ubuntu/$(basename "$deb_tmp") >/dev/null; }
		echo 'package install: ok'
		test -f /usr/src/sagefs-$upstream_version/dkms.conf
		echo 'package source: ok'
		test -x /usr/sbin/sagefs-tmp
		test -f /usr/lib/systemd/system/sagefs-tmp.service
		echo 'package files: ok'
		sudo mkdir -p /lib/modules/$kver/extra
		sudo cp /home/ubuntu/sagefs.ko /lib/modules/$kver/extra/sagefs.ko
		sudo depmod -a $kver 2>/dev/null || true
		sudo sed -i '/\\/boot\\/efi/d' /etc/fstab
		sudo systemctl mask tmp.mount >/dev/null 2>&1 || true
		sudo systemctl mask multipathd.service >/dev/null 2>&1 || true
		sudo systemctl enable sagefs-tmp.service >/dev/null
		echo 'package unit enabled: ok'"
else
	scp_to "$repo_root/contrib/systemd/sagefs-tmp" \
		"$repo_root/contrib/systemd/sagefs-tmp.service" >/dev/null
	ssh_run "set -e
		sudo mkdir -p /lib/modules/$kver/extra
		sudo cp /home/ubuntu/sagefs.ko /lib/modules/$kver/extra/sagefs.ko
		sudo depmod -a $kver 2>/dev/null || true
		sudo install -m 0755 /home/ubuntu/sagefs-tmp /usr/sbin/sagefs-tmp
		sudo install -m 0644 /home/ubuntu/sagefs-tmp.service /etc/systemd/system/
		sudo sed -i '/\\/boot\\/efi/d' /etc/fstab
		sudo systemctl mask tmp.mount >/dev/null 2>&1 || true
		sudo systemctl mask multipathd.service >/dev/null 2>&1 || true
		sudo systemctl enable sagefs-tmp.service >/dev/null" >/dev/null
fi

say "rebooting into SageFS"
reboot_vm
fstype=$(ssh_run 'findmnt -no FSTYPE /tmp')
[ "$fstype" = "sagefs" ] || die "expected SageFS /tmp, got '$fstype'"
ssh_run 'set -e
	systemctl is-active --quiet sagefs-tmp.service
	lsmod | grep -q "^sagefs "
	echo boot-data > /tmp/sagefs-systemd-test
	cat /tmp/sagefs-systemd-test' >/dev/null
say "PASS: real systemd boot mounted SageFS at /tmp"

say "rebooting with the module unavailable"
ssh_run "set -e
	sudo mv /lib/modules/$kver/extra/sagefs.ko \
		/lib/modules/$kver/extra/sagefs.ko.disabled
	sudo depmod -a $kver 2>/dev/null || true" >/dev/null
reboot_vm
fstype=$(ssh_run 'findmnt -no FSTYPE /tmp')
[ "$fstype" = "tmpfs" ] || die "expected tmpfs fallback, got '$fstype'"
ssh_run 'set -e
	systemctl is-active --quiet sagefs-tmp.service
	! lsmod | grep -q "^sagefs "
	journalctl -b -u sagefs-tmp.service | grep -q "falling back to tmpfs"' >/dev/null
say "PASS: real systemd fallback mounted tmpfs at /tmp"

if [ "$use_packages" = 1 ]; then
	say "removing Debian packages"
	ssh_run "set -e
		sudo env DEBIAN_FRONTEND=noninteractive apt-get remove -y \
			sagefs-tmp sagefs-dkms >/dev/null
		! test -e /usr/sbin/sagefs-tmp
		! test -e /usr/lib/systemd/system/sagefs-tmp.service
		! test -e /etc/systemd/system/local-fs.target.wants/sagefs-tmp.service
		! test -e /usr/src/sagefs-$upstream_version" >/dev/null
	say "PASS: package removal cleaned up the unit and source"
fi

say "logs: $log"
