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
smoke_pass = "PASS: live layout, canvas gestures, vault, mic, mute, muted recovery, auto-hide, background"
pair_pass = "PASS: Scan QR visibility, invalid clipboard, paste confirmation, re-pair"
display_swap_pass = "PASS: simulated second display swap, stale frame rejection and Skydive status"
workspace_pass = "PASS: per-computer mic preference, interrupted mic start, display, Fill and zoom restore"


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
                reason = next((line for line in lines if line.startswith("Failed:") and "R1:" not in line), "")
                raise SystemExit(f"Android demo check failed. {reason}")
            if display_pass not in lines:
                raise SystemExit("Android demo did not verify the display mode changes")
            if smoke_pass not in lines:
                raise SystemExit("Android demo did not verify the smoke checks")
            if pair_pass not in lines:
                raise SystemExit("Android demo did not verify clipboard pairing")
            if display_swap_pass not in lines:
                raise SystemExit("Android demo did not verify simulated display replacement and Skydive status")
            if workspace_pass not in lines:
                raise SystemExit("Android demo did not verify mic preferences and workspace restore")
        finally:
            host.terminate()
            host.wait()
        logs = host.stderr.read()
        # The forced socket loss cannot deliver a mute. The interrupted Start session must
        # remain muted until the explicit Unmute later in the test.
        starts = logs.count(b"simulated mic")
        mutes = logs.count(b"simulated mute")
        if (starts, mutes) != (5, 4):
            raise SystemExit(f"Host observed {starts} mic starts and {mutes} mutes. Expected 5 and 4.")
finally:
    run("reverse", "--remove", port)
print(display_pass)
print(smoke_pass)
print(pair_pass)
print(display_swap_pass)
print(workspace_pass)

# The instrumentation only saves frames from its verified synthetic session.
if output := os.environ.get("POCKETDIVE_TEST_SCREENSHOTS"):
    directory = Path(output)
    directory.mkdir(parents=True, exist_ok=True)
    for name in ("home", "pair", "live", "icon", "feature"):
        png = run("exec-out", "run-as", "app.pocketdive", "cat", f"files/{name}.png", capture_output=True)
        (directory / f"{name}.png").write_bytes(png.stdout)
