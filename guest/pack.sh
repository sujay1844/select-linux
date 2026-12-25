# Runs in the build VM: root filesystem and device tree, then everything the database needs into ~/out.
set -euo pipefail
cd ~/src && mkdir -p ~/out
cat > rootfs.list <<LIST
dir /dev 755 0 0
nod /dev/console 600 0 0 c 5 1
dir /proc 755 0 0
dir /sys 755 0 0
dir /tmp 1777 0 0
dir /root 700 0 0
dir /etc 755 0 0
dir /bin 755 0 0
file /init $HOME/guest/init 755 0 0
file /etc/motd $HOME/guest/motd 644 0 0
file /bin/busybox $HOME/src/busybox/busybox 755 0 0
slink /bin/sh busybox 777 0 0
LIST
[ -x linux/usr/gen_init_cpio ] || gcc -O2 -o linux/usr/gen_init_cpio linux/usr/gen_init_cpio.c
linux/usr/gen_init_cpio -t 0 rootfs.list > ~/out/initrd
sed "s/INITRD_END/$(printf '0x%x' $((0x81000000 + $(stat -c %s ~/out/initrd))))/; s/BOOTARGS/${BOOTARGS:-}/" ~/guest/machine.dts | dtc -q -I dts -O dtb -o ~/out/machine.dtb
cp linux/arch/riscv/boot/Image ~/out/kernel
cp linux/System.map ~/out/System.map
ls -l ~/out
