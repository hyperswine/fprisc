"""Exercise hot and cold copies of a compiler-emitted RV32 allocation in QEMU."""
from pathlib import Path
import subprocess as sp, sys
from tempfile import TemporaryDirectory
from rv32_alloc import sites, select

if __name__ == "__main__":
    assert select([120,120],[1,100],120)=={1}
    assert select([120,120],[1,100],119)==set()
    assert not select([1],[0],100)
    def sample(root):
        units=Path(str(root)+".units")
        for path in [root]+(list(map(Path,units.read_text().splitlines())) if units.exists() else []):
            src=path.read_text()
            for lo,end,_ in sites(src):
                block=src[lo:src.index('_bumped:\n',end)+9]
                if 'mv a0, t3' in block and 'li t3, 12' in block and 'addi a0, a0, 32' in block:
                    return block
        raise ValueError("need an RV32 12-byte allocation with a0 result")
    block=sample(Path(sys.argv[1]))
    def run(*args):
        return sp.check_output(args,text=True,timeout=30)
    with TemporaryDirectory() as wd:
        d=Path(wd)
        # A minimal hart window, initially empty counters. Count slow calls
        # separately. This stub tests path selection, not runtime ownership.
        asm=""" .text
    .globl _start
    _start:
        li tp,0x80100000
        addi t0,tp,512
        sw t0,240(tp)
        addi t1,tp,768
        sw t1,244(tp)
        sw t1,4(t0)
        li t2,0x80200000
        sw t2,16(t0)
        addi t2,t2,1024
        sw t2,20(t0)
        li s1,0
        li s2,20
        li s3,0
    hot:
"""+block+"""
        addi s2,s2,-1
        bnez s2,hot
"""+block.replace('.Ltir_', '.Lcold_')+"""
        lw t1,236(tp)
        li t2,EXPECTED
        bne s1,t2,fail
        li t2,21
        sub t2,t2,s1
        slli t2,t2,5
        bne t1,t2,fail
        li a0,0x5555
        j finish
    fail:
        li a0,0x13333
    finish:
        li a1,0x100000
        sw a0,0(a1)
    loop:
        j loop
    fpr_alloc_save_local:
        addi s1,s1,1
        ret
    """
        # Keep the input identical on both passes, vary expected slow count at link.
        source=d/'trial.s'
        source.write_text(asm.replace('li t2,EXPECTED','lui t2,%hi(EXPECTED)\n    addi t2,t2,%lo(EXPECTED)'))
        elf=d/'trial.elf'
        tool=Path(__file__).with_name('rv32_alloc.py')
        trace=d/'trace'
        for i in [0,1]:
            out=d/str(i)
            args=['--budget','120','--elf',elf,'--trace',trace] if i else []
            result=run(sys.executable,tool,source,out,*args)
            print(result.strip())
            if i: assert 'kept=1/2' in result and 'hits=20/21' in result
            run('riscv64-unknown-elf-gcc','-march=rv32imac','-mabi=ilp32','-nostdlib','-Wl,-Ttext=0x80000000,--defsym=EXPECTED='+str(1 if i else 21),out/'main.s','-o',elf)
            plugin=[] if i else ['-plugin',f'{Path(sys.argv[2]).resolve()},o={trace},s=80000000,n=100000']
            run('qemu-system-riscv32','-M','virt','-m','8M','-bios','none','-nographic','-kernel',elf,*plugin)
