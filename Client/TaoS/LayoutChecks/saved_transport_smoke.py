"""Run with: uv run --project Bot python Client/TaoS/LayoutChecks/saved_transport_smoke.py.

Uses existing project dependencies, a disposable loopback broker and temporary homes only.
No app UI/keychain, user database, production endpoint or real identity is used.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import secrets
import socket
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
OUTPUT = Path(os.environ.get("OUTPUT", "/private/tmp/taos-saved-live")).resolve()
PRODUCTS = Path(os.environ.get("PRODUCTS", "/private/tmp/taos-mac-derived/Build/Products/Debug")).resolve()
# The broker's sources, and where cargo builds them (another worktree's, for a broker under way).
SERVER = Path(os.environ.get("SERVER", ROOT / "Server")).resolve()
# The disposable broker's operator token: only it registers an account without an invitation.
ADMIN_TOKEN = secrets.token_hex(32)
BROKER = Path(os.environ.get("CARGO_TARGET_DIR", SERVER / "target")).resolve() / "debug/tao-silence-server"


def listening_port(process: subprocess.Popen[bytes]) -> int:
    deadline = time.monotonic() + 25
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError("Disposable broker exited before listening; see its log")
        result = subprocess.run(["lsof", "-nP", "-a", "-p", str(process.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"], capture_output=True, text=True, check=False)
        for line in result.stdout.splitlines():
            if line.startswith("n127.0.0.1:"):
                return int(line.rsplit(":", 1)[1])
        time.sleep(0.05)  # Local child-server readiness only, never a subagent poll.
    raise TimeoutError("Disposable broker did not begin listening")


class CuttingProxy:
    """Forwards loopback TCP to the broker and cuts the first whole-file response (`GET /v1/files/…`
    without `Range`) after `cut_after` bytes, so the native client has to resume it with `Range`."""

    def __init__(self, target_port: int, cut_after: int = 1 << 20) -> None:
        self.target_port = target_port
        self.cut_after = cut_after
        self.cuts = 0
        self.ranges: list[str] = []
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self) -> None:
        while True:
            try:
                client, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(client,), daemon=True).start()

    def _serve(self, client: socket.socket) -> None:
        upstream = socket.create_connection(("127.0.0.1", self.target_port))
        state = {"cut": False, "sent": 0}

        def close() -> None:
            for end in (client, upstream):
                try:
                    end.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                end.close()

        def requests() -> None:
            try:
                while data := client.recv(65536):
                    head = data.decode("latin-1").lower()
                    if head.startswith("get /v1/files/"):
                        if "\r\nrange: bytes=" in head:
                            self.ranges.append(head.split("\r\nrange: ", 1)[1].split("\r\n", 1)[0])
                        elif self.cuts == 0:
                            state.update(cut=True, sent=0)
                    upstream.sendall(data)
            except OSError:
                pass

        threading.Thread(target=requests, daemon=True).start()
        try:
            while data := upstream.recv(65536):
                if state["cut"]:
                    left = self.cut_after - state["sent"]
                    if len(data) >= left:
                        client.sendall(data[:left])
                        self.cuts += 1
                        state["cut"] = False
                        break
                    state["sent"] += len(data)
                client.sendall(data)
        except OSError:
            pass
        close()

    def close(self) -> None:
        self.listener.close()


def stop(process: subprocess.Popen[bytes]) -> None:
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=8)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=3)


def main() -> None:
    os.umask(0o077)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    executable = OUTPUT / "saved-native-smoke"
    # The app's Swift packages bring C modules (LiveKit's protobuf, FFI); importing the app module needs
    # their generated module maps, which Xcode keeps beside the products.
    module_maps = sorted((PRODUCTS.parents[1] / "Intermediates.noindex" / "GeneratedModuleMaps").glob("*.modulemap"))
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-DDEBUG", "-target", f"{os.uname().machine}-apple-macos26.1",
        *[flag for module_map in module_maps for flag in ("-Xcc", f"-fmodule-map-file={module_map}")],
        "-I", str(PRODUCTS), "-F", str(PRODUCTS / "PackageFrameworks"),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/MacOS"),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/Frameworks"),
        str(PRODUCTS / "TaoS.app/Contents/MacOS/TaoS.debug.dylib"),
        str(Path(__file__).with_name("SavedTransportSmoke.swift")), "-o", str(executable),
    ], check=True)
    subprocess.run(["cargo", "build", "--offline", "--locked", "--manifest-path", str(SERVER / "Cargo.toml")], check=True)
    sys.path.insert(0, str(ROOT / "Bot"))
    from tao_bot.files import FileBlob, decrypt_file

    name = "broker"
    directory = OUTPUT / name
    directory.mkdir(exist_ok=True)
    # Fresh run-specific DB/state, so a rerun cannot accidentally reuse a previous fixture.
    run = directory / str(time.time_ns())
    run.mkdir()
    environment = os.environ.copy()
    for secret in ("TAO_ADMIN_TOKEN", "TAO_BOT_MASTER_KEY", "OPENROUTER_API_KEY"):
        environment.pop(secret, None)
    environment.update(TAO_DB=str(run / "broker.sqlite3"), TAO_HISTORY_LIMIT="1", TAO_ADMIN_TOKEN=ADMIN_TOKEN)
    environment.pop("TAO_FILE_DIRECTORY", None)
    environment.pop("TAO_FILE_MAX_BYTES", None)
    environment.pop("TAO_FILE_OWNER_QUOTA_BYTES", None)
    command = [str(BROKER)]
    environment["TAO_BIND"] = "127.0.0.1:0"
    manifest_path = run / "ephemeral-native-identity.json"
    with (run / "broker.log").open("wb") as log:
        process = subprocess.Popen(command, cwd=SERVER, env=environment, stdout=log, stderr=subprocess.STDOUT)
        try:
            port = listening_port(process)
            url = f"http://127.0.0.1:{port}"
            with urllib.request.urlopen(url + "/health", timeout=5) as response:
                assert response.status == 200
            home, temporary = run / "home", run / "temporary"
            home.mkdir(); temporary.mkdir()
            native_environment = os.environ.copy()
            native_environment.pop("TAOS_HERMETIC", None)
            native_environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(temporary) + "/",
                                      FIXTURE_ADMIN_TOKEN=ADMIN_TOKEN)
            proxy = CuttingProxy(port)
            try:
                subprocess.run(
                    [str(executable), url, str(manifest_path), f"http://127.0.0.1:{proxy.port}", "online"],
                    env=native_environment,
                    check=True,
                )
            finally:
                proxy.close()
            assert proxy.cuts == 1 and proxy.ranges, (proxy.cuts, proxy.ranges)
            print(f"{name}: proxy cut one download, the client resumed with {proxy.ranges}", flush=True)
            manifest = json.loads(manifest_path.read_text())
            reference = FileBlob.from_payload(manifest["reference"])
            stored = (run / "files" / manifest["accountID"] / "saved" / (reference.file_id + ".enc")).read_bytes()
            assert decrypt_file(stored, reference) == base64.b64decode(manifest["expected"])
            assert b"native private file fixture" not in stored
            print(f"{name}: native CryptoKit -> Python SDK AES-GCM interoperability passed", flush=True)
            # The 200 MiB file in parts, made by Swift, opens part by part with the bot library.
            parted = FileBlob.from_payload(manifest["partsReference"])
            assert parted.parts is not None and len(parted.parts) == 4, parted
            joined = hashlib.sha256()
            for part in parted.part_blobs():
                joined.update(decrypt_file((run / "files" / manifest["accountID"] / "saved" / (part.file_id + ".enc")).read_bytes(), part))
            assert joined.hexdigest() == manifest["partsDigest"]
            print(f"{name}: native 200 MiB file in parts -> Python SDK interoperability passed", flush=True)
            stop(process)
            # Same account/server cache namespace; no broker remains to satisfy a hidden GET.
            subprocess.run([str(executable), url, str(manifest_path), "offline"], env=native_environment, check=True)
            print(f"{name}: real two-device Saved, retention, encrypted file and pinned-offline smoke passed", flush=True)
        finally:
            stop(process)
            manifest_path.unlink(missing_ok=True)  # Remove disposable signing/encryption keys.


if __name__ == "__main__":
    main()
