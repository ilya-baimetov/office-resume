"""Observe an installed-menu test without interacting with the desktop."""
from contextlib import ExitStack, contextmanager
from pathlib import Path
import subprocess
from tempfile import mkdtemp
import time


@contextmanager
def observe_menu_prompts(report_dir, hosts=("Word", "Excel", "Powerpoint", "Outlook"), *, expected_processes=2):
    """Yield when observers are ready. Keep content-free per-host reports after exit."""
    if expected_processes not in (1, 2):
        raise ValueError("Expected one process for a single phase or two for a quit and relaunch")
    report_dir = Path(report_dir)
    report_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    run = Path(mkdtemp(prefix="menu-prompts-", dir=report_dir))
    binary = run / "observer"
    stop = run / "stop"
    source = Path(__file__).resolve().parents[1] / "scripts" / "observe-word-prompts.swift"
    subprocess.run(["swiftc", source, "-o", binary], check=True, timeout=60)
    print(f"Menu prompt reports: {run}", flush=True)
    processes = {}
    with ExitStack() as files:
        try:
            for host in hosts:
                if host not in ("Word", "Excel", "Powerpoint", "Outlook"):
                    raise ValueError("Unknown Office host")
                path = run / f"{host}.txt"
                log = files.enter_context(path.open("x"))
                processes[path] = subprocess.Popen(
                    [binary, stop, f"com.microsoft.{host}", str(expected_processes)],
                    stdout=log, stderr=log)
            deadline = time.monotonic() + 15
            while not all(path.read_text().startswith("ready\n") for path in processes):
                if time.monotonic() >= deadline or any(p.poll() is not None for p in processes.values()):
                    raise RuntimeError(f"Prompt observer could not start. See {run}")
                time.sleep(0.05)
            yield run
        finally:
            stop.touch()
            # Signal all witnesses together before waiting for any one host.
            for path, proc in processes.items():
                try:
                    proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                print(path.read_text().strip(), flush=True)
            binary.unlink(missing_ok=True)
            stop.unlink(missing_ok=True)
        failed = [path.stem for path, proc in processes.items() if proc.returncode != 0]
        if failed:
            raise RuntimeError(f"Prompt-free operation was not verified for {', '.join(failed)}. See {run}")
