# Runs in the build VM: musl, compiler builtins and BusyBox for soft-float rv32.
set -euo pipefail
cd ~/src
SYS=$HOME/src/sysroot
for p in musl:tar.gz crt:tar.xz busybox:tar.bz2; do
  d=${p%%:*}; [ -d $d ] || { mkdir $d && tar xf $d.${p#*:} -C $d --strip-components=1; }
done
until [ -d headers/include/asm ]; do sleep 1; done
mkdir -p $SYS/lib $SYS/bin
ARCHF="-march=rv32ima_zicsr_zifencei -mabi=ilp32 -mstrict-align"
cd musl
CC="riscv64-linux-gnu-gcc $ARCHF" AR=riscv64-linux-gnu-ar RANLIB=riscv64-linux-gnu-ranlib LIBCC=$SYS/lib/librt32.a \
  ./configure --target=riscv32-linux-musl --prefix=$SYS --disable-shared >/dev/null
make -s install-headers
cp -r ../headers/include/{linux,asm,asm-generic,mtd} $SYS/include/ 2>/dev/null || true
mkdir -p ../crt-obj && cd ../crt/lib/builtins
# clang, because long double support here needs __int128, which gcc lacks on rv32
ls *.c | grep -v -E 'xf|bf|atomic|gcc_personality|emutls|enable_exec|eprintf|cpu_model|apple|trampoline|clear_cache' | xargs -P4 -I{} sh -c \
  "clang -target riscv32-linux-musl $ARCHF -fforce-enable-int128 -O2 -fno-pie -nostdlibinc -isystem $SYS/include -c {} -o ~/src/crt-obj/{}.o 2>/dev/null || echo skipped {}" | tr '\n' ' '
rm -f $SYS/lib/librt32.a; riscv64-linux-gnu-ar rcs $SYS/lib/librt32.a ~/src/crt-obj/*.o
cd ~/src/musl && make -s -j4 >/dev/null && make -s install-libs >/dev/null
cat > $SYS/rv32.specs <<SPEC
%rename cpp_options old_cpp_options

*cpp_options:
-nostdinc -isystem $SYS/include -isystem include%s %(old_cpp_options)

*cc1:
%(cc1_cpu) -nostdinc -isystem $SYS/include -isystem include%s

*link_libgcc:
-L$SYS/lib

*libgcc:
-lrt32

*startfile:
$SYS/lib/crt1.o $SYS/lib/crti.o

*endfile:
$SYS/lib/crtn.o

*lib:
--start-group -lc -lrt32 --end-group

*link:
-m elf32lriscv -static -nostdlib -L$SYS/lib

SPEC
cat > $SYS/bin/rvcc <<CC
#!/bin/sh
exec riscv64-linux-gnu-gcc -specs $SYS/rv32.specs $ARCHF -fno-pie -no-pie -static "\$@"
CC
chmod +x $SYS/bin/rvcc
printf '#include <stdio.h>\nint main(void){printf("%%lld %%.3f\\n", 10000000000LL/7, 22/7.0);}' > /tmp/h.c
$SYS/bin/rvcc -O2 /tmp/h.c -o ~/src/hello && file ~/src/hello 2>/dev/null || true
cd ~/src/busybox
make -s defconfig >/dev/null 2>&1
for o in TC FEATURE_LS_COLOR_IS_DEFAULT SHA1_HWACCEL SHA256_HWACCEL FEATURE_SHADOWPASSWDS FEATURE_WTMP FEATURE_UTMP NSENTER UNSHARE SETPRIV SEEDRNG HWCLOCK RTCWAKE ADJTIMEX I2CGET I2CSET I2CDUMP I2CDETECT I2CTRANSFER UBIATTACH UBIDETACH UBIMKVOL UBIRMVOL UBIRSVOL UBIUPDATEVOL UBIRENAME NANDWRITE NANDDUMP FLASHCP FLASH_LOCK FLASH_UNLOCK FLASH_ERASEALL FBSET FBSPLASH; do sed -i "s/^CONFIG_$o=y/# CONFIG_$o is not set/" .config; done
sed -i 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/; s/^CONFIG_FEATURE_EDITING_ASK_TERMINAL=y/# CONFIG_FEATURE_EDITING_ASK_TERMINAL is not set/' .config
sed -i 's/^# CONFIG_\(FEATURE_PREFER_APPLETS\|FEATURE_SH_STANDALONE\|FEATURE_SH_NOFORK\) is not set/CONFIG_\1=y/; s|^CONFIG_BUSYBOX_EXEC_PATH=.*|CONFIG_BUSYBOX_EXEC_PATH="/bin/busybox"|' .config
yes '' | make -s oldconfig >/dev/null 2>&1 || true
make -s -j4 CC=$SYS/bin/rvcc AR=riscv64-linux-gnu-ar STRIP=riscv64-linux-gnu-strip OBJCOPY=riscv64-linux-gnu-objcopy SKIP_STRIP=n busybox 2>&1 | grep -v -i warning | tail -20
ls -l busybox; riscv64-linux-gnu-readelf -hl busybox | grep -E 'Class|Entry|LOAD|Flags'
