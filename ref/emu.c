// Reference RV32IMA machine (S/U mode, Sv32, SBI firmware built in). Not shipped: it checks the SQL CPU.
//
// Interrupts are architecturally imprecise, so the SQL CPU may take a timer interrupt later than this
// one would. -i replays the instruction counts at which the SQL CPU took them, making runs comparable.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef uint32_t u32; typedef int32_t i32; typedef uint64_t u64; typedef int64_t i64;
#define BASE 0x80000000u
#define DIE(...) do { fprintf(stderr, "\n[emu] " __VA_ARGS__); fprintf(stderr, " pc=%08x n=%llu\n", pc, (unsigned long long)n); dump(); exit(2); } while (0)

static u32 ram_size = 32u << 20;
static unsigned char *ram;
static u32 x[32], pc, prv = 1;
static u32 sstatus, sie, sip, stvec, sscratch, sepc, scause, stval, satp, resv = 1, scounteren;
static u64 n, skew, timecmp = ~0ull, stop_at = ~0ull;
static const char *until; static size_t until_at;
static void out(int c) {                         // -w stops the run once this text is printed
    putchar(c);
    if (!until) return;
    until_at = c == until[until_at] ? until_at + 1 : c == until[0];
    if (!until[until_at]) { until = 0; stop_at = n; }
}
static const char *input = ""; static size_t in_pos, in_len;
static u32 *hits; static const char *prof_path;
static u64 *irq_log; static size_t irq_n, irq_pos; static int use_irq_log;
static u64 ntraps[16], nirq, nsfence, nsatp, nwalk;

static void dump(void) {
    for (int i = 0; i < 32; i++) fprintf(stderr, "x%-2d=%08x%c", i, x[i], i % 8 == 7 ? '\n' : ' ');
    fprintf(stderr, "prv=%u sstatus=%08x sepc=%08x scause=%08x stval=%08x satp=%08x\n", prv, sstatus, sepc, scause, stval, satp);
}
static u64 now(void) { return n + skew; }

// Small direct-mapped TLB, only for speed. Tag includes privilege.
typedef struct { u32 tag, pa; } Tlb;
static Tlb tlb[3][4096];
static void flush(void) { memset(tlb, 0xff, sizeof tlb); }

static int fault_cause, fault_set; static u32 fault_va;
static void fault(int cause, u32 va) { fault_set = 1; fault_cause = cause; fault_va = va; }

enum { R, W, X };
static int translate(u32 va, int kind, u32 *pa) {
    static const int cause[3] = {13, 15, 12};
    if (!(satp >> 31)) { *pa = va; goto check; }
    u32 vpn = va >> 12, tag = vpn << 1 | prv;
    Tlb *t = &tlb[kind][vpn & 4095];
    if (t->tag == tag) { *pa = t->pa | (va & 4095); return 1; }
    nwalk++;
    u32 table = (satp & 0x3fffff) << 12;
    for (int level = 1; level >= 0; level--) {
        u32 slot = table + (level ? va >> 22 : va >> 12 & 1023) * 4;
        if (slot - BASE >= ram_size) { fault(kind == X ? 1 : kind == R ? 5 : 7, va); return 0; }
        u32 pte = *(u32 *)(ram + slot - BASE);
        if (!(pte & 1) || (pte & 6) == 4) break;
        if (!(pte & 14)) { table = pte >> 10 << 12; continue; }
        int user = pte >> 4 & 1;
        if (prv == 0 ? !user : user && (kind == X || !(sstatus >> 18 & 1))) break;
        if (kind == X ? !(pte & 8) : kind == W ? !(pte & 4) : !(pte & 2) && !((sstatus >> 19 & 1) && pte & 8)) break;
        if (level && pte >> 10 & 1023) break;
        *(u32 *)(ram + slot - BASE) = pte | 0x40 | (kind == W ? 0x80 : 0);
        *pa = (level ? pte >> 20 << 22 | (va & 0x3fffff) : pte >> 10 << 12 | (va & 4095));
        if (*pa - BASE < ram_size) { t->tag = tag; t->pa = *pa & ~4095u; }
        goto check;
    }
    fault(cause[kind], va);
    return 0;
check:
    if (*pa - BASE >= ram_size) { fault(kind == X ? 1 : kind == R ? 5 : 7, va); return 0; }
    return 1;
}

static void trap(u32 cause, u32 tval) {
    sepc = pc; scause = cause; stval = tval;
    sstatus = (sstatus & ~0x122u) | (sstatus & 2) << 4 | prv << 8;
    prv = 1; pc = stvec & ~3u;
}

static u32 csr_read(u32 c) {
    switch (c) {
    case 0x100: return sstatus; case 0x104: return sie; case 0x105: return stvec; case 0x106: return scounteren;
    case 0x140: return sscratch; case 0x141: return sepc; case 0x142: return scause; case 0x143: return stval;
    case 0x144: return sip | (now() >= timecmp ? 32 : 0); case 0x180: return satp;
    case 0xC00: case 0xC01: case 0xC02: return (u32)now();
    case 0xC80: case 0xC81: case 0xC82: return now() >> 32;
    }
    fault(2, 0); return 0;
}
static void csr_write(u32 c, u32 v) {
    switch (c) {
    case 0x100: { u32 m = 0xC0122; if ((sstatus ^ v) & 0xC0000) flush(); sstatus = (sstatus & ~m) | (v & m); return; }
    case 0x104: sie = v & 0x222; return; case 0x105: stvec = v; return; case 0x106: scounteren = v; return;
    case 0x140: sscratch = v; return; case 0x141: sepc = v & ~3u; return; case 0x142: scause = v; return;
    case 0x143: stval = v; return; case 0x144: sip = v & 2; return;
    case 0x180: nsatp++; satp = v & 0x803fffff; flush(); return;
    }
    fault(2, 0);
}

static int next_input(void) { return in_pos < in_len ? (unsigned char)input[in_pos++] : -1; }

static void sbi(void) {
    u32 ext = x[17], fid = x[16], err = 0, val = 0;
    switch (ext) {
    case 0x10:
        if (fid == 0) val = 0x02000000;
        else if (fid == 1) val = 0x5150;      // implementation id
        else if (fid == 3) val = x[10] == 0x10 || x[10] == 0x54494D45 || x[10] == 0x53525354 || x[10] == 0x4442434E;
        break;
    case 0x54494D45: timecmp = x[10] | (u64)x[11] << 32; break;
    case 0x4442434E:
        if (fid == 2) { out(x[10] & 255); break; }
        if (x[11] - BASE >= ram_size || x[10] > ram_size - (x[11] - BASE)) { err = -3; break; }
        if (fid == 0) { for (; val < x[10]; val++) out(ram[x[11] - BASE + val]); }
        else { int c; while (val < x[10] && (c = next_input()) >= 0) ram[x[11] - BASE + val++] = c; }
        break;
    case 0x53525354: fflush(stdout); fprintf(stderr, "\n[emu] reset type=%u reason=%u n=%llu\n", x[10], x[11], (unsigned long long)n); stop_at = n; break;
    default: err = -2;
    }
    x[10] = err; x[11] = val;
}

static void step(void) {
    u32 pa, ir;
    if (pc & 3) { fault(0, pc); return; }
    if (!translate(pc, X, &pa)) return;
    ir = *(u32 *)(ram + pa - BASE);
    if (hits) hits[(pa - BASE) >> 2]++;
    u32 op = ir & 127, rd = ir >> 7 & 31, f3 = ir >> 12 & 7, f7 = ir >> 25;
    u32 a = x[ir >> 15 & 31], b = x[ir >> 20 & 31], v = 0, next = pc + 4;
    i32 imm = (i32)ir >> 20;
    switch (op) {
    case 0x37: v = ir & ~4095u; break;
    case 0x17: v = pc + (ir & ~4095u); break;
    case 0x6F: v = next; next = pc + (((i32)ir >> 31 << 20) | (ir & 0xff000) | (ir >> 9 & 0x800) | (ir >> 20 & 0x7fe)); break;
    case 0x67: v = next; next = (a + imm) & ~1u; break;
    case 0x63: {
        int t;
        switch (f3) { case 0: t = a == b; break; case 1: t = a != b; break; case 4: t = (i32)a < (i32)b; break;
            case 5: t = (i32)a >= (i32)b; break; case 6: t = a < b; break; case 7: t = a >= b; break; default: fault(2, ir); return; }
        if (t) next = pc + (((i32)ir >> 31 << 12) | (ir << 4 & 0x800) | (ir >> 20 & 0x7e0) | (ir >> 7 & 0x1e));
        rd = 0; break; }
    case 0x03: {
        u32 va = a + imm;
        if (f3 == 3 || f3 > 5) { fault(2, ir); return; }
        if (va & ((1u << (f3 & 3)) - 1)) DIE("misaligned load %08x", va);
        if (!translate(va, R, &pa)) return;
        unsigned char *p = ram + pa - BASE;
        v = f3 == 0 ? (u32)(int8_t)*p : f3 == 1 ? (u32)*(int16_t *)p : f3 == 2 ? *(u32 *)p : f3 == 4 ? *p : *(uint16_t *)p;
        break; }
    case 0x23: {
        u32 va = a + (((i32)ir >> 25 << 5) | rd);
        if (f3 > 2) { fault(2, ir); return; }
        if (va & ((1u << f3) - 1)) DIE("misaligned store %08x", va);
        if (!translate(va, W, &pa)) return;
        unsigned char *p = ram + pa - BASE;
        if (f3 == 0) *p = b; else if (f3 == 1) *(uint16_t *)p = b; else *(u32 *)p = b;
        rd = 0; break; }
    case 0x13: {
        u32 sh = ir >> 20 & 31;
        switch (f3) { case 0: v = a + imm; break; case 2: v = (i32)a < imm; break; case 3: v = a < (u32)imm; break;
            case 4: v = a ^ imm; break; case 6: v = a | imm; break; case 7: v = a & imm; break;
            case 1: v = a << sh; if (f7) { fault(2, ir); return; } break;
            case 5: v = f7 == 32 ? (u32)((i32)a >> sh) : a >> sh; if (f7 & ~32u) { fault(2, ir); return; } break; }
        break; }
    case 0x33:
        if (f7 == 1) switch (f3) {
            case 0: v = a * b; break; case 1: v = (i64)(i32)a * (i32)b >> 32; break;
            case 2: v = (i64)(i32)a * (u64)b >> 32; break; case 3: v = (u64)a * b >> 32; break;
            case 4: v = !b ? ~0u : a == BASE && b == ~0u ? a : (u32)((i32)a / (i32)b); break;
            case 5: v = !b ? ~0u : a / b; break;
            case 6: v = !b ? a : a == BASE && b == ~0u ? 0 : (u32)((i32)a % (i32)b); break;
            case 7: v = !b ? a : a % b; break; }
        else if (f7 == 0 || (f7 == 32 && (f3 == 0 || f3 == 5))) switch (f3) {
            case 0: v = f7 ? a - b : a + b; break; case 1: v = a << (b & 31); break; case 2: v = (i32)a < (i32)b; break;
            case 3: v = a < b; break; case 4: v = a ^ b; break; case 5: v = f7 ? (u32)((i32)a >> (b & 31)) : a >> (b & 31); break;
            case 6: v = a | b; break; case 7: v = a & b; break; }
        else { fault(2, ir); return; }
        break;
    case 0x0F: rd = 0; break;
    case 0x2F: {
        u32 f5 = ir >> 27;
        if (f3 != 2) { fault(2, ir); return; }
        if (a & 3) DIE("misaligned amo %08x", a);
        if (!translate(a, f5 == 2 ? R : W, &pa)) return;
        u32 *p = (u32 *)(ram + pa - BASE); v = *p;
        switch (f5) {
        case 2: resv = pa; break;
        case 3: v = resv != pa; if (!v) *p = b; resv = 1; break;
        case 1: *p = b; break; case 0: *p = v + b; break; case 4: *p = v ^ b; break; case 12: *p = v & b; break;
        case 8: *p = v | b; break; case 16: *p = (i32)v < (i32)b ? v : b; break; case 20: *p = (i32)v > (i32)b ? v : b; break;
        case 24: *p = v < b ? v : b; break; case 28: *p = v > b ? v : b; break; default: fault(2, ir); return; }
        break; }
    case 0x73:
        if (f3 == 0) {
            rd = 0;
            if (ir == 0x00000073) { if (prv == 0) { fault(8, 0); return; } sbi(); }
            else if (ir == 0x00100073) { fault(3, pc); return; }
            else if (prv == 0) { fault(2, ir); return; }
            else if (ir == 0x10200073) {
                next = sepc; prv = sstatus >> 8 & 1;
                sstatus = (sstatus & ~0x122u) | (sstatus >> 4 & 2) | 0x20;
            } else if (ir == 0x10500073) {
                if (now() < timecmp && timecmp != ~0ull) skew += timecmp - now() ;
                else if (timecmp == ~0ull) DIE("idle with no timer");
            } else if (f7 == 9) { nsfence++; flush(); }
            else { fault(2, ir); return; }
        } else {
            u32 c = ir >> 20, src = f3 & 4 ? ir >> 15 & 31 : a, how = f3 & 3;
            if (prv == 0 && (c >> 8 & 3)) { fault(2, ir); return; }
            v = csr_read(c);
            if (!fault_set && (how == 1 || (ir >> 15 & 31))) csr_write(c, how == 1 ? src : how == 2 ? v | src : v & ~src);
            if (fault_set) { fault_va = ir; return; }
        }
        break;
    default: fault(2, ir); return;
    }
    if (rd) x[rd] = v;
    pc = next;
}

static size_t load(const char *path, u32 at) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    size_t got = fread(ram + at, 1, ram_size - at, f);
    fclose(f);
    return got;
}
static u64 hash_state(void) {
    u64 h = 1469598103934665603ull;
    u32 s[] = {pc, prv, sstatus, sie, stvec, sscratch, sepc, scause, stval, satp};
    for (int i = 1; i < 32; i++) h = (h ^ x[i]) * 1099511628211ull;
    for (int i = 0; i < 10; i++) h = (h ^ s[i]) * 1099511628211ull;
    return h;
}

static u64 check_at[1 << 16]; static int check_n, check_pos;
static void print_state(void) {
    printf("\n@%llu %u %u %u %u %u %u %u %u %u %u", (unsigned long long)n, pc, prv, sstatus, sie, stvec, sscratch, sepc, scause, stval, satp);
    for (int i = 1; i < 32; i++) printf(" %u", x[i]);
    u64 h = 1469598103934665603ull;
    for (u32 i = 0; i < ram_size / 4; i++) h = (h ^ ((u32 *)ram)[i]) * 1099511628211ull;
    printf(" %016llx\n", (unsigned long long)h);
}
int main(int argc, char **argv) {
    const char *kernel = 0, *dtb = 0, *initrd = 0, *dump_path = 0; u64 every = 0; int o, stats = 0;
    while ((o = getopt(argc, argv, "k:d:r:m:n:t:p:h:i:o:sw:c:")) != -1) switch (o) {
        case 'k': kernel = optarg; break; case 'd': dtb = optarg; break; case 'r': initrd = optarg; break;
        case 'm': ram_size = (u32)atoi(optarg) << 20; break; case 'n': stop_at = strtoull(optarg, 0, 0); break;
        case 't': input = optarg; in_len = strlen(optarg); break; case 'p': prof_path = optarg; break;
        case 'h': every = strtoull(optarg, 0, 0); break; case 'o': dump_path = optarg; break; case 's': stats = 1; break; case 'w': until = optarg; break;
        case 'c': { char *e = optarg; while (*e && check_n < 1 << 16) { check_at[check_n++] = strtoull(e, &e, 0); if (*e == ',') e++; } break; }
        case 'i': { use_irq_log = 1; FILE *f = fopen(optarg, "r"); unsigned long long v; irq_log = malloc(8 << 20);
            while (f && fscanf(f, "%llu", &v) == 1 && irq_n < 1 << 20) irq_log[irq_n++] = v; if (f) fclose(f); break; }
        default: return 1; }
    ram = calloc(1, ram_size); flush();
    if (prof_path) hits = calloc(ram_size / 4, 4);
    load(kernel, 0); pc = BASE;
    if (dtb) { u32 at = (ram_size - 65536) & ~4095u; load(dtb, at); x[11] = BASE + at; }
    if (initrd) load(initrd, ram_size / 2);
    while (n < stop_at) {
        if (sie & 32 && now() >= timecmp && (prv == 0 || sstatus & 2) && (!use_irq_log || (irq_pos < irq_n && irq_log[irq_pos] <= n))) {
            if (use_irq_log && irq_log[irq_pos] != n) DIE("interrupt logged at %llu", (unsigned long long)irq_log[irq_pos]);
            irq_pos++; nirq++; trap(0x80000005, 0);
        }
        step();
        n++;                                    // faulting instructions count too
        if (fault_set) { fault_set = 0; ntraps[fault_cause & 15]++; trap(fault_cause, fault_va); }
        if (check_n && n == check_at[check_pos]) { check_pos++; check_n--; print_state(); }
        if (every && n % every == 0) fprintf(stderr, "%llu %016llx\n", (unsigned long long)n, (unsigned long long)hash_state());
    }
    fflush(stdout);
    if (stats) fprintf(stderr, "[emu] n=%llu irq=%llu sfence=%llu satp=%llu walks=%llu ecall=%llu pf=%llu/%llu/%llu illegal=%llu\n", (unsigned long long)n,
        (unsigned long long)nirq, (unsigned long long)nsfence, (unsigned long long)nsatp, (unsigned long long)nwalk, (unsigned long long)ntraps[8],
        (unsigned long long)ntraps[12], (unsigned long long)ntraps[13], (unsigned long long)ntraps[15], (unsigned long long)ntraps[2]);
    if (prof_path) { FILE *f = fopen(prof_path, "wb"); fwrite(hits, 4, ram_size / 4, f); fclose(f); }
    if (dump_path) { FILE *f = fopen(dump_path, "wb"); fwrite(ram, 1, ram_size, f); fclose(f); }
    return 0;
}
