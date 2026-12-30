"""Run with: python3 Client/TaoS/LayoutChecks/video_call_smoke.py (PRODUCTS = the Mac's Debug products).

Two of the Apple clients' call engines (TaoCalls.swift, TaoCallVideo.swift) call each other through a
disposable loopback broker and a real livekit-server: video from the start, voice that turns into
video, a rejoin with a new token, an old app, a reconnect, and tracks that must be refused. The cameras are drawn
pictures and no microphone is published: no device, app UI, keychain, user database, production
endpoint or real identity is used. TAO_BROKER_BINARY names a built broker; else ../../../Server is built.
"""
from __future__ import annotations

import base64
import os
import shutil
import socket
import subprocess
import time
import urllib.request
from pathlib import Path

from saved_transport_smoke import ROOT, listening_port, stop

OUTPUT = Path(os.environ.get("OUTPUT", "/private/tmp/taos-video-live")).resolve()
PRODUCTS = Path(os.environ.get("PRODUCTS", str(ROOT / "build/macos/DerivedData/Build/Products/Debug"))).resolve()
LIVEKIT_SERVER = shutil.which("livekit-server") or "/opt/homebrew/bin/livekit-server"
KEY, SECRET = "devkey", "a-livekit-secret-of-at-least-32-bytes"
ADMIN_TOKEN = "video-smoke-admin-token-0123456789abcdef"


def free_ports(count: int) -> list[int]:
    """Local ports that are free for both TCP and UDP right now."""
    held: list[socket.socket] = []
    ports: list[int] = []
    while len(ports) < count:
        tcp = socket.create_server(("127.0.0.1", 0))
        held.append(tcp)
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        held.append(udp)
        try:
            udp.bind(("127.0.0.1", tcp.getsockname()[1]))
        except OSError:
            continue
        ports.append(tcp.getsockname()[1])
    for listener in held:
        listener.close()
    return ports


def wait_for_port(port: int, process: subprocess.Popen[bytes]) -> None:
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError("livekit-server exited before listening; see its log")
        try:
            socket.create_connection(("127.0.0.1", port), 0.2).close()
            return
        except OSError:
            time.sleep(0.1)  # Local child-server readiness only.
    raise TimeoutError("livekit-server did not begin listening")


def build_native(executable: Path, source: str = "VideoCallSmoke.swift") -> None:
    module_maps = sorted((PRODUCTS.parents[1] / "Intermediates.noindex" / "GeneratedModuleMaps").glob("*.modulemap"))
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-DDEBUG", "-target", f"{os.uname().machine}-apple-macos26.1",
        *[flag for module_map in module_maps for flag in ("-Xcc", f"-fmodule-map-file={module_map}")],
        "-I", str(PRODUCTS), "-F", str(PRODUCTS / "PackageFrameworks"), "-F", str(PRODUCTS),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/MacOS"),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/Frameworks"),
        str(PRODUCTS / "TaoS.app/Contents/MacOS/TaoS.debug.dylib"),
        str(Path(__file__).with_name(source)), "-o", str(executable),
    ], check=True)


def broker_binary() -> str:
    if named := os.environ.get("TAO_BROKER_BINARY"):
        return named
    subprocess.run(["cargo", "build", "--offline", "--locked", "--manifest-path", str(ROOT / "Server/Cargo.toml")], check=True)
    return str(ROOT / "Server/target/debug/tao-silence-server")


def main() -> None:
    os.umask(0o077)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    executable = OUTPUT / "video-native-smoke"
    build_native(executable)
    broker = broker_binary()
    run = OUTPUT / str(time.time_ns())
    home, temporary = run / "home", run / "temporary"
    home.mkdir(parents=True)
    temporary.mkdir()
    native_environment = os.environ.copy()
    native_environment.pop("TAOS_HERMETIC", None)
    native_environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(temporary) + "/")
    livekit_port, tcp_port, udp_port = free_ports(3)
    config = (
        f"port: {livekit_port}\nrtc:\n  tcp_port: {tcp_port}\n  udp_port: {udp_port}\n  use_external_ip: false\n"
        f"  stun_servers: ['127.0.0.1:{udp_port}']\nkeys:\n  {KEY}: {SECRET}\n"
    )
    environment = {key: value for key, value in os.environ.items() if not key.startswith("TAO_")}
    environment.update(
        TAO_ADMIN_TOKEN=ADMIN_TOKEN, TAO_DB=str(run / "broker.sqlite3"), TAO_FILE_DIRECTORY=str(run / "files"), TAO_BIND="127.0.0.1:0",
        TAO_BOT_MASTER_KEY=base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode(),
        TAO_LIVEKIT_URL=f"ws://127.0.0.1:{livekit_port}", TAO_LIVEKIT_API_KEY=KEY, TAO_LIVEKIT_API_SECRET=SECRET,
    )
    with (run / "broker.log").open("wb") as broker_log, (run / "livekit.log").open("wb") as livekit_log:
        livekit = subprocess.Popen(
            [LIVEKIT_SERVER, "--dev", "--bind", "127.0.0.1", "--node-ip", "127.0.0.1", "--config-body", config],
            stdout=livekit_log, stderr=subprocess.STDOUT)
        try:
            wait_for_port(livekit_port, livekit)
            process = subprocess.Popen([broker], cwd=run, env=environment, stdout=broker_log, stderr=subprocess.STDOUT)
            try:
                url = f"http://127.0.0.1:{listening_port(process)}"
                with urllib.request.urlopen(url + "/health", timeout=5) as response:
                    assert response.status == 200
                subprocess.run([
                    str(executable), url, KEY, SECRET, ADMIN_TOKEN, f"ws://127.0.0.1:{livekit_port}",
                ], env=native_environment, check=True, timeout=240)
            finally:
                stop(process)
        finally:
            stop(livekit)


if __name__ == "__main__":
    main()
