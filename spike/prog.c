// Same source runs natively and as bare-metal RV32IM, so the outputs can be compared.
typedef unsigned int u32;
#ifdef __riscv
#define PUT(c) (*(volatile unsigned char *)0x10000000 = (c))
#define EXIT() (*(volatile u32 *)0x100000 = 0x5555)
__asm__(".section .init,\"ax\"\n.globl _start\n_start: li sp, 0x80040000\n call main\n1: j 1b\n.text\n");
#else
#include <stdio.h>
#include <stdlib.h>
#define PUT(c) putchar(c)
#define EXIT() exit(0)
#endif
static unsigned char sieve[20000];
static u32 table[256], a[600];
static void hex(const char *s, u32 v) {
    while (*s) PUT(*s++);
    for (int i = 28; i >= 0; i -= 4) PUT("0123456789abcdef"[(v >> i) & 15]);
    PUT('\n');
}
int main(void) {
    u32 count = 0, crc = ~0u, seed = 12345, mix = 0;
    for (u32 i = 2; i < sizeof sieve; i++) {
        if (sieve[i]) continue;
        count++;
        for (u32 j = i * 2; j < sizeof sieve; j += i) sieve[j] = 1;
    }
    hex("primes ", count);
    for (u32 i = 0; i < 256; i++) {
        u32 c = i;
        for (int k = 0; k < 8; k++) c = c & 1 ? 0xedb88320u ^ (c >> 1) : c >> 1;
        table[i] = c;
    }
    for (u32 i = 0; i < sizeof sieve; i++) crc = table[(crc ^ sieve[i]) & 255] ^ (crc >> 8);
    hex("crc    ", ~crc);
    for (int i = 0; i < 600; i++) a[i] = seed = seed * 1103515245u + 12345u;
    for (int i = 1; i < 600; i++) {
        u32 v = a[i]; int j = i - 1;
        for (; j >= 0 && (int)a[j] > (int)v; j--) a[j + 1] = a[j];
        a[j + 1] = v;
    }
    for (int i = 0; i < 600; i++) mix = (mix << 5 | mix >> 27) ^ a[i] ^ (u32)((int)a[i] >> 7) ^ a[i] / 7 ^ a[i] % 1000;
    hex("sort   ", mix);
    EXIT();
    return 0;
}
