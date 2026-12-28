"""Intent: budget QOS Native RV32 bump fast paths before assembly.
Use the existing save/refill path for cold sites. Preserve labels, register
allocation and surrounding code. Only use with this compiler's P1 output.
"""
import argparse
import tempfile
import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess

START = re.compile(r"(?m)^    mv t3, tp\n    lw t4, 240\(t3\)\n    beqz t4, (\.L\w+_refill)$")


def sites(src):
    for match in START.finditer(src):
        label = match[1]
        end = src.index("\n"+label+":\n",match.end())+1
        lines = src[match.start():end].splitlines()
        if (not lines[-1].strip() == "j "+label[:-7]+"_bumped"
                or not 20 <= len(lines) <= 32
                or any(not x.startswith("    ") for x in lines)):
            raise ValueError("unexpected bump sequence at "+label)
        # Upper bound for this fixed RV32 sequence including long branches.
        yield match.start(),end,4*len(lines)+16

def select(costs, hits, budget):
    if budget < 0 or len(costs)!=len(hits) or any(type(v)!=int or v<0 for v in hits):
        raise ValueError("invalid profile or budget")
    remaining=budget
    keep=set()
    for i in sorted(range(len(costs)),key=lambda i:(-hits[i]/costs[i],i)):
        if hits[i] and costs[i]<=remaining:
            keep.add(i)
            remaining-=costs[i]
    return keep

def collect(elf, trace, key, count):
    # Markers are local ELF symbols and add no instructions.
    names=subprocess.check_output(["riscv64-unknown-elf-nm",elf],text=True)
    pc={}
    for addr,idx in re.findall(r"(?m)^([0-9a-f]+) [tT] bump_"+key+r"_(\d+)$",names):
        pc[int(addr,16)]=int(idx)
    if not pc or max(pc.values())>=count:
        raise ValueError("profile ELF does not match input")
    hits=[0]*count
    with trace.open("rb") as f:
        while chunk:=f.read(12*65536):
            for (addr,) in struct.iter_unpack("<I8x",chunk):
                if addr in pc:
                    hits[pc[addr]]+=1
    return hits

def text_size(source):
    # Reassemble to include alignment and branch expansion outside the site.
    with tempfile.TemporaryDirectory() as wd:
        obj=Path(wd)/"unit.o"
        subprocess.run(["riscv64-unknown-elf-as","-march=rv32imac_zicsr_zifencei",
                        "-mabi=ilp32","-o",obj,"-"],input=source,text=True,check=True)
        listing=subprocess.check_output(["riscv64-unknown-elf-size","-A",obj],text=True)
        return sum(int(line.split()[1]) for line in listing.splitlines() if line.startswith(".text"))

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("root",type=Path,help="P1 .s file and optional .units sidecar")
    p.add_argument("out",type=Path)
    p.add_argument("--budget",type=int,default=0,help="extra fast-path bytes above refill-only")
    p.add_argument("--elf",type=Path)
    p.add_argument("--trace",type=Path)
    p.add_argument("--profile",type=Path)
    a=p.parse_args()
    units=Path(str(a.root)+".units")
    paths=[a.root]+(list(map(Path,units.read_text().splitlines())) if units.exists() else [])
    sources=[x.read_text() for x in paths]
    key=hashlib.sha256(b"\0".join(x.encode() for x in sources)).hexdigest()[:24]
    groups=[list(sites(src)) for src in sources]
    costs=[c for group in groups for _,_,c in group]
    if not costs or any(src.count("    lw t4, 240(t3)")!=len(group) for src,group in zip(sources,groups)):
        p.error("expected RV32 QOS Native P1 bump sites")
    hits=[0]*len(costs)
    if a.profile:
        prof=json.loads(a.profile.read_text())
        if prof["key"]!=key or a.elf or a.trace:
            p.error("mismatched or ambiguous profile")
        hits=prof["hits"]
    elif a.elf or a.trace:
        if not (a.elf and a.trace):
            p.error("provide both --elf and --trace")
        hits=collect(a.elf,a.trace,key,len(costs))
    keep=select(costs,hits,a.budget)
    growth=0
    emitted=[]
    i=0
    for unit,(src,group) in enumerate(zip(sources,groups)):
        start=0
        parts=[]
        for lo,hi,_ in group:
            parts += [src[start:lo],f"bump_{key}_{i}:\n"]
            if i in keep:
                parts.append(src[lo:hi])
            i+=1
            start=hi
        path=a.out/("main.s" if unit==0 else f"unit{unit}.s")
        code="".join(parts)+src[start:]
        if any(k in keep for k in range(i-len(group),i)):
            stripped=src
            for lo,hi,_ in reversed(group):
                stripped=stripped[:lo]+stripped[hi:]
            growth+=text_size(code)-text_size(stripped)
        emitted.append((path,code))
    if growth>a.budget:
        p.error("measured text exceeds budget, reduce the budget and retry")
    a.out.mkdir()
    for path,code in emitted:
        path.write_text(code)
    abi=Path(str(a.root)+".abirev")
    if abi.exists():
        (a.out/"main.s.abirev").write_bytes(abi.read_bytes())
    print(f"measured extra text={growth}")
    emitted=[str(path.resolve()) for path,_ in emitted]
    (a.out/"main.s.units").write_text("".join(x+"\n" for x in emitted[1:]))
    (a.out/"profile.json").write_text(json.dumps(dict(key=key,hits=hits)))
    print(f"kept={len(keep)}/{len(costs)} reserved={sum(costs[k] for k in keep)} hits={sum(hits[k] for k in keep)}/{sum(hits)}")

if __name__=="__main__":
    main()
