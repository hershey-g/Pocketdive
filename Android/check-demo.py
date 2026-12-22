"""Run on a disposable emulator with both debug APKs already loaded."""
import os
from pathlib import Path
import re
import subprocess

serial = os.environ["ANDROID_SERIAL"]
if not re.fullmatch(r"emulator-\d+", serial):
    raise SystemExit("Select a disposable Android emulator")
adb = ["adb", "-s", serial]
port = "tcp:49721"
binary = Path(os.environ["POCKETDIVE_DEMO"]).resolve(strict=True)


def run(*args, **options):
    return subprocess.run(adb + list(args), check=True, **options)


run("reverse", "--no-rebind", port, port)
try:
    with subprocess.Popen([binary, "-demo"], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as host:
        try:
            code = host.stdout.readline()
            if not code.startswith(b"R1:127.0.0.1:"):
                raise SystemExit("Could not start the synthetic host. Is TCP 49721 free?")
            # Keep the demo invitation off the clipboard, command line and logs.
            run("shell", "-T", "run-as app.pocketdive sh -c 'mkdir -p files && cat > files/demo'",
                input=code)
            result = run("shell", "am", "instrument", "-w",
                         "app.pocketdive.test/app.pocketdive.DemoCheck",
                         stdout=subprocess.PIPE, text=True, timeout=100)
            print(result.stdout)
            lines = result.stdout.splitlines()
            if "INSTRUMENTATION_CODE: -1" not in lines:
                raise SystemExit("Android demo check failed")
            if not any(line.endswith("PASS: display JPEGs Both 1616x500, Main 800x500, Both 1616x500")
                       for line in lines):
                raise SystemExit("Android demo did not verify the display mode changes")
        finally:
            host.terminate()
            host.wait()
        logs = host.stderr.read()
        if logs.count(b"simulated mic") != 3 or logs.count(b"simulated mute") != 3:
            raise SystemExit("Host did not observe all three mic and mute pairs")
finally:
    run("reverse", "--remove", port)
