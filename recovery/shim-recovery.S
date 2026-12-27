/*
 * Recovery shim for the TS-932PX: the first bytes of the copy-button recovery uImage
 * (recovery/build-recovery.sh). U-Boot (2015.07, QNAP) decompresses the uImage to its load
 * address and jumps here with x0 = QNAP's 4.2 device tree from SPI ($fdtaddr, with QNAP's
 * bootargs). Our 7.3 kernel needs our own DT, so this shim:
 *
 *   1. takes our DTB, appended to the image (params below), instead of x0;
 *   2. writes the physical start/end of the initramfs, also appended, into that DTB's
 *      /chosen linux,initrd-start / linux,initrd-end (placeholders the builder created; it
 *      records where their values sit), so the safety initramfs needs no kernel rebuild and the
 *      kernel binary stays the one the A/B slots were built with;
 *   3. leaves a one-line breadcrumb in ramoops' pmsg zone (as the kexec shim does), shown by the
 *      booted kernel as /sys/fs/pstore/pmsg-ramoops-0 and saved by the disk logger:
 *        recovery-shim el=<CurrentEL> x0=<QNAP DT> dtb=<ours> initrd=<start> kernel=<addr> cntpct=<n>
 *   4. jumps to the kernel Image (2 MB aligned, after the blobs) with x0 = our DTB, x1-x3 = 0.
 *
 * Image layout (offsets from _head; all filled in by build-recovery.sh):
 *   0x0000  this shim (arm64 Image header: so qemu's -kernel and kexec accept it too)
 *   0x0040  parameter block "TSRC"
 *   p_dtb   our DTB (8-byte aligned)
 *   p_initrd  the initramfs (cpio.gz), page aligned
 *   p_kernel  the kernel Image, 2 MB aligned (image_size in the header covers it and its BSS)
 * Everything is position independent (adr), so the same file works at U-Boot's 0x4000000 and
 * wherever qemu puts it. The DTB and initramfs lie below the kernel, outside its image_size, and
 * the kernel reserves both itself (FDT self-reservation, initrd range).
 *
 * MMU and caches are off (booting.rst; U-Boot's bootm cleans and disables them), so every access
 * is Device memory: no unaligned accesses (the 64-bit DT values are written as two 32-bit words).
 * If our DTB lacks the FDT magic, the shim falls back to x0 (QNAP's DT) rather than stop.
 */
#ifndef PMSG_ZONE
#define PMSG_ZONE	0xb1ff000	/* 4.2's pmsg zone; 7.3's is 4 KB below (see kexec shim.S) */
#endif
#define PRZ_SIG		0x43474244
#define FDT_MAGIC_LE	0xedfe0dd0	/* 0xd00dfeed as stored (big endian), read little endian */

	.text
	.globl	_head
_head:
	b	start				// code0
	.long	0				// code1
	.quad	0				// text_offset
	.quad	0				// image_size: patched (p_kernel + kernel image_size)
	.quad	0xa				// flags: LE, 4K pages, anywhere (2 MB aligned)
	.quad	0, 0, 0				// res2-4
	.ascii	"ARM\x64"			// magic
	.long	0				// res5

	/* 0x40: parameter block, patched by build-recovery.sh */
p_magic:	.ascii	"TSRC"
p_version:	.long	1
p_dtb:		.quad	0		// offset of our DTB
p_initrd:	.quad	0		// offset of the initramfs (0 = none)
p_initrd_size:	.quad	0
p_istart:	.quad	0		// offset, inside the DTB, of linux,initrd-start's 8-byte value
p_iend:		.quad	0		// same for linux,initrd-end
p_kernel:	.quad	0		// offset of the kernel Image

start:
	mov	x19, x0				// QNAP's DT
	adr	x20, _head
	ldr	x1, p_dtb
	add	x21, x20, x1			// our DTB
	ldr	x1, p_kernel
	add	x22, x20, x1			// kernel
	mov	x23, xzr			// initrd start (0 = none)

	ldr	w2, [x21]
	ldr	w3, =FDT_MAGIC_LE
	cmp	w2, w3
	b.eq	1f
	mov	x21, x19			// no valid DTB of ours: keep U-Boot's
	b	2f
1:	ldr	x1, p_initrd
	cbz	x1, 2f
	add	x23, x20, x1
	ldr	x2, p_initrd_size
	add	x24, x23, x2			// initrd end
	ldr	x1, p_istart
	cbz	x1, 2f
	add	x1, x21, x1
	mov	x0, x23
	bl	put64be
	ldr	x1, p_iend
	cbz	x1, 2f
	add	x1, x21, x1
	mov	x0, x24
	bl	put64be
2:
	/* breadcrumb */
	ldr	x25, =PMSG_ZONE
	add	x9, x25, #12			// data
	adr	x10, s_head
	bl	puts
	mrs	x0, CurrentEL
	bl	puthex
	adr	x10, s_x0
	bl	puts
	mov	x0, x19
	bl	puthex
	adr	x10, s_dtb
	bl	puts
	mov	x0, x21
	bl	puthex
	adr	x10, s_initrd
	bl	puts
	mov	x0, x23
	bl	puthex
	adr	x10, s_kernel
	bl	puts
	mov	x0, x22
	bl	puthex
	adr	x10, s_cnt
	bl	puts
	mrs	x0, cntpct_el0
	bl	puthex
	mov	w1, #'\n'
	strb	w1, [x9], #1

	sub	x1, x9, x25
	sub	x1, x1, #12			// length
	ldr	w2, =PRZ_SIG
	str	w2, [x25]			// sig
	str	w1, [x25, #4]			// start = length (no wrap)
	str	w1, [x25, #8]			// size = length
	/* copy header + text to the 7.3 pmsg zone, 4 KB below */
	sub	x11, x25, #0x1000
	add	x12, x1, #12
	mov	x13, x25
4:	ldrb	w14, [x13], #1
	strb	w14, [x11], #1
	subs	x12, x12, #1
	b.ne	4b

	dsb	sy
	ic	iallu
	dsb	sy
	isb
	mov	x0, x21
	mov	x1, xzr
	mov	x2, xzr
	mov	x3, xzr
	br	x22

/* store x0 big endian at x1 (4-byte aligned) as two 32-bit words; clobbers x2, x3 */
put64be:
	lsr	x2, x0, #32
	rev	w2, w2
	str	w2, [x1]
	rev	w3, w0
	str	w3, [x1, #4]
	ret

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

s_head:	 .asciz	"recovery-shim el="
s_x0:	 .asciz	" x0="
s_dtb:	 .asciz	" dtb="
s_initrd: .asciz " initrd="
s_kernel: .asciz " kernel="
s_cnt:	 .asciz	" cntpct="
	.ltorg
