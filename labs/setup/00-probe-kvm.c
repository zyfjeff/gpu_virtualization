/*
 * 00-probe-kvm.c — 实验 0 第 0 步：探测宿主 /dev/kvm 是否能被标准 VMM 使用。
 *
 * 为什么需要这一步：实验机跑的是阿里自研虚拟化栈（kvm_0cfecee + avirt +
 * vfio_v1..v4），不是标准 KVM。在替换宿主 KVM 模块之前，先问一个更便宜的问题：
 * 现有的 /dev/kvm 是否已经提供标准 KVM API？如果是，libkrun/QEMU 直接就能用，
 * 根本不必动宿主模块。
 *
 * 自包含：手工定义 ioctl 号，不依赖 linux/kvm.h，因此无需 kernel-headers。
 *
 * 判读：
 *   API_VERSION == 12 且 CREATE_VM 成功  → 标准 VMM 可用，跳过 KVM 替换
 *   任一步失败                            → 需要替换为标准 KVM（见 02-standard-kvm.sh）
 *
 * 编译：cc -O2 -o probe-kvm 00-probe-kvm.c
 * 运行：./probe-kvm
 */
#include <stdio.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <sys/ioctl.h>

/* KVM ioctl 定义（来自 include/uapi/linux/kvm.h，KVMIO = 0xAE） */
#define KVMIO 0xAE
#define KVM_GET_API_VERSION   _IO(KVMIO, 0x00)
#define KVM_CREATE_VM         _IO(KVMIO, 0x01)
#define KVM_CHECK_EXTENSION   _IO(KVMIO, 0x03)
#define KVM_CREATE_VCPU       _IO(KVMIO, 0x41)
#define KVM_GET_VCPU_MMAP_SIZE _IO(KVMIO, 0x04)

#define KVM_CAP_IRQCHIP       0
#define KVM_CAP_USER_MEMORY   3
#define KVM_CAP_NR_VCPUS      9
#define KVM_CAP_MAX_VCPUS     66
#define KVM_CAP_IOEVENTFD     36
#define KVM_CAP_IRQFD         32

#define EXPECTED_API_VERSION 12

static int fail_count;

static void check(const char *what, int ok, const char *detail)
{
    printf("  [%s] %-28s %s\n", ok ? "OK" : "FAIL", what, detail ? detail : "");
    if (!ok)
        fail_count++;
}

int main(void)
{
    int fd, vmfd, vcpufd, ret;
    char buf[128];

    printf("=== /dev/kvm 标准 API 探针 ===\n");

    fd = open("/dev/kvm", O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        printf("  [FAIL] open /dev/kvm: %s\n", strerror(errno));
        printf("\n结论：/dev/kvm 不可用。检查 KVM 模块是否加载。\n");
        return 1;
    }
    check("open /dev/kvm", 1, NULL);

    ret = ioctl(fd, KVM_GET_API_VERSION, 0);
    snprintf(buf, sizeof(buf), "got %d, expect %d", ret, EXPECTED_API_VERSION);
    check("KVM_GET_API_VERSION", ret == EXPECTED_API_VERSION, buf);
    if (ret != EXPECTED_API_VERSION) {
        printf("\n结论：API 版本不是标准的 12，标准 VMM 大概率无法使用。\n");
        close(fd);
        return 1;
    }

    /* 标准 VMM 依赖的几个能力 */
    struct { int cap; const char *name; } caps[] = {
        { KVM_CAP_USER_MEMORY, "KVM_CAP_USER_MEMORY" },
        { KVM_CAP_IRQCHIP,     "KVM_CAP_IRQCHIP"     },
        { KVM_CAP_IOEVENTFD,   "KVM_CAP_IOEVENTFD"   },
        { KVM_CAP_IRQFD,       "KVM_CAP_IRQFD"       },
    };
    for (unsigned i = 0; i < sizeof(caps) / sizeof(caps[0]); i++) {
        ret = ioctl(fd, KVM_CHECK_EXTENSION, caps[i].cap);
        snprintf(buf, sizeof(buf), "=%d", ret);
        check(caps[i].name, ret > 0, buf);
    }

    ret = ioctl(fd, KVM_CHECK_EXTENSION, KVM_CAP_MAX_VCPUS);
    snprintf(buf, sizeof(buf), "max_vcpus=%d", ret);
    check("KVM_CAP_MAX_VCPUS", ret > 0, buf);

    /* 真正建一个 VM —— 这是决定性的一步 */
    vmfd = ioctl(fd, KVM_CREATE_VM, 0);
    snprintf(buf, sizeof(buf), "vmfd=%d errno=%s", vmfd,
             vmfd < 0 ? strerror(errno) : "-");
    check("KVM_CREATE_VM", vmfd >= 0, buf);

    if (vmfd >= 0) {
        ret = ioctl(vmfd, KVM_CREATE_VCPU, 0);
        snprintf(buf, sizeof(buf), "vcpufd=%d errno=%s", ret,
                 ret < 0 ? strerror(errno) : "-");
        check("KVM_CREATE_VCPU", ret >= 0, buf);
        if (ret >= 0) {
            vcpufd = ret;
            ret = ioctl(fd, KVM_GET_VCPU_MMAP_SIZE, 0);
            snprintf(buf, sizeof(buf), "mmap_size=%d", ret);
            check("KVM_GET_VCPU_MMAP_SIZE", ret > 0, buf);
            close(vcpufd);
        }
        close(vmfd);
    }

    close(fd);

    printf("\n=== 结论 ===\n");
    if (fail_count == 0) {
        printf("现有 /dev/kvm 提供完整标准 KVM API。\n");
        printf("→ 标准 VMM（libkrun / QEMU）可直接使用，**无需替换宿主 KVM 模块**。\n");
        printf("→ 跳过 02-standard-kvm.sh。\n");
        return 0;
    }
    printf("%d 项检查失败。\n", fail_count);
    printf("→ 需要替换为标准 KVM，见 02-standard-kvm.sh（含回滚）。\n");
    return 1;
}