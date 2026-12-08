"""Run only after the earlier separate QA job releases the shared native lock."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

root=Path(__file__).resolve().parent
manifest=json.loads((root/"runtime-manifest.json").read_bytes())
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
def checked_runtime():
    runtime=root/"runtime"
    actual={p.relative_to(runtime).as_posix():sha(p) for p in runtime.rglob("*") if p.is_file()}
    assert actual==manifest["archive_members"]
    assert sha(root.parent/"build"/manifest["rbz"])==manifest["rbz_sha256"]

def host(folder,stage,source):
    start=time.time()
    status=subprocess.run([sys.executable, str(root/"launch.py"),folder,stage,source],cwd=root)
    out=root/folder
    pid=int((out/"ruby-started.txt").read_text())
    with (out/"run-stages.jsonl").open("a",encoding="utf8") as f:
        f.write(json.dumps(dict(stage=stage,pid=pid,elapsed_seconds=round(time.time()-start,2),rc=status.returncode))+"\n")
    if stage=="import":
        logdirs=list(Path("C:/TMP/bc_pdf_importer").glob(f"log-*-{pid}-*"))
        if logdirs:shutil.copyfile(logdirs[0]/"last_import.log",out/"import.log")
        reports=list(Path("C:/TMP").glob(f"bc_sketchup_report_*-{pid}-*"))
        if reports:shutil.copytree(reports[0],out/"report",dirs_exist_ok=True)
    status.check_returncode()
    loaded=[json.loads(x) for x in (out/"loaded-rbz.jsonl").read_bytes().splitlines()]
    assert loaded[-1]["version"]==os.environ.get("BC_EXPECTED_VERSION","3.7.188") and loaded[-1]["files_loaded"]>10
    checked_runtime()

def run(*args):
    subprocess.run([sys.executable,*map(str,args)],cwd=root,check=True)

if __name__=="__main__":
    stage=sys.argv[1]
    checked_runtime()
    if stage=="foundation":
        out=root/"final-foundation"
        host(out.name,"import","foundation.pdf")
        host(out.name,"reopen","foundation.pdf")
        run(root/"s505_visual"/"compare.py",out)
        run(root/"s505_visual"/"extra_native_cap.py",out)
        run(root/"s505_visual"/"final_receipt.py",out)
    elif stage=="stairs":
        out=root/"stairs-guarded"
        host(out.name,"import","stairs.pdf")
        host(out.name,"reopen","stairs.pdf")
        run(root/"stairs_regression"/"verify.py",out)
    else:raise ValueError(stage)