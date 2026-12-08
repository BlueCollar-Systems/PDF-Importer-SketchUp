from pathlib import Path
import datetime
import json
import re
import psutil

root=Path(__file__).parent
out=root/"stairs-guarded"
pid=int((out/"ruby-started.txt").read_text())
paths=list(Path("C:/TMP/bc_pdf_importer").glob(f"log-*-{pid}-*/last_import.log"))
log=next(iter(paths),None)
body=log.read_text(encoding="utf8",errors="replace") if log else ""
pages=re.findall(r"\[INFO\] Pipeline: Page (\d+): source=",body)
warnings=[v[:280] for v in body.splitlines() if "[ERROR]" in v or "StrokeBatchFailure" in v]
try:
    proc=psutil.Process(pid)
    mem=proc.memory_info()
    stamp=dict(phase=("reopen" if (out/"stairs-saved.json").is_file() else "import"),pid=pid,page=pages[-1] if pages else None,private_gib=round(getattr(mem,"private",mem.rss)/2**30,2))
except psutil.NoSuchProcess:
    stamp=dict(phase="host exited",pid=pid,page=pages[-1] if pages else None)
stamp.update(time=datetime.datetime.now().isoformat(timespec="seconds"),errors=warnings[-3:])
print(json.dumps(stamp))