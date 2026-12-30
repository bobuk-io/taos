"""Run with: python3 Client/TaoS/LayoutChecks/group_transport_smoke.py (PRODUCTS = the Mac's Debug products).

The Apple clients' shared group code (TaoGroupChats.swift) against a disposable loopback Rust broker
whose server admin is a key made for this run only: docs/group-chats.md §6, phase 2a. No app UI,
keychain, user database, production endpoint or real identity is used.
"""
from __future__ import annotations

import os
import subprocess
import time
import urllib.request
from pathlib import Path

from saved_transport_smoke import ADMIN_TOKEN, BROKER, ROOT, SERVER, listening_port, stop

OUTPUT = Path(os.environ.get("OUTPUT", "/private/tmp/taos-group-live")).resolve()
PRODUCTS = Path(os.environ.get("PRODUCTS", str(ROOT / "build/macos/DerivedData/Build/Products/Debug"))).resolve()


def main() -> None:
    os.umask(0o077)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    executable = OUTPUT / "group-native-smoke"
    module_maps = sorted((PRODUCTS.parents[1] / "Intermediates.noindex" / "GeneratedModuleMaps").glob("*.modulemap"))
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-DDEBUG", "-target", f"{os.uname().machine}-apple-macos26.1",
        *[flag for module_map in module_maps for flag in ("-Xcc", f"-fmodule-map-file={module_map}")],
        "-I", str(PRODUCTS), "-F", str(PRODUCTS / "PackageFrameworks"),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/MacOS"),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/Frameworks"),
        str(PRODUCTS / "TaoS.app/Contents/MacOS/TaoS.debug.dylib"),
        str(Path(__file__).with_name("GroupTransportSmoke.swift")), "-o", str(executable),
    ], check=True)
    subprocess.run(["cargo", "build", "--offline", "--locked", "--manifest-path", str(SERVER / "Cargo.toml")], check=True)
    run = OUTPUT / str(time.time_ns())
    run.mkdir()
    home, temporary = run / "home", run / "temporary"
    home.mkdir(); temporary.mkdir()
    native_environment = os.environ.copy()
    native_environment.pop("TAOS_HERMETIC", None)
    native_environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(temporary) + "/",
                              FIXTURE_ADMIN_TOKEN=ADMIN_TOKEN)
    keys = run / "ephemeral-admin.json"
    admin_id = subprocess.run([str(executable), "keys", str(keys)], env=native_environment, check=True,
                              capture_output=True, text=True).stdout.strip()
    environment = os.environ.copy()
    for secret in ("TAO_ADMIN_TOKEN", "TAO_BOT_MASTER_KEY", "OPENROUTER_API_KEY", "TAO_GROUP_BOT_ACCOUNT_ID"):
        environment.pop(secret, None)
    environment.update(TAO_DB=str(run / "broker.sqlite3"), TAO_BIND="127.0.0.1:0", TAO_ADMIN_ACCOUNT_ID=admin_id,
                       TAO_ADMIN_TOKEN=ADMIN_TOKEN)
    environment.pop("TAO_FILE_DIRECTORY", None)
    with (run / "broker.log").open("wb") as log:
        process = subprocess.Popen([str(BROKER)], cwd=SERVER,
                                   env=environment, stdout=log, stderr=subprocess.STDOUT)
        try:
            url = f"http://127.0.0.1:{listening_port(process)}"
            with urllib.request.urlopen(url + "/health", timeout=5) as response:
                assert response.status == 200
            subprocess.run([str(executable), "run", str(keys), url], env=native_environment, check=True)
        finally:
            stop(process)
            keys.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
