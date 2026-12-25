# Runs in the build VM: structure layout of the kernel that was just built, as "name value" lines.
set -euo pipefail
cd ~/src/linux
cp ~/guest/layout.c init/layout.c
make -s ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- init/layout.s
mkdir -p ~/out
{ sed -n 's/.*->\([a-z_]*\) \([0-9]*\) .*/\1 \2/p' init/layout.s
  for s in init_task mem_map init_mm swapper_pg_dir linux_banner jiffies_64; do awk -v s=$s '$3 == s { print s, strtonum("0x" $1) }' System.map; done; } > ~/out/layout
rm init/layout.c init/layout.s
cat ~/out/layout | wc -l
