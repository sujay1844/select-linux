# Runs in the build VM: tiny rv32 kernel, plus the headers musl and BusyBox need.
set -euo pipefail
cd ~/src
[ -d linux ] || { mkdir linux && tar xf linux.tar.xz -C linux --strip-components=1; }
cd linux
M="make -s ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- KBUILD_BUILD_USER=select KBUILD_BUILD_HOST=linux"
$M tinyconfig
scripts/kconfig/merge_config.sh -m .config ~/kernel.config >/dev/null
$M olddefconfig
while IFS= read -r want; do                    # say so if Kconfig dropped anything
  case $want in *=n) grep -q "^${want%=n}=" .config && echo "still set: ${want%=n}" ;; *) grep -qxF "$want" .config || echo "dropped: $want" ;; esac
done < ~/kernel.config
$M INSTALL_HDR_PATH=$HOME/src/headers headers_install
$M -j4 Image dtbs_check=no 2>&1 | tail -20
riscv64-linux-gnu-size vmlinux; ls -l arch/riscv/boot/Image
