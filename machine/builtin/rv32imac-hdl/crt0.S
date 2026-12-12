/* The hdl library's RV32IMAC core (hyperswine/hdl, boards/tangnano20k/rv32imac):
 * one hart, machine mode only, no trap handler and no interrupts. The boot
 * ROM puts the image at the start of SDRAM and jumps to it. */
    .section .text.entry,"ax",@progbits
    .globl _start
_start:
    .option push
    .option norelax
    la gp, __global_pointer$
    .option pop
    la sp, _stack_top
    la t0, _bss_start
    la t1, _bss_end
1:  bgeu t0, t1, 2f
    sw zero, 0(t0)
    addi t0, t0, 4
    j 1b
2:  call fpr_board_init
    call fpr_board_main
    li a0, 0
    call hal_poweroff
3:  j 3b
