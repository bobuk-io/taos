"""Run with: python3 Client/TaoS/LayoutChecks/accounts_smoke.py (PRODUCTS = the Mac's Debug products).

Two accounts of one Mac on two disposable loopback brokers, with real sign-outs (AccountsSmoke.swift,
docs/client.md "Several accounts"). No app UI, keychain, user database, production endpoint or real
identity is used. TAO_BROKER_BINARY names a built broker; else ../../../Server is built.
"""
from __future__ import annotations

import base64
import os
import plistlib
import subprocess
import time
import urllib.request
from pathlib import Path

from saved_transport_smoke import ADMIN_TOKEN, listening_port, stop
from video_call_smoke import broker_binary, build_native

OUTPUT = Path(os.environ.get("OUTPUT", "/private/tmp/taos-accounts-live")).resolve()


def main() -> None:
    os.umask(0o077)
    # The user notification centre answers only a process that has a bundle.
    contents = OUTPUT / "AccountsSmoke.app/Contents"
    (contents / "MacOS").mkdir(parents=True, exist_ok=True)
    executable = contents / "MacOS/AccountsSmoke"
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "io.taos.accounts-smoke", "CFBundleExecutable": executable.name, "CFBundlePackageType": "APPL", "LSUIElement": True}))
    build_native(executable, "AccountsSmoke.swift")
    broker = broker_binary()
    run = OUTPUT / str(time.time_ns())
    home, temporary = run / "home", run / "temporary"
    home.mkdir(parents=True)
    temporary.mkdir()
    native_environment = os.environ.copy()
    native_environment.pop("TAOS_HERMETIC", None)
    native_environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(temporary) + "/", FIXTURE_ADMIN_TOKEN=ADMIN_TOKEN)
    keys = run / "ephemeral-admins.json"
    admins = subprocess.run([str(executable), "keys", str(keys)], env=native_environment, check=True, capture_output=True, text=True).stdout.split()
    processes: list[subprocess.Popen[bytes]] = []
    try:
        urls = []
        for index, admin in enumerate(admins):
            environment = {key: value for key, value in os.environ.items() if not key.startswith("TAO_")}
            environment.update(
                TAO_ADMIN_TOKEN=ADMIN_TOKEN, TAO_ADMIN_ACCOUNT_ID=admin, TAO_DB=str(run / f"broker-{index}.sqlite3"),
                TAO_FILE_DIRECTORY=str(run / f"files-{index}"), TAO_BIND="127.0.0.1:0",
                TAO_BOT_MASTER_KEY=base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode())
            with (run / f"broker-{index}.log").open("wb") as log:
                processes.append(subprocess.Popen([broker], cwd=run, env=environment, stdout=log, stderr=subprocess.STDOUT))
            urls.append(f"http://127.0.0.1:{listening_port(processes[-1])}")
            with urllib.request.urlopen(urls[-1] + "/health", timeout=5) as response:
                assert response.status == 200
        subprocess.run([str(executable), "run", str(keys), *urls], env=native_environment, check=True, timeout=240)
    finally:
        for process in processes:
            stop(process)
        keys.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
