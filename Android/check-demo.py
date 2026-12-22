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
display_pass = "PASS: display JPEGs Both 1616x500, Main 800x500, Both 1616x500"
smoke_pass = "PASS: sample gestures, vault, JPEG, mic, mute, muted recovery, auto-hide, background"
pair_pass = "PASS: Scan QR visibility, invalid clipboard, paste confirmation, re-pair"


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
            # Deliver the fixture over stdin. Instrumentation uses and clears the emulator clipboard.
            run("shell", "-T", "run-as app.pocketdive sh -c 'mkdir -p files && cat > files/demo'",
                input=code)
            result = run("shell", "am", "instrument", "-w", "-r",
                         "app.pocketdive.test/app.pocketdive.DemoCheck",
                         capture_output=True, text=True, timeout=135)
            lines = {line.removeprefix("INSTRUMENTATION_RESULT: stream=")
                     for line in result.stdout.splitlines()}
            if "INSTRUMENTATION_CODE: -1" not in lines:
                raise SystemExit("Android demo check failed")
            if display_pass not in lines:
                raise SystemExit("Android demo did not verify the display mode changes")
            if smoke_pass not in lines:
                raise SystemExit("Android demo did not verify the smoke checks")
            if pair_pass not in lines:
                raise SystemExit("Android demo did not verify clipboard pairing")
        finally:
            host.terminate()
            host.wait()
        logs = host.stderr.read()
        if logs.count(b"simulated mic") != 4 or logs.count(b"simulated mute") != 3:
            raise SystemExit("Host did not observe four mic starts and three explicit mutes")
finally:
    run("reverse", "--remove", port)
print(display_pass)
print(smoke_pass)
print(pair_pass)
