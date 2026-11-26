/* cpuid-tsc.c — 探测 CPUID 的 TSC 频率叶（0x15/0x16）与 KVM 叶。
 *
 * 为什么需要：microVM 里 guest 若无 PIT/HPET/PMTIMER，就必须从 CPUID 0x15/0x16
 * 或 kvm-clock 得到 TSC 频率，否则无法校准 LAPIC timer → 无定时器中断 → 启动挂住。
 *
 * 编译：cc -O2 -o cpuid-tsc cpuid-tsc.c
 */
#include <stdio.h>
#include <cpuid.h>

static void leaf(unsigned l, unsigned *a, unsigned *b, unsigned *c, unsigned *d)
{
    __cpuid_count(l, 0, *a, *b, *c, *d);
}

int main(void)
{
    unsigned a, b, c, d;

    leaf(0, &a, &b, &c, &d);
    printf("max basic leaf = 0x%x\n", a);
    unsigned maxb = a;

    leaf(0x80000000, &a, &b, &c, &d);
    printf("max ext leaf   = 0x%x\n", a);

    if (maxb >= 0x15) {
        leaf(0x15, &a, &b, &c, &d);
        printf("CPUID 0x15: eax=%u ebx=%u ecx=%u edx=%u\n", a, b, c, d);
        if (a && b && c)
            printf("  -> TSC freq = %u Hz * %u/%u = %.3f MHz\n",
                   c, b, a, (double)c * b / a / 1e6);
        else if (a && b)
            printf("  -> ratio %u/%u, ecx=0 (需已知 crystal 频率)\n", b, a);
        else
            printf("  -> **0x15 无效（全 0）**\n");
    } else {
        printf("CPUID 0x15: **不存在**（max basic leaf 0x%x < 0x15）\n", maxb);
    }

    if (maxb >= 0x16) {
        leaf(0x16, &a, &b, &c, &d);
        printf("CPUID 0x16: base=%u MHz max=%u MHz bus=%u MHz\n",
               a & 0xffff, (b >> 16) & 0xffff, c & 0xffff);
        if ((a & 0xffff) == 0)
            printf("  -> **0x16 base freq 为 0，无效**\n");
    } else {
        printf("CPUID 0x16: **不存在**\n");
    }

    /* KVM hypervisor 叶 */
    leaf(0x40000000, &a, &b, &c, &d);
    printf("CPUID 0x40000000: eax=0x%x ebx=0x%x ecx=0x%x edx=0x%x\n", a, b, c, d);
    printf("  signature: %c%c%c%c%c%c%c%c%c%c%c%c\n",
           b & 0xff, (b >> 8) & 0xff, (b >> 16) & 0xff, (b >> 24) & 0xff,
           c & 0xff, (c >> 8) & 0xff, (c >> 16) & 0xff, (c >> 24) & 0xff,
           d & 0xff, (d >> 8) & 0xff, (d >> 16) & 0xff, (d >> 24) & 0xff);

    /* TSC 是否 invariant（ext 0x80000007 edx bit 8） */
    leaf(0x80000007, &a, &b, &c, &d);
    printf("invariant TSC (0x80000007 edx bit8) = %s\n",
           (d & (1u << 8)) ? "yes" : "no");

    return 0;
}