/*
 * ts-kvm-check: report the KVM capabilities a KVM guest needs on the TS-932PX, then run a tiny guest.
 * Build (the build host): aarch64-linux-gnu-gcc -O2 -static -o ts-kvm-check ts-kvm-check.c
 * Run on the box as root: ./ts-kvm-check
 *
 * 1. /dev/kvm: API version; KVM_CHECK_EXTENSION for ARM_PSCI_0_2, COUNTER_OFFSET (used through
 *    KVM_ARM_SET_COUNTER_OFFSET), SYNC_REGS, EXIT_ON_EMULATION_FAILURE, plus a few others for the
 *    record; KVM_ARM_PREFERRED_TARGET. SYNC_REGS and EXIT_ON_EMULATION_FAILURE are x86/s390-only
 *    in upstream KVM (7.3: arch/x86/kvm/x86.c, arch/s390/kvm/; arm64's check_extension has neither),
 *    so on arm64 they are reported as "n/a" and do not count as failures (found 2026-12-11, m9).
 * 2. A one-vCPU guest with 64 KiB of RAM: KVM_ARM_VCPU_INIT with the preferred target and PSCI 0.2,
 *    PC at the code. The guest does an MMIO store (exit KVM_EXIT_MMIO, so the guest really ran),
 *    then PSCI SYSTEM_OFF by HVC (exit KVM_EXIT_SYSTEM_EVENT, SHUTDOWN). Prints both exits and
 *    the time from KVM_RUN to the shutdown. It also sets the counter offset once (a KVM guest does).
 * Exit status 0 only if every required capability is there and the guest ran as expected.
 * Kept to the uapi this kernel ships (7.3); the numbers are the uapi's own.
 */
#include <errno.h>
#include <fcntl.h>
#include <linux/kvm.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#ifndef KVM_CAP_COUNTER_OFFSET
#define KVM_CAP_COUNTER_OFFSET 227
#endif
#ifndef KVM_CAP_EXIT_ON_EMULATION_FAILURE
#define KVM_CAP_EXIT_ON_EMULATION_FAILURE 204
#endif
#ifndef KVM_ARM_SET_COUNTER_OFFSET
struct kvm_arm_counter_offset { uint64_t counter_offset; uint64_t reserved; };
#define KVM_ARM_SET_COUNTER_OFFSET _IOW(KVMIO, 0xb5, struct kvm_arm_counter_offset)
#endif

#define GUEST_BASE 0x80000000ULL
#define MMIO_ADDR  0x10000000ULL

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

int main(void)
{
	int fails = 0;
	int kvm = open("/dev/kvm", O_RDWR | O_CLOEXEC);
	if (kvm < 0) { printf("FAIL /dev/kvm: %s\n", strerror(errno)); return 1; }
	printf("api version %d\n", ioctl(kvm, KVM_GET_API_VERSION, 0));
	struct { const char *n; int cap; int need; } /* 1 required, 2 asked for but x86/s390-only, 0 info */ caps[] = {
		{ "ARM_PSCI_0_2", KVM_CAP_ARM_PSCI_0_2, 1 },
		{ "COUNTER_OFFSET (KVM_ARM_SET_COUNTER_OFFSET)", KVM_CAP_COUNTER_OFFSET, 1 },
		{ "SYNC_REGS", KVM_CAP_SYNC_REGS, 2 },
		{ "EXIT_ON_EMULATION_FAILURE", KVM_CAP_EXIT_ON_EMULATION_FAILURE, 2 },
		{ "ONE_REG", KVM_CAP_ONE_REG, 0 },
		{ "NR_VCPUS", KVM_CAP_NR_VCPUS, 0 },
		{ "MAX_VCPUS", KVM_CAP_MAX_VCPUS, 0 },
		{ "ARM_VM_IPA_SIZE", KVM_CAP_ARM_VM_IPA_SIZE, 0 },
		{ "ARM_PMU_V3", KVM_CAP_ARM_PMU_V3, 0 },
		{ "ARM_EL1_32BIT", KVM_CAP_ARM_EL1_32BIT, 0 },
		{ "DEVICE_CTRL", KVM_CAP_DEVICE_CTRL, 0 },
	};
	for (unsigned i = 0; i < sizeof caps / sizeof caps[0]; i++) {
		int r = ioctl(kvm, KVM_CHECK_EXTENSION, caps[i].cap);
		const char *tag = caps[i].need == 1 ? (r > 0 ? "ok  " : "FAIL")
		    : caps[i].need == 2 ? (r > 0 ? "ok  " : "n/a ") : "info";
		printf("%s cap %-45s %d%s\n", tag, caps[i].n, r,
		    caps[i].need == 2 && r <= 0 ? "  (x86/s390-only upstream; never on arm64)" : "");
		if (caps[i].need == 1 && r <= 0) fails++;
	}

	int vm = ioctl(kvm, KVM_CREATE_VM, 0);
	if (vm < 0) { printf("FAIL KVM_CREATE_VM: %s\n", strerror(errno)); return 1; }
	struct kvm_vcpu_init init;
	memset(&init, 0, sizeof init);
	if (ioctl(vm, KVM_ARM_PREFERRED_TARGET, &init) < 0) { printf("FAIL KVM_ARM_PREFERRED_TARGET: %s\n", strerror(errno)); return 1; }
	printf("ok   KVM_ARM_PREFERRED_TARGET target %u\n", init.target);
	struct kvm_arm_counter_offset off = { 0, 0 };
	if (ioctl(vm, KVM_ARM_SET_COUNTER_OFFSET, &off) < 0) { printf("FAIL KVM_ARM_SET_COUNTER_OFFSET: %s\n", strerror(errno)); fails++; }
	else printf("ok   KVM_ARM_SET_COUNTER_OFFSET\n");

	size_t sz = 0x10000;
	uint32_t *mem = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	if (mem == MAP_FAILED) { perror("mmap"); return 1; }
	/* guest code at GUEST_BASE:
	 *   movz x1, #0x1000, lsl #16   ; x1 = 0x10000000 (MMIO, not backed)
	 *   movz x2, #0x2a
	 *   str  x2, [x1]               ; -> KVM_EXIT_MMIO
	 *   movz x0, #0x0008
	 *   movk x0, #0x8400, lsl #16   ; x0 = 0x84000008 PSCI SYSTEM_OFF
	 *   hvc  #0                     ; -> KVM_EXIT_SYSTEM_EVENT
	 *   b    .
	 */
	uint32_t code[] = { 0xd2a20001, 0xd2800542, 0xf9000022, 0xd2800100, 0xf2b08000, 0xd4000002, 0x14000000 };
	memcpy(mem, code, sizeof code);
	struct kvm_userspace_memory_region reg = { 0, 0, GUEST_BASE, sz, (uint64_t)(uintptr_t)mem };
	if (ioctl(vm, KVM_SET_USER_MEMORY_REGION, &reg) < 0) { printf("FAIL KVM_SET_USER_MEMORY_REGION: %s\n", strerror(errno)); return 1; }

	int vcpu = ioctl(vm, KVM_CREATE_VCPU, 0);
	if (vcpu < 0) { printf("FAIL KVM_CREATE_VCPU: %s\n", strerror(errno)); return 1; }
	init.features[0] |= 1u << KVM_ARM_VCPU_PSCI_0_2;
	if (ioctl(vcpu, KVM_ARM_VCPU_INIT, &init) < 0) { printf("FAIL KVM_ARM_VCPU_INIT: %s\n", strerror(errno)); return 1; }
	uint64_t pc = GUEST_BASE;
	struct kvm_one_reg r = { KVM_REG_ARM64 | KVM_REG_SIZE_U64 | KVM_REG_ARM_CORE | (offsetof(struct kvm_regs, regs.pc) / sizeof(uint32_t)), (uint64_t)(uintptr_t)&pc };
	if (ioctl(vcpu, KVM_SET_ONE_REG, &r) < 0) { printf("FAIL KVM_SET_ONE_REG pc: %s\n", strerror(errno)); return 1; }
	int msz = ioctl(kvm, KVM_GET_VCPU_MMAP_SIZE, 0);
	struct kvm_run *run = mmap(NULL, msz, PROT_READ | PROT_WRITE, MAP_SHARED, vcpu, 0);
	if (run == MAP_FAILED) { perror("mmap run"); return 1; }

	int saw_mmio = 0, saw_off = 0;
	double t0 = now();
	for (int i = 0; i < 4 && !saw_off; i++) {
		if (ioctl(vcpu, KVM_RUN, 0) < 0) { printf("FAIL KVM_RUN: %s\n", strerror(errno)); return 1; }
		switch (run->exit_reason) {
		case KVM_EXIT_MMIO:
			printf("ok   guest exit MMIO %s at 0x%llx len %u value 0x%llx\n", run->mmio.is_write ? "write" : "read",
			       (unsigned long long)run->mmio.phys_addr, run->mmio.len, (unsigned long long)*(uint64_t *)run->mmio.data);
			saw_mmio = run->mmio.is_write && run->mmio.phys_addr == MMIO_ADDR && *(uint64_t *)run->mmio.data == 0x2a;
			break;
		case KVM_EXIT_SYSTEM_EVENT:
			printf("ok   guest exit SYSTEM_EVENT type %u (1 = shutdown) after %.3f ms\n", run->system_event.type, (now() - t0) * 1e3);
			saw_off = run->system_event.type == KVM_SYSTEM_EVENT_SHUTDOWN;
			break;
		default:
			printf("FAIL unexpected exit reason %u\n", run->exit_reason);
			return 1;
		}
	}
	if (!saw_mmio) { printf("FAIL no MMIO exit with the guest's value\n"); fails++; }
	if (!saw_off) { printf("FAIL no PSCI SYSTEM_OFF exit\n"); fails++; }
	printf("%s: %d failure(s)\n", fails ? "FAILED" : "PASSED", fails);
	return fails ? 1 : 0;
}
