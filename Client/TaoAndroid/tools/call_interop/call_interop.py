"""Android's calls against the Apple clients' own call engine, through a real livekit-server and a broker.

    ANDROID_SERIAL=emulator-5590 PRODUCTS=…/Build/Products/Debug python3 tools/call_interop/call_interop.py [--no-build]

Runs `TaoCallInteropTest` (the room), `TaoCallAppTest` (the whole app) and `TaoCallAgentAppTest` (a call with a bot of
the Bot library, `agent_bot.py`) on an emulator while `ApplePeer.swift`, which links the Mac app's Debug products, is
the other side of its calls. Everything is on this computer: the emulator reaches the loopback ports through
`adb reverse`, and media goes over LiveKit's TCP port. Tones and drawings stand in for microphones and cameras.
TAO_BROKER_BINARY names a built broker; else ../../../Server is built. BOT_PYTHON names a Python with the library's `calls` extra (else Bot/.venv; without either that class is left
out). TEST picks a class, or one method as `class#method`. With --no-build, APP_APK and TEST_APK name another pair of APKs:
a release build's. A release talks to its broker over TLS only: TLS_PEM names a certificate for 127.0.0.1 with its key, which that
build must be made to trust, and to allow plain HTTP to 127.0.0.1 for LiveKit and this script.
"""
from __future__ import annotations

import asyncio
import base64
import http.server
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
ANDROID = HERE.parents[1]
OUTPUT = Path(os.environ.get("OUTPUT", "/private/tmp/taos-call-interop")).resolve()
PRODUCTS = Path(os.environ.get("PRODUCTS", str(ROOT / "build/macos/DerivedData/Build/Products/Debug"))).resolve()
LIVEKIT_SERVER = shutil.which("livekit-server") or "/opt/homebrew/bin/livekit-server"
SERIAL = os.environ.get("ANDROID_SERIAL", "")
KEY, SECRET = "devkey", "a-livekit-secret-of-at-least-32-bytes"
AGENT_TEST = "team.oranges.tao.TaoCallAgentAppTest"
ADMIN_TOKEN = "call-interop-admin-token-0123456789abcdef"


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
            raise RuntimeError("a server exited before listening; see its log")
        try:
            socket.create_connection(("127.0.0.1", port), 0.2).close()
            return
        except OSError:
            time.sleep(0.1)
    raise TimeoutError("a server did not begin listening")


def stop(process: subprocess.Popen) -> None:
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=8)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=3)


def build_peer(executable: Path) -> None:
    source = HERE / "ApplePeer.swift"
    engine = PRODUCTS / "TaoS.app/Contents/MacOS/TaoS.debug.dylib"
    if executable.exists() and executable.stat().st_mtime > max(source.stat().st_mtime, engine.stat().st_mtime):
        return
    module_maps = sorted((PRODUCTS.parents[1] / "Intermediates.noindex" / "GeneratedModuleMaps").glob("*.modulemap"))
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-DDEBUG", "-target", f"{os.uname().machine}-apple-macos26.1",
        *[flag for module_map in module_maps for flag in ("-Xcc", f"-fmodule-map-file={module_map}")],
        "-I", str(PRODUCTS), "-F", str(PRODUCTS / "PackageFrameworks"), "-F", str(PRODUCTS),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/MacOS"),
        "-Xlinker", "-rpath", "-Xlinker", str(PRODUCTS / "TaoS.app/Contents/Frameworks"),
        str(engine), str(source), "-o", str(executable),
    ], check=True)


def broker_binary() -> str:
    if named := os.environ.get("TAO_BROKER_BINARY"):
        return named
    subprocess.run(["cargo", "build", "--offline", "--locked", "--manifest-path", str(ROOT / "Server/Cargo.toml")], check=True)
    return str(ROOT / "Server/target/debug/tao-silence-server")


class Peer:
    """The Apple side: a command in, its state out."""

    def __init__(self, executable: Path, url: str, run: Path) -> None:
        home = run / "home"
        temporary = run / "temporary"
        home.mkdir()
        temporary.mkdir()
        environment = os.environ.copy()
        environment.pop("TAOS_HERMETIC", None)
        environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(temporary) + "/")
        self.log = (run / "peer.log").open("w")
        self.process = subprocess.Popen([str(executable), url, ADMIN_TOKEN], env=environment, text=True,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log)
        self.lock = threading.Lock()
        self.first = self._answer()

    def _answer(self) -> str:
        assert self.process.stdout
        for line in self.process.stdout:
            self.log.write(line)
            self.log.flush()
            if line.startswith("PEER "):
                return line[5:]
        raise RuntimeError("the Apple peer is gone; see peer.log")

    def run(self, command: str) -> str:
        with self.lock:
            assert self.process.stdin
            self.process.stdin.write(command.replace("\n", " ") + "\n")
            self.process.stdin.flush()
            return self._answer()


def bot_python() -> str | None:
    named = os.environ.get("BOT_PYTHON") or str(ROOT / "Bot/.venv/bin/python")
    found = subprocess.run([named, "-c", "import livekit.rtc"], check=False, capture_output=True).returncode == 0 if Path(named).exists() else False
    return named if found else None


class AgentBot:
    """The bot that talks: its account, and a log the test's result is read against."""

    def __init__(self, python: str, url: str, run: Path) -> None:
        self.path = run / "agent.log"
        self.log = self.path.open("wb")
        self.process = subprocess.Popen([python, "-u", str(HERE / "agent_bot.py"), url, ADMIN_TOKEN, str(run)], stdout=self.log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 40
        while time.monotonic() < deadline and self.process.poll() is None:
            for line in self.path.read_text().splitlines():
                if line.startswith("PEER "):
                    self.account_id = json.loads(line[5:])["account_id"]
                    return
            time.sleep(0.2)
        raise RuntimeError("the bot did not start; see agent.log")


def control_server(peer: Peer) -> http.server.ThreadingHTTPServer:
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            body = self.rfile.read(int(self.headers["content-length"])).decode()
            try:
                answer = (peer.run(body) if json.loads(body).get("do") != "state" else peer.run('{"do":"state"}')).encode()
                self.send_response(200)
            except Exception as error:  # noqa: BLE001 - the test reads it
                answer = str(error).encode()
                self.send_response(500)
            self.send_header("content-length", str(len(answer)))
            self.end_headers()
            self.wfile.write(answer)

        def log_message(self, *arguments: object) -> None:
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def tls_front(pem: str, port: int) -> int:
    """TLS on a port of its own in front of the broker's."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(pem)

    async def pump(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            while data := await reader.read(65536):
                writer.write(data)
                await writer.drain()
        except OSError:
            pass
        finally:
            writer.close()

    async def serve(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        inner_reader, inner_writer = await asyncio.open_connection("127.0.0.1", port)
        await asyncio.gather(pump(reader, inner_writer), pump(inner_reader, writer))

    loop = asyncio.new_event_loop()
    server = loop.run_until_complete(asyncio.start_server(serve, "127.0.0.1", 0, ssl=context))
    threading.Thread(target=loop.run_forever, daemon=True).start()
    return server.sockets[0].getsockname()[1]


def adb(*arguments: str, **options) -> subprocess.CompletedProcess:
    return subprocess.run(["adb", "-s", SERIAL, *arguments], check=True, **options)


def main() -> int:
    if not SERIAL.startswith("emulator-"):
        raise SystemExit("ANDROID_SERIAL must name an emulator: the test installs and clears the app")
    os.umask(0o077)
    OUTPUT.mkdir(parents=True, exist_ok=True)
    executable = OUTPUT / "apple-peer"
    build_peer(executable)
    broker = broker_binary()
    if "--no-build" not in sys.argv:
        subprocess.run(["./gradlew", ":app:assembleDebug", ":app:assembleDebugAndroidTest", "-q"], cwd=ANDROID, check=True)
    apks = ANDROID / "app/build/outputs/apk"
    for apk in (os.environ.get("APP_APK", apks / "debug/app-debug.apk"), os.environ.get("TEST_APK", apks / "androidTest/debug/app-debug-androidTest.apk")):
        adb("install", "-r", "-g", str(apk), stdout=subprocess.DEVNULL)
    run = OUTPUT / str(time.time_ns())
    run.mkdir()
    livekit_port, tcp_port, udp_port, broker_port = free_ports(4)
    config = (
        f"port: {livekit_port}\nrtc:\n  tcp_port: {tcp_port}\n  udp_port: {udp_port}\n  use_external_ip: false\n"
        f"  stun_servers: ['127.0.0.1:{udp_port}']\nkeys:\n  {KEY}: {SECRET}\n"
    )
    environment = {key: value for key, value in os.environ.items() if not key.startswith("TAO_")}
    environment.update(
        TAO_ADMIN_TOKEN=ADMIN_TOKEN, TAO_DB=str(run / "broker.sqlite3"), TAO_FILE_DIRECTORY=str(run / "files"),
        TAO_BIND=f"127.0.0.1:{broker_port}", TAO_BOT_MASTER_KEY=base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode(),
        TAO_LIVEKIT_URL=f"ws://127.0.0.1:{livekit_port}", TAO_LIVEKIT_API_KEY=KEY, TAO_LIVEKIT_API_SECRET=SECRET,
    )
    processes: list[subprocess.Popen] = []
    reversed_ports: list[int] = []
    try:
        with (run / "livekit.log").open("wb") as log:
            processes.append(subprocess.Popen([LIVEKIT_SERVER, "--dev", "--bind", "127.0.0.1", "--node-ip", "127.0.0.1", "--config-body", config],
                                              stdout=log, stderr=subprocess.STDOUT))
        wait_for_port(livekit_port, processes[-1])
        with (run / "broker.log").open("wb") as log:
            processes.append(subprocess.Popen([broker], cwd=run, env=environment, stdout=log, stderr=subprocess.STDOUT))
        wait_for_port(broker_port, processes[-1])
        peer = Peer(executable, f"http://127.0.0.1:{broker_port}", run)
        processes.append(peer.process)
        control = control_server(peer)
        phone_port = tls_front(pem, broker_port) if (pem := os.environ.get("TLS_PEM")) else broker_port
        for port in (livekit_port, tcp_port, phone_port, control.server_address[1]):
            adb("reverse", f"tcp:{port}", f"tcp:{port}", stdout=subprocess.DEVNULL)
            reversed_ports.append(port)
        adb("logcat", "-c")
        # The room alone, and the whole app with its engine, notification, service and screen. Each in a process of its
        # own: the app's one call center gets the test's microphone and camera when it is made.
        tests = [os.environ["TEST"]] if os.environ.get("TEST") else ["team.oranges.tao.TaoCallInteropTest", "team.oranges.tao.TaoCallAppTest", AGENT_TEST]
        bot = None
        if any(test.startswith(AGENT_TEST) for test in tests):
            if python := bot_python():
                bot = AgentBot(python, f"http://127.0.0.1:{broker_port}", run)
                processes.append(bot.process)
            else:
                print("no Python with the Bot library's calls extra (BOT_PYTHON): the call with a bot is left out")
                tests = [test for test in tests if not test.startswith(AGENT_TEST)]
        output = ""
        passed = True
        for test in tests:
            result = adb("shell", "am", "instrument", "-w", "-r", "-e", "class", test,
                         "-e", "taoBroker", f"{'https' if pem else 'http'}://127.0.0.1:{phone_port}", "-e", "taoControl", f"http://127.0.0.1:{control.server_address[1]}",
                         "-e", "taoAdminToken", ADMIN_TOKEN, "-e", "taoLiveKit", f"ws://127.0.0.1:{livekit_port}", "-e", "taoLiveKitKey", KEY,
                         "-e", "taoLiveKitSecret", SECRET, *(["-e", "taoAgent", bot.account_id] if bot else []),
                         "team.oranges.tao.test/androidx.test.runner.AndroidJUnitRunner", capture_output=True, text=True, timeout=900)
            output += result.stdout
            passed = passed and "OK (" in result.stdout and "FAILURES" not in result.stdout
        if bot:
            # The bot library's own word that the packet from this phone was understood, not that it heard someone speak.
            tapped = bot.path.read_text().count("interrupted by a tap")
            print(f"the bot was interrupted by a tap: {tapped}")
            passed = passed and tapped > 0
        subprocess.run(["adb", "-s", SERIAL, "pull", "/sdcard/Android/data/team.oranges.tao/files/calls", str(run / "screens")], check=False, capture_output=True)
        # Nothing of these accounts, nor of the app lock the tests set off, stays for the other instrumented tests.
        subprocess.run(["adb", "-s", SERIAL, "shell", "pm", "clear", "team.oranges.tao"], check=False, capture_output=True)
        (run / "instrumentation.log").write_text(output)
        (run / "logcat.log").write_text(adb("logcat", "-d", capture_output=True, text=True, errors="replace").stdout)
        print("\n".join(line for line in output.splitlines() if not line.startswith(("INSTRUMENTATION_STATUS: id", "INSTRUMENTATION_STATUS: num"))))
        print(f"logs: {run}")
        return 0 if passed else 1
    finally:
        for port in reversed_ports:
            subprocess.run(["adb", "-s", SERIAL, "reverse", "--remove", f"tcp:{port}"], check=False)
        for process in reversed(processes):
            stop(process)


if __name__ == "__main__":
    sys.exit(main())
