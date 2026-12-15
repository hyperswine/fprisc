"""Run from the repo root after make fpr. Optional RISC-V linker checks."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

def run(*args, status=0, **env):
    p = subprocess.run(args, env={**os.environ, **env}, capture_output=True, timeout=120)
    if p.returncode != status:
        raise RuntimeError((args, p.returncode, p.stdout[-400:], p.stderr[-1000:]))
    return p.stdout

os.environ['FPR_HOME'] = str(Path.cwd())
os.environ.pop('FPR_HARTS', None)
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / 'program'
    def build(path, *flags):
        run('./fpr', 'build', path, '-o', exe, *flags)

    case = Path('tests/conformance/render-large.fpr')
    build(case)
    assert run(exe) == case.with_suffix('.expected').read_bytes()
    direct = Path(tmp) / 'direct.fpr'
    direct.write_text(case.read_text().split('  _ = print')[0] + '  print pair.\n')
    build(direct)
    assert run(exe) == b'(' + b'x' * 4096 + b', 12345)\n'
    build('tests/runtime-bounds/mailbox.fpr')
    assert int(run(exe)) == os.sysconf('SC_NPROCESSORS_ONLN')
    assert int(run(exe, FPR_HARTS='1')) == 1
    build('tests/base/parmap.fpr')
    for n in [1, 2, min(4, os.sysconf('SC_NPROCESSORS_ONLN'))]:
        assert b'parallel maps agree' in run(exe, FPR_HARTS=str(n))
    build('tests/base/parmap.fpr', '--harts', '1')
    assert b'parallel maps agree' in run(exe)
    run(exe, FPR_HARTS='2', status=2)
    print('render, FIFO, boot-sized and fixed harts passed')
    if shutil.which('riscv64-unknown-elf-as'):
        src = Path(tmp) / 'boot.s'
        src.write_text('.text\n.global _start\n_start: nop\n')
        obj = src.with_suffix('.o')
        run('riscv64-unknown-elf-as', src, '-o', obj)
        for ld in ['riscv64-unknown-elf-ld', 'ld.lld']:
            if not shutil.which(ld):
                continue
            link = ['-T', 'machine/builtin/link.ld', obj, '-o', exe]
            for flags, sizes in [([], [65536,4096,65536]),
                                 (['--defsym=FPR_MAIN_STACK_BYTES=32768',
                                   '--defsym=FPR_TRAP_STACK_BYTES=8192',
                                   '--defsym=FPR_IRQ_STACK_BYTES=16384'], [32768,8192,16384])]:
                run(ld, *flags, *link)
                rows = run('riscv64-unknown-elf-size', '-A', exe).splitlines()
                assert [int(row.split()[1]) for row in rows if row.startswith((b'.stack ', b'.trap_stack ', b'.irq_stack '))] == sizes
            run(ld, '--defsym=FPR_MAIN_STACK_BYTES=17', *link, status=1)
            print(ld, 'stack checks passed')
    else:
        print('skipping linker checks (no RISC-V assembler)')
