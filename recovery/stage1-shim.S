/*
 * Stage-1 shim for the TS-932PX: the first bytes of the stage-1 uImage (recovery/build-stage1.sh),
 * meant for NAND slot 1 (boot1_kernel). U-Boot (2015.07, QNAP) gunzips the uImage to its load
 * address (0x4000000) and jumps here at EL2, MMU and caches off, x0 = QNAP's 4.2 device tree
 * ($fdtaddr, with QNAP's bootargs). The same bytes also start from QTS through kexec (arm64 Image
 * header below), which is how they are tested before any flash write.
 *
 * In order:
 *   1. Arm the SP805 watchdog (documented registers, the same values kexec-mod's wdt_rearm writes:
 *      LOAD 0xffffffff, interrupt + reset enabled). Its clock is 500 MHz (sbclk), so one expiry
 *      is 8.6 s and the reset comes 17.2 s after the last reload unless something reloads it.
 *      First, before anything that could hang.
 *   2. Boot counter in DRAM (CNT_ADDR, 64 B before the end of the ramoops region, which every kernel on
 *      this box reserves and DRAM keeps across an SP805 reset): magic, count, ~count, path, starts
 *      (+20/+24: the rescue's visit count, kept by the initramfs, never written here).
 *      An invalid record counts as 0. count < MAX_STARTS: count + 1, go on with stage-1 (3).
 *      count == QTS_REQ (stage-1's `qts-once` asks for QTS this one time) and a QTS Image is bundled:
 *      boot QTS (5). Otherwise count >= MAX_STARTS (stage-1 started that often without its
 *      userspace clearing the count, or `rescue-once`): the rescue path (v2, 2026-12-12; QTS was the
 *      fallback in v1): the same kernel and DTB with the longer initrd range that adds the rescue
 *      overlay (/etc/ts-rescue), count left at MAX_STARTS, path 2. No overlay bundled: stage-1
 *      anyway, count left (as v1 with no QTS). Stage-1's init clears the count just before it
 *      kexecs a slot or settles in recovery mode (initramfs/ts-stage1.sh); the rescue clears it
 *      after 120 s alive.
 *   3. As the recovery shim: our DTB (appended) instead of x0, the initramfs range written into its
 *      /chosen placeholders, a breadcrumb in ramoops' pmsg zones.
 *   4. Jump to the stage-1 kernel (2 MB aligned) with x0 = our DTB. Its sp805 driver takes the
 *      running watchdog over at about 2.4 s.
 *   5. QTS path: count reset to 0 (path = 1); the watchdog stays armed. QTS 4.2's sp805 driver
 *      doesn't touch the hardware at probe, and nothing reloads the SP805 until QTS's qwatchdogd
 *      opens /dev/watchdog (init_hardware.sh, well after 17 s), so the shim starts a keeper on a
 *      spare core (PSCI CPU_ON; QTS then runs on the other three): a few instructions copied into
 *      the reserved ramoops region (KEEPER_ADDR) that reload the SP805 every 2 s and watch its
 *      counter. When something else reloads it in three 2 s windows running (qwatchdogd, every
 *      1 s) the keeper hands over and turns its core off; if that never happens within KEEP_SECS
 *      (a QTS that hangs before qwatchdogd runs) it stops anyway and the SP805 resets the box
 *      17 s later. No spare core (CPU_ON refused on every core): the watchdog is stopped, as
 *      before, and the breadcrumb says keeper=ffffffffffffffff. Then QTS's 4.2 Image is moved to
 *      QTS_DEST (0x4080000, where U-Boot puts QTS's own uImage) and entered exactly as U-Boot
 *      enters it: x0 = QNAP's DT, x1-x3 = 0, MMU off. The move is refused (stage-1 boots instead,
 *      count left at MAX) if it would overwrite this shim.
 *
 * Payload layout (offsets from _head; filled in by build-stage1.sh):
 *   0x0000  this shim (arm64 Image header: qemu's -kernel and kexec accept it)
 *   0x0040  parameter block "TSS1"
 *   p_dtb   our DTB          p_initrd  the initramfs (page aligned)
 *   p_initrd + p_initrd_size .. p_initrd + p_rescue_size: page padding (NULs) and the rescue
 *           overlay cpio.gz (the kernel unpacks concatenated archives and skips the NULs)
 *   p_qts   QTS's 4.2 Image (raw, from QTS's own NAND slot; v2 only, 0 in v3)
 *   p_kernel  the stage-1 kernel Image, 2 MB aligned, last (image_size covers it and its BSS)
 * MMU off: every access is Device memory, so only aligned accesses.
 */
#ifndef PMSG_ZONE
#define PMSG_ZONE	0xb1ff000	/* 4.2's pmsg zone; 7.3's is 4 KB below */
#endif
#ifndef CNT_ADDR
#define CNT_ADDR	0xb1fffc0	/* ramoops end - 64 B (busybox devmem maps 2 pages for fields within 32 B of a page end) */
#endif
#ifndef WDT_BASE
#define WDT_BASE	0xfd88c000	/* SP805 (io-bus 0xfc000000 + 0x188c000) */
#endif
#ifndef MAX_STARTS
#define MAX_STARTS	3
#endif
#ifndef KEEPER_ADDR
#define KEEPER_ADDR	0xb1ffc00	/* 4.2's pmsg zone + 3 KB (the breadcrumb uses its first ~300 B) */
#endif
#ifndef KEEP_SECS
#define KEEP_SECS	900		/* the keeper's limit: QTS's qwatchdogd must be up by then */
#endif
#ifndef KEEPER_CPU_FIRST
#define KEEPER_CPU_FIRST 3		/* tried from this core (MPIDR Aff0) down to 0, skipping our own */
#endif
#ifndef TIMER_HZ
#define TIMER_HZ	58333333	/* arch timer, if CNTFRQ_EL0 reads 0 (QNAP's DT: 0x37a1880) */
#endif
#ifndef WDT_HZ
#define WDT_HZ		500000000	/* SP805 clock (sbclk) */
#endif
#ifdef PSCI_HVC
#define PSCI_CALL	hvc	#0	/* qemu virt without EL2 */
#else
#define PSCI_CALL	smc	#0	/* the box (QNAP's DT: psci method = "smc") */
#endif
#define PSCI_CPU_ON	0xc4000003
#define PSCI_CPU_OFF	0x84000002
#define WDT_VALUE	0x004
#define KEEP_MAGIC	0x5045454b	/* "KEEP" */
#define K_STATE		4		/* 0 copied, 1 running, 2 handed over, 3 limit reached */
#define K_MPIDR		8
#define K_PETS		12
#define K_STREAK	16
#define K_SEEN		20		/* 2 s windows in which someone else reloaded the SP805 */
#define K_SECS		24		/* seconds from start to hand-over or limit */
#define K_ENTRY		32
#define WDT_LOAD	0x000
#define WDT_CONTROL	0x008
#define WDT_INTCLR	0x00c
#define WDT_LOCK	0xc00
#define WDT_UNLOCK_KEY	0x1acce551
#define CNT_MAGIC	0x31535354	/* "TSS1" */
#ifndef QTS_REQ
#define QTS_REQ		0x5154		/* count value: stage-1's qts-once request */
#endif
#define PRZ_SIG		0x43474244
#define FDT_MAGIC_LE	0xedfe0dd0

	.text
	.globl	_head
_head:
	b	start				// code0
	.long	0				// code1
	.quad	0				// text_offset
	.quad	0				// image_size: patched
	.quad	0xa				// flags: LE, 4K pages, anywhere (2 MB aligned)
	.quad	0, 0, 0
	.ascii	"ARM\x64"
	.long	0

	/* 0x40: parameter block, patched by build-stage1.sh */
p_magic:	.ascii	"TSS1"
p_version:	.long	2
p_dtb:		.quad	0
p_initrd:	.quad	0
p_initrd_size:	.quad	0
p_istart:	.quad	0
p_iend:		.quad	0
p_kernel:	.quad	0
p_qts:		.quad	0		// offset of QTS's Image (0 = none bundled)
p_qts_size:	.quad	0
p_qts_dest:	.quad	0		// absolute address to enter QTS at
p_rescue_size:	.quad	0		// initrd length with the rescue overlay (0 = none bundled)
p_id:		.space	32		// NUL-terminated build id for the breadcrumb

start:
	/* 1. watchdog, first */
	ldr	x9, =WDT_BASE
	ldr	w10, =WDT_UNLOCK_KEY
	str	w10, [x9, #WDT_LOCK]
	str	wzr, [x9, #WDT_CONTROL]
	mov	w10, #-1
	str	w10, [x9, #WDT_LOAD]
	mov	w10, #1
	str	w10, [x9, #WDT_INTCLR]
	mov	w10, #3				// INTEN | RESEN
	str	w10, [x9, #WDT_CONTROL]
	str	wzr, [x9, #WDT_LOCK]		// any other value locks
	dsb	sy

	mov	x19, x0				// QNAP's DT
	adr	x20, _head

	/* 2. boot counter */
	ldr	x26, =CNT_ADDR
	mov	w27, wzr			// count
	ldr	w1, [x26]
	ldr	w2, =CNT_MAGIC
	cmp	w1, w2
	b.ne	5f
	ldr	w1, [x26, #4]
	ldr	w2, [x26, #8]
	mvn	w2, w2
	cmp	w1, w2
	b.ne	5f
	mov	w27, w1
5:	ldr	w28, [x26, #16]			// starts (diagnostic; garbage if the record was invalid)
	b.ne	6f
	b	7f
6:	mov	w28, wzr
7:	add	w28, w28, #1
	mov	x24, xzr			// path: 0 stage-1, 1 QTS, 2 rescue
	cmp	w27, #MAX_STARTS
	b.lo	8f
	ldr	w1, =QTS_REQ
	cmp	w27, w1
	b.ne	10f				// not a QTS request: rescue
	ldr	x1, p_qts_size
	cbz	x1, 10f				// no QTS bundled (v3): rescue
	bl	qts_fits
	cbz	x0, 10f				// the move would overwrite us: rescue
	mov	x24, #1
	mov	w27, wzr
	b	9f
10:	ldr	x1, p_rescue_size
	cbz	x1, 9f				// no rescue bundled: stage-1 anyway, count stays
	mov	x24, #2
	mov	w27, #MAX_STARTS
	b	9f
8:	add	w27, w27, #1
9:	ldr	w1, =CNT_MAGIC
	str	w1, [x26]
	str	w27, [x26, #4]
	mvn	w1, w27
	str	w1, [x26, #8]
	str	w24, [x26, #12]
	str	w28, [x26, #16]
	dsb	sy
	cmp	x24, #1
	b.eq	qts_path

	/* 3. our DTB and the initramfs range (as the recovery shim) */
	ldr	x1, p_dtb
	add	x21, x20, x1
	ldr	x1, p_kernel
	add	x22, x20, x1
	mov	x23, xzr
	ldr	w2, [x21]
	ldr	w3, =FDT_MAGIC_LE
	cmp	w2, w3
	b.eq	1f
	mov	x21, x19
	b	2f
1:	ldr	x1, p_initrd
	cbz	x1, 2f
	add	x23, x20, x1
	ldr	x2, p_initrd_size
	cmp	x24, #2
	b.ne	3f
	ldr	x2, p_rescue_size		// rescue: the range includes the overlay
3:	add	x25, x23, x2
	ldr	x1, p_istart
	cbz	x1, 2f
	add	x1, x21, x1
	mov	x0, x23
	bl	put64be
	ldr	x1, p_iend
	cbz	x1, 2f
	add	x1, x21, x1
	mov	x0, x25
	bl	put64be
2:	bl	crumb_start
	adr	x10, s_slot
	cmp	x24, #2
	b.ne	3f
	adr	x10, s_rescue
3:	bl	puts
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
	bl	crumb_end
	mov	x0, x21
	mov	x1, xzr
	mov	x2, xzr
	mov	x3, xzr
	br	x22

qts_path:
	/* 5. keeper on a spare core (the watchdog stays armed), breadcrumb, move QTS's Image, enter it like U-Boot */
	adr	x1, keeper_start		// copy the keeper into the reserved ramoops region
	ldr	x2, =KEEPER_ADDR
	adr	x3, keeper_end
	sub	x3, x3, x1
1:	ldr	w4, [x1], #4
	str	w4, [x2], #4
	subs	x3, x3, #4
	b.ne	1b
	dsb	sy
	mrs	x16, mpidr_el1
	and	x16, x16, #0xff			// our own core (Aff0; one cluster)
	mov	x17, #KEEPER_CPU_FIRST
2:	cmp	x17, x16
	b.eq	3f
	ldr	x0, =PSCI_CPU_ON
	mov	x1, x17
	ldr	x2, =(KEEPER_ADDR + K_ENTRY)
	mov	x3, xzr
	PSCI_CALL				// x0-x17 may change; x18-x30 are kept (SMCCC)
	cbz	x0, 4f				// PSCI_SUCCESS
3:	subs	x17, x17, #1
	b.ge	2b
	mov	x18, #-1			// no core: stop the watchdog (QTS doesn't reload it in time)
	ldr	x9, =WDT_BASE
	ldr	w10, =WDT_UNLOCK_KEY
	str	w10, [x9, #WDT_LOCK]
	str	wzr, [x9, #WDT_CONTROL]
	mov	w10, #1
	str	w10, [x9, #WDT_INTCLR]
	str	wzr, [x9, #WDT_LOCK]
	dsb	sy
	b	5f
4:	mov	x18, x17			// keeper started on this core
5:	ldr	x1, p_qts
	add	x21, x20, x1			// src
	ldr	x22, p_qts_dest			// dst
	ldr	x23, p_qts_size
	add	x23, x23, #15
	and	x23, x23, #~15			// length, 16-byte multiple
	bl	crumb_start
	adr	x10, s_qts
	bl	puts
	mov	x0, x21
	bl	puthex
	adr	x10, s_dst
	bl	puts
	mov	x0, x22
	bl	puthex
	adr	x10, s_len
	bl	puts
	mov	x0, x23
	bl	puthex
	adr	x10, s_keeper
	bl	puts
	mov	x0, x18
	bl	puthex
	bl	crumb_end
	cmp	x22, x21
	b.eq	3f
	b.hi	2f
	mov	x1, x21				// forward copy (dst below src)
	mov	x2, x22
	mov	x3, x23
1:	ldp	x4, x5, [x1], #16
	stp	x4, x5, [x2], #16
	subs	x3, x3, #16
	b.ne	1b
	b	3f
2:	add	x1, x21, x23			// backward copy (dst above src)
	add	x2, x22, x23
	mov	x3, x23
4:	ldp	x4, x5, [x1, #-16]!
	stp	x4, x5, [x2, #-16]!
	subs	x3, x3, #16
	b.ne	4b
3:	dsb	sy
	ic	iallu
	dsb	sy
	isb
	ldr	x9, =WDT_BASE			// a fresh 17 s for QTS's first steps (harmless if stopped)
	ldr	w10, =WDT_UNLOCK_KEY
	str	w10, [x9, #WDT_LOCK]
	mov	w10, #1
	str	w10, [x9, #WDT_INTCLR]
	str	wzr, [x9, #WDT_LOCK]
	dsb	sy
	mov	x0, x19
	mov	x1, xzr
	mov	x2, xzr
	mov	x3, xzr
	br	x22

/* x0 = 1 if moving QTS (p_qts_dest, p_qts_size + 16) leaves this shim's code intact */
qts_fits:
	ldr	x1, p_qts_dest
	ldr	x2, p_qts_size
	add	x2, x2, x1
	add	x2, x2, #16			// dest end
	adr	x3, shim_end			// our code: [_head, shim_end)
	mov	x0, #1
	cmp	x2, x20				// dest end <= _head: fine
	b.ls	1f
	cmp	x1, x3				// dest start >= shim_end: fine
	b.hs	1f
	mov	x0, xzr
1:	ret

/* breadcrumb: header and the common fields; x9 = write pointer, x25 = zone */
crumb_start:
	mov	x29, x30
	ldr	x25, =PMSG_ZONE
	add	x9, x25, #12
	adr	x10, s_head
	bl	puts
	adr	x10, p_id
	bl	puts
	adr	x10, s_el
	bl	puts
	mrs	x0, CurrentEL
	bl	puthex
	adr	x10, s_x0
	bl	puts
	mov	x0, x19
	bl	puthex
	adr	x10, s_count
	bl	puts
	mov	x0, x27
	bl	puthex
	adr	x10, s_starts
	bl	puts
	mov	x0, x28
	bl	puthex
	adr	x10, s_self
	bl	puts
	mov	x0, x20
	bl	puthex
	mov	x30, x29
	ret

/* finish the breadcrumb: cntpct, newline, PRZ header, copy to the 7.3 pmsg zone 4 KB below */
crumb_end:
	mov	x29, x30
	adr	x10, s_cnt
	bl	puts
	mrs	x0, cntpct_el0
	bl	puthex
	mov	w1, #'\n'
	strb	w1, [x9], #1
	sub	x1, x9, x25
	sub	x1, x1, #12
	ldr	w2, =PRZ_SIG
	str	w2, [x25]
	str	w1, [x25, #4]
	str	w1, [x25, #8]
	sub	x11, x25, #0x1000
	add	x12, x1, #12
	mov	x13, x25
4:	ldrb	w14, [x13], #1
	strb	w14, [x11], #1
	subs	x12, x12, #1
	b.ne	4b
	dsb	sy
	mov	x30, x29
	ret

put64be:
	lsr	x2, x0, #32
	rev	w2, w2
	str	w2, [x1]
	rev	w3, w0
	str	w3, [x1, #4]
	ret

puts:
	ldrb	w1, [x10], #1
	cbz	w1, 1f
	strb	w1, [x9], #1
	b	puts
1:	ret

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

s_head:	  .asciz "stage1-shim "
s_el:	  .asciz " el="
s_x0:	  .asciz " x0="
s_count:  .asciz " count="
s_starts: .asciz " starts="
s_self:	  .asciz " self="
s_slot:	  .asciz " path=stage1"
s_rescue: .asciz " path=rescue"
s_dtb:	  .asciz " dtb="
s_initrd: .asciz " initrd="
s_kernel: .asciz " kernel="
s_qts:	  .asciz " path=qts src="
s_dst:	  .asciz " dst="
s_len:	  .asciz " len="
s_keeper: .asciz " keeper="
s_cnt:	  .asciz " cntpct="
	.ltorg

/*
 * The keeper: copied to KEEPER_ADDR and started there by PSCI CPU_ON on a spare core, MMU and
 * caches off, while QTS boots on the others. Position independent, its literals inside. State
 * for diagnosis at KEEPER_ADDR (read it from QTS with devmem): magic "KEEP", state (0 copied,
 * 1 running, 2 handed over, 3 limit reached), the core's MPIDR, reloads, the streak of 2 s windows
 * in which someone else reloaded the SP805, the total of such windows, seconds to the end.
 * Every 2 s: reload the SP805 (INTCLR reloads the counter and clears the interrupt), then from
 * 1/8 s later poll its VALUE every ~1 ms to the end of the 2 s window; a value 50 ms or more above
 * the previous one means someone else reloaded it
 * (the counter only counts down, and it never reaches 0 here, so no wrap). Three such windows in
 * a row: QTS's driver has it (qwatchdogd reloads every 1 s): stop. KEEP_SECS reached: stop.
 * Stop = PSCI CPU_OFF (then wfi if that returns). Races with the driver's unlock/write/lock are
 * harmless: a lost write is the same value, written again 1 or 2 s later.
 */
	.balign	8
keeper_start:
k_data:	.long	KEEP_MAGIC, 0, 0, 0, 0, 0, 0, 0
k_entry:					// = keeper_start + K_ENTRY
	adr	x20, k_data
	mov	w1, #1
	str	w1, [x20, #K_STATE]
	mrs	x1, mpidr_el1
	str	w1, [x20, #K_MPIDR]
	ldr	x9, =WDT_BASE
	mrs	x2, cntfrq_el0
	cbnz	x2, 1f
	ldr	x2, =TIMER_HZ
1:	mov	x19, x2				// ticks per second
	mrs	x3, cntpct_el0
	mov	x18, x3				// start
	ldr	x4, =KEEP_SECS
	madd	x21, x2, x4, x3			// limit
	add	x22, x2, x2			// 2 s window
	lsr	x23, x2, #10			// ~1 ms poll step
	ldr	x8, =(WDT_HZ / 20)		// a rise of 50 ms or more counts as someone else's reload
	mov	w24, wzr			// streak
	mov	w25, wzr			// reloads
	mov	w27, wzr			// windows with someone else's reload
2:	ldr	w10, =WDT_UNLOCK_KEY		// reload
	str	w10, [x9, #WDT_LOCK]
	mov	w10, #1
	str	w10, [x9, #WDT_INTCLR]
	str	wzr, [x9, #WDT_LOCK]
	dsb	sy
	add	w25, w25, #1
	str	w25, [x20, #K_PETS]
	mrs	x3, cntpct_el0
	add	x5, x3, x22			// window end
	add	x6, x3, x19, lsr #3		// first read 1/8 s after the reload (the device
1:	mrs	x3, cntpct_el0			// has surely applied it; the qemu stand-in polls)
	cmp	x3, x6
	b.lo	1b
	ldr	w26, [x9, #WDT_VALUE]		// previous value
	mov	w28, wzr			// seen in this window
3:	add	x6, x3, x23
4:	mrs	x3, cntpct_el0
	cmp	x3, x6
	b.lo	4b
	ldr	w7, [x9, #WDT_VALUE]
	add	x10, x26, x8
	cmp	x7, x10				// 64-bit: no overflow near 0xffffffff
	b.ls	5f
	mov	w28, #1
5:	mov	w26, w7
	cmp	x3, x5
	b.lo	3b
	cbz	w28, 6f
	add	w24, w24, #1
	add	w27, w27, #1
	b	7f
6:	mov	w24, wzr
7:	str	w24, [x20, #K_STREAK]
	str	w27, [x20, #K_SEEN]
	mov	w1, #2
	cmp	w24, #3
	b.hs	8f
	mov	w1, #3
	cmp	x3, x21
	b.hs	8f
	b	2b
8:	sub	x3, x3, x18
	udiv	x3, x3, x19
	str	w3, [x20, #K_SECS]
	str	w1, [x20, #K_STATE]
	dsb	sy
	ldr	x0, =PSCI_CPU_OFF
	PSCI_CALL
9:	wfi
	b	9b
	.ltorg
	.balign	8
keeper_end:
shim_end:
