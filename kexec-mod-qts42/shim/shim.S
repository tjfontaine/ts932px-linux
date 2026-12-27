/*
 * kexec breadcrumb shim for the TS-932PX.
 *
 * Loaded by kexec-tools as an arm64 "Image" whose real kernel (another arm64 Image) is
 * appended at SHIM_PAD (2 MB, so it stays 2 MB aligned). On entry (MMU off, caches off,
 * x0 = DTB) it writes one line of text into ramoops' pmsg zone as a valid
 * persistent_ram_buffer, so that whichever kernel boots next (QTS after a reset, or the
 * new kernel) shows it as /sys/fs/pstore/pmsg-ramoops-0:
 *
 *   kexec-shim el=<CurrentEL> x0=<dtb> sctlr=<SCTLR_EL1> mpidr=<MPIDR> cntpct=<count> next=<addr> aff0123=<PSCI AFFINITY_INFO per core>
 *
 * then jumps to the appended Image with x0 = DTB, x1-x3 = 0, as booting.rst requires.
 * It only proves the handoff; it changes nothing else.
 *
 * pmsg zone: 2 MB at 0xb000000 = dump records, 1 MB console, then two 4 KB zones whose
 * order differs by kernel: 4.2 (QTS) has ftrace then pmsg, so its pmsg is at 0xb1ff000;
 * 7.3 has pmsg then ftrace, so its pmsg is at 0xb1fe000. The record is written to both;
 * each kernel re-initialises the copy that lands in its ftrace zone. Header: u32 sig,
 * u32 start, u32 size, then data; sig for pmsg is PERSISTENT_RAM_SIG ("DBGC") ^ 0.
 * (Verified in qemu: 7.3 marks 0xb1ff000 with sig DBGC ^ LINUX_VERSION_CODE, its ftrace.)
 */
#define SHIM_PAD	0x200000
#ifndef PMSG_ZONE
#define PMSG_ZONE	0xb1ff000
#endif
#define PRZ_SIG		0x43474244

	.text
	.globl	_head
_head:
	b	start				// code0
	.long	0				// code1
	.quad	0				// text_offset
image_size:
	.quad	0				// image_size: patched by mkshim.sh (PAD + payload image_size)
	.quad	0xa				// flags: LE, 4K pages, anywhere (2 MB aligned)
	.quad	0, 0, 0				// res2-4
	.ascii	"ARM\x64"			// magic
	.long	0				// res5

start:
	mov	x19, x0				// DTB
	adr	x20, _head
	add	x21, x20, #SHIM_PAD		// next kernel

	ldr	x22, =PMSG_ZONE
	add	x9, x22, #12			// data
	adr	x10, s_head
	bl	puts
	mrs	x0, CurrentEL
	bl	puthex
	adr	x10, s_x0
	bl	puts
	mov	x0, x19
	bl	puthex
	adr	x10, s_sctlr
	bl	puts
	mrs	x0, sctlr_el1
	bl	puthex
	adr	x10, s_mpidr
	bl	puts
	mrs	x0, mpidr_el1
	bl	puthex
	adr	x10, s_cnt
	bl	puts
	mrs	x0, cntpct_el0
	bl	puthex
	adr	x10, s_next
	bl	puts
	mov	x0, x21
	bl	puthex
	/* PSCI AFFINITY_INFO for cores 0-3 at the moment of the jump: one digit each,
	   0 = ON, 1 = OFF, 2 = ON_PENDING, other = error (low nibble). SMC clobbers x0-x17. */
	adr	x10, s_aff
	bl	puts
	mov	x23, x9
	mov	x24, #0
5:	ldr	x0, =0xc4000004
	mov	x1, x24
	mov	x2, xzr
	smc	#0
	and	x0, x0, #0xf
	add	x0, x0, #'0'
	strb	w0, [x23], #1
	add	x24, x24, #1
	cmp	x24, #4
	b.ne	5b
	mov	x9, x23
	mov	w1, #'\n'
	strb	w1, [x9], #1

	sub	x1, x9, x22
	sub	x1, x1, #12			// length
	ldr	w2, =PRZ_SIG
	str	w2, [x22]			// sig
	str	w1, [x22, #4]			// start = length (no wrap)
	str	w1, [x22, #8]			// size = length

	/* copy header + text to the 7.3 pmsg zone, 4 KB below */
	sub	x11, x22, #0x1000
	add	x12, x1, #12
	mov	x13, x22
4:	ldrb	w14, [x13], #1
	strb	w14, [x11], #1
	subs	x12, x12, #1
	b.ne	4b
	dsb	sy

	ic	iallu
	dsb	sy
	isb
	mov	x0, x19
	mov	x1, xzr
	mov	x2, xzr
	mov	x3, xzr
	br	x21

/* copy NUL-terminated string at x10 to x9 */
puts:
	ldrb	w1, [x10], #1
	cbz	w1, 1f
	strb	w1, [x9], #1
	b	puts
1:	ret

/* write x0 as 16 hex digits to x9 */
puthex:
	mov	x2, #60
2:	lsr	x1, x0, x2
	and	x1, x1, #0xf
	cmp	x1, #10
	b.lo	3f
	add	x1, x1, #('a' - 10 - '0')
3:	add	x1, x1, #'0'
	strb	w1, [x9], #1
	subs	x2, x2, #4
	b.ge	2b
	ret

s_head:	.asciz	"kexec-shim el="
s_x0:	.asciz	" x0="
s_sctlr: .asciz	" sctlr="
s_mpidr: .asciz	" mpidr="
s_cnt:	.asciz	" cntpct="
s_next:	.asciz	" next="
s_aff:	.asciz	" aff0123="
	.ltorg
