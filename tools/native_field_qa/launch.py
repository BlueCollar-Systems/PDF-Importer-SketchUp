import json
import os
import shutil
import subprocess
import sys
import time
import uuid
import winreg
from pathlib import Path
import win32con
import win32gui
import win32process

base = Path(__file__).resolve().parent
name, action, source = sys.argv[1:]
output = base / name
output.mkdir(exist_ok=True)
env = dict(os.environ, BC_STROKE_TEST=name, BC_STROKE_REOPEN=str(int(action == "reopen")))
env["BC_STROKE_MAIN"] = str(base / "runtime" / "bc_pdf_vector_importer" / "main.rb")
env["BC_QA_LAUNCH_ID"] = uuid.uuid4().hex
if action == "import":
    shutil.copyfile(base / source, output / "source.pdf")

def start_button(window, pid):
    if (win32process.GetWindowThreadProcessId(window)[1] == pid and
            win32gui.GetWindowText(window) == "Welcome to SketchUp"):
        def click(child, unused):
            if win32gui.GetClassName(child) == "Button" and win32gui.GetWindowText(child) == "Start using SketchUp":
                win32gui.PostMessage(child, win32con.BM_CLICK, 0, 0)
        win32gui.EnumChildWindows(window, click, None)

key = winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\SketchUp\SketchUp 2017\PREFS", 0, winreg.KEY_READ | winreg.KEY_SET_VALUE)
setting = "RubyManager_DisablePlugins"
try:
    original = winreg.QueryValueEx(key, setting)
except FileNotFoundError:
    original = None
start = time.time()
try:
    winreg.SetValueEx(key, setting, 0, winreg.REG_DWORD, 1)
    exe = r"C:\Program Files\SketchUp\SketchUp 2017\SketchUp.exe"
    native_args = [exe, "-RubyStartup", str(base / "native.rb")]
    if action == "reopen" and "stairs" in name:
        env["BC_ALREADY_OPEN"] = "1"
        native_args += [str(output / "drawing.skp")]
    proc = subprocess.Popen(native_args, env=env)
    while proc.poll() is None:
        win32gui.EnumWindows(start_button, proc.pid)
        started = output / "ruby-started.txt"
        if started.exists() and started.read_text().strip() == str(proc.pid) and started.stat().st_mtime >= start-0.1:
            break
        if time.time() - start > (900 if action == "reopen" else 100):
            proc.terminate()
            raise RuntimeError("dedicated SketchUp startup did not reach the QA runner")
        time.sleep(1)
finally:
    if original is None:
        winreg.DeleteValue(key, setting)
    else:
        winreg.SetValueEx(key,setting,0,original[1],original[0])
    key.Close()
rc = proc.wait()
print("host exit", rc, flush=True)
end = output / "end.jsonl"
if not end.exists() or end.stat().st_mtime < start:
    raise RuntimeError("host exited before its completion receipt")
last = json.loads(end.read_text(encoding="utf8").splitlines()[-1])
assert last["qa_pid"] == proc.pid and last["qa_launch"] == env["BC_QA_LAUNCH_ID"]
assert last["reopen"] == env["BC_STROKE_REOPEN"]
print(name, action, rc, last, flush=True)
sys.exit(0 if rc == 0 and last.get("ok") else 1)
