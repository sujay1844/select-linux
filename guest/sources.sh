# Download, check and unpack everything that goes into the guest.
set -euo pipefail
mkdir -p ~/src && cd ~/src
while read -r name sum url; do
  file=${url##*/}
  [ -e "$file" ] || { curl -fsSL --retry 5 --retry-all-errors -o "$file.part" "$url" && mv "$file.part" "$file"; }
  echo "$sum  $file" | sha256sum -c
  [ -d "$name" ] || { mkdir "$name.part" && tar xf "$file" -C "$name.part" --strip-components=1 && mv "$name.part" "$name"; }
done <<LIST
linux 392e4f76ff9c70efabf4dc6d35ed340934b8b8c58e1c02fe8e19c53d842d37d5 https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.123.tar.xz
busybox 3311dff32e746499f4df0d5df04d7eb396382d7e108bb9250e7b519b837043a4 https://busybox.net/downloads/busybox-1.37.0.tar.bz2
musl a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4 https://musl.libc.org/releases/musl-1.2.5.tar.gz
crt e054e99a9c9240720616e927cb52363abbc8b4f1ef0286bad3df79ec8fdf892f https://github.com/llvm/llvm-project/releases/download/llvmorg-18.1.8/compiler-rt-18.1.8.src.tar.xz
sqlite e32e817f7b4166a301f60b14a711871bfab7d35c1d7e29b585dfc479ae150aa4 http://archive.ubuntu.com/ubuntu/pool/main/s/sqlite3/sqlite3_3.45.1.orig.tar.xz
LIST
