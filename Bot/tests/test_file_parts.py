"""Big files in parts (docs/protocol.md "Big files in parts", ``blob.parts``): a file whose
ciphertext does not fit one upload goes as parts of at most 64 MiB, each an ordinary encrypted file
under the file's one key with its own nonce; the reader checks every part and the total. A file that
fits keeps one ``file_id`` and no ``parts``.

The last test sends a 200 MiB file through a build of the real broker beside this library
(``cd ../Server && cargo build --release``) and is skipped without one."""

from __future__ import annotations

import asyncio
import hashlib
import os
import subprocess
import tempfile
import unittest
import urllib.error
from pathlib import Path
from typing import Any
from unittest import mock

from test_calls_e2e import BROKER_MISSING, broker_command, free_ports, wait_for_port

import tao_bot.files as files
from tao_bot import FileBlob, FilePart, TaoBotClient, TaoBotRequestError
from tao_bot.app import Attachment, attachment_payload, message_attachments, register_with_reconnect
from tao_bot.crypto import AccountKeys
from tao_bot.protocol import attachment_file_ids, b64encode, json_bytes
from tao_bot.testing import FakeBroker

KEY = b64encode(bytes(32))
ID = "0123456789abcdef0123456789abcdef"
DIGEST = "a" * 64


def small_parts(size: int = 1000):
    """Parts of ``size`` plaintext bytes, so the logic runs on kilobytes, not on 64 MiB."""
    return mock.patch.object(files, "PART_PLAINTEXT_BYTES", size)


class DescriptorTests(unittest.TestCase):
    def test_a_file_in_parts_round_trips_with_the_first_part_repeated_on_top(self) -> None:
        parts = (
            FilePart(ID, DIGEST, 64 * 1024 * 1024),
            FilePart("f" * 32, "b" * 64, 1028),
        )
        blob = FileBlob(ID, KEY, DIGEST, 64 * 1024 * 1024 - 28 + 1000, parts)
        payload = blob.as_payload()
        self.assertEqual(payload["file_id"], ID)
        self.assertEqual(payload["sha256"], DIGEST)
        self.assertEqual(payload["size_bytes"], 64 * 1024 * 1024 - 28 + 1000)
        self.assertEqual(
            payload["parts"],
            [
                {"file_id": ID, "sha256": DIGEST, "size_bytes": 64 * 1024 * 1024},
                {"file_id": "f" * 32, "sha256": "b" * 64, "size_bytes": 1028},
            ],
        )
        self.assertEqual(FileBlob.from_payload(payload), blob)
        self.assertEqual(blob.file_ids, (ID, "f" * 32))
        self.assertEqual(
            [(one.file_id, one.sha256, one.size_bytes, one.parts) for one in blob.part_blobs()],
            [(ID, DIGEST, 64 * 1024 * 1024 - 28, None), ("f" * 32, "b" * 64, 1000, None)],
        )

    def test_more_than_five_hundred_parts_are_refused(self) -> None:
        # docs/protocol.md "Big files in parts": at most 500 parts; a forged count is refused
        # before anything walks it.
        def payload(count: int) -> dict[str, Any]:
            parts = [{"file_id": f"{index:032x}", "sha256": DIGEST, "size_bytes": 38} for index in range(count)]
            return {"key_b64": KEY, "size_bytes": 10 * count, "parts": parts}

        self.assertEqual(files.MAX_PARTS, 500)
        self.assertEqual(len(FileBlob.from_payload(payload(500)).file_ids), 500)
        for count in (501, 5000):
            with self.assertRaises(ValueError):
                FileBlob.from_payload(payload(count))

    def test_the_reader_goes_by_the_parts_and_takes_a_descriptor_without_the_top_ids(self) -> None:
        payload = {
            "key_b64": KEY,
            "size_bytes": 10,
            "parts": [{"file_id": ID, "sha256": DIGEST, "size_bytes": 38}],
        }
        self.assertEqual(FileBlob.from_payload(payload).file_id, ID)
        payload.update(file_id="f" * 32, sha256="b" * 64)
        self.assertEqual(FileBlob.from_payload(payload).sha256, DIGEST)

    def test_a_small_file_keeps_its_one_file_id_and_no_parts(self) -> None:
        blob = FileBlob(ID, KEY, DIGEST, 3)
        self.assertNotIn("parts", blob.as_payload())
        self.assertEqual(blob.file_ids, (ID,))
        self.assertEqual(blob.part_blobs(), (blob,))
        with self.assertRaises(ValueError):
            FileBlob(ID, KEY, DIGEST, 64 * 1024 * 1024 - 27)

    def test_parts_that_do_not_add_up_or_repeat_are_refused(self) -> None:
        good = {"file_id": ID, "sha256": DIGEST, "size_bytes": 38}
        for parts, size in (
            ([], 0),
            ([good], 11),
            ([good, dict(good)], 20),
            ([{**good, "size_bytes": 27}], 0),
            ([{**good, "size_bytes": 64 * 1024 * 1024 + 1}], 64 * 1024 * 1024 - 27),
            ([{**good, "file_id": "ABC"}], 10),
            ([{**good, "sha256": None}], 10),
            ("parts", 10),
        ):
            with self.subTest(parts=parts), self.assertRaises((ValueError, TypeError)):
                FileBlob.from_payload({"key_b64": KEY, "size_bytes": size, "parts": parts})

    def test_the_file_ids_hint_names_every_part_in_order(self) -> None:
        blob = FileBlob(
            ID, KEY, DIGEST, 20, (FilePart(ID, DIGEST, 38), FilePart("f" * 32, DIGEST, 38))
        )
        small = FileBlob("e" * 32, KEY, DIGEST, 1)
        plaintext = json_bytes(
            {
                "version": "v1",
                "kind": "tao-silence-message",
                "attachments": [
                    attachment_payload(Attachment("file", "big.bin", "application/octet-stream", blob=blob)),
                    attachment_payload(Attachment("image", "a.png", "image/png", blob=small)),
                ],
            }
        )
        self.assertEqual(attachment_file_ids(plaintext), (ID, "f" * 32, "e" * 32))
        parsed = message_attachments(
            [attachment_payload(Attachment("file", "big.bin", "application/octet-stream", blob=blob))]
        )
        self.assertEqual(parsed[0].blob, blob)


class TransferTests(unittest.TestCase):
    def test_a_big_file_goes_in_parts_under_one_key_and_comes_back_whole(self) -> None:
        broker = FakeBroker(AccountKeys.generate())
        data = os.urandom(2500)
        with small_parts():
            blob = asyncio.run(broker.upload_encrypted_file("peer", data))
            self.assertEqual(asyncio.run(broker.download_encrypted_file(blob)), data)
        assert blob.parts is not None
        self.assertEqual([part.size_bytes for part in blob.parts], [1028, 1028, 528])
        self.assertEqual(blob.size_bytes, 2500)
        self.assertEqual((blob.file_id, blob.sha256), (blob.parts[0].file_id, blob.parts[0].sha256))
        nonces = {broker.files[part.file_id][:12] for part in blob.parts}
        self.assertEqual(len(nonces), 3, "each part has its own nonce")
        for part in blob.parts:
            self.assertEqual(hashlib.sha256(broker.files[part.file_id]).hexdigest(), part.sha256)

    def test_a_file_that_fits_one_upload_goes_as_one(self) -> None:
        broker = FakeBroker(AccountKeys.generate())
        with small_parts():
            blob = asyncio.run(broker.upload_encrypted_file("peer", os.urandom(1000)))
            self.assertIsNone(blob.parts)
            self.assertEqual(len(broker.files), 1)
            two = asyncio.run(broker.upload_encrypted_file("peer", os.urandom(1001)))
        assert two.parts is not None
        self.assertEqual([part.size_bytes for part in two.parts], [1028, 29])

    def test_a_part_that_changed_or_went_missing_fails_the_file(self) -> None:
        broker = FakeBroker(AccountKeys.generate())
        with small_parts():
            blob = asyncio.run(broker.upload_encrypted_file("peer", os.urandom(2500)))
            assert blob.parts is not None
            first, second = blob.parts[0].file_id, blob.parts[1].file_id
            original = broker.files[second]
            broker.files[second] = broker.files[first]
            with self.assertRaises(ValueError):
                asyncio.run(broker.download_encrypted_file(blob))
            broker.files[second] = original[:-1] + bytes([original[-1] ^ 1])
            with self.assertRaises(ValueError):
                asyncio.run(broker.download_encrypted_file(blob))
            del broker.files[second]
            with self.assertRaises(TaoBotRequestError):
                asyncio.run(broker.download_encrypted_file(blob))
            # Parts out of order: each still checks, but the descriptor is signed and decides.
            swapped = FileBlob.from_payload(
                {**blob.as_payload(), "parts": [p.as_payload() for p in reversed(blob.parts)]}
            )
            self.assertNotEqual(swapped.file_ids, blob.file_ids)

    def test_a_part_whose_transfer_breaks_off_is_sent_and_fetched_again_on_its_own(self) -> None:
        stored: dict[str, bytes] = {}
        uploads: list[int] = []
        failures = {"upload": 2, "fetch": 1}

        async def upload(ciphertext: bytes) -> dict[str, Any]:
            uploads.append(len(ciphertext))
            if len(uploads) == 2 and failures["upload"]:
                failures["upload"] -= 1
                uploads.pop()
                raise urllib.error.URLError("connection reset")
            file_id = os.urandom(16).hex()
            stored[file_id] = ciphertext
            return {
                "file_id": file_id,
                "sha256": hashlib.sha256(ciphertext).hexdigest(),
                "size_bytes": len(ciphertext),
            }

        fetched: list[str] = []

        async def fetch(one: FileBlob) -> bytes:
            fetched.append(one.file_id)
            if len(fetched) == 2 and failures["fetch"]:
                failures["fetch"] -= 1
                raise TimeoutError("timed out")
            return stored[one.file_id]

        data = os.urandom(2100)
        with small_parts(), mock.patch("asyncio.sleep", new=mock.AsyncMock()):
            blob = asyncio.run(files.upload_file(data, upload))
            self.assertEqual(asyncio.run(files.download_file(blob, fetch)), data)
        self.assertEqual(uploads, [1028, 1028, 128], "only the broken part went again")
        assert blob.parts is not None
        self.assertEqual(fetched[0], blob.parts[0].file_id)
        self.assertEqual(fetched[1:3], [blob.parts[1].file_id] * 2)

    def test_the_broker_refusing_a_part_is_not_retried(self) -> None:
        calls = 0

        async def upload(ciphertext: bytes) -> dict[str, Any]:
            nonlocal calls
            calls += 1
            raise TaoBotRequestError(403, {"error": "forbidden"})

        with small_parts(), self.assertRaises(TaoBotRequestError):
            asyncio.run(files.upload_file(os.urandom(1500), upload))
        self.assertEqual(calls, 1)

    def test_a_receipt_for_other_bytes_is_refused(self) -> None:
        async def upload(ciphertext: bytes) -> dict[str, Any]:
            return {"file_id": ID, "sha256": DIGEST, "size_bytes": len(ciphertext)}

        with small_parts(), self.assertRaises(ValueError):
            asyncio.run(files.upload_file(os.urandom(1500), upload))


def broker_missing() -> str | None:
    return BROKER_MISSING if broker_command() is None else None


ADMIN_TOKEN = "file-parts-e2e-admin-token-0123456789abcdef"


@unittest.skipIf(broker_missing() is not None, broker_missing() or "")
class RealBrokerTests(unittest.TestCase):
    """A 200 MiB file through the real broker: three full parts and a fourth with the rest."""

    def test_a_200_mib_file_goes_in_parts_and_opens(self) -> None:
        with tempfile.TemporaryDirectory(prefix="tao-file-parts-e2e-") as directory:
            workdir = Path(directory)
            (port,) = free_ports(1)
            environment = {k: v for k, v in os.environ.items() if not k.startswith("TAO_")}
            environment.update(
                TAO_BIND=f"127.0.0.1:{port}",
                TAO_DB=str(workdir / "broker.sqlite3"),
                TAO_FILE_DIRECTORY=str(workdir / "files"),
                TAO_ADMIN_TOKEN=ADMIN_TOKEN,
            )
            command = broker_command()
            assert command is not None
            with (workdir / "broker.log").open("wb") as log:
                process = subprocess.Popen(
                    command, env=environment, cwd=workdir, stdout=log, stderr=subprocess.STDOUT
                )
                try:
                    wait_for_port(port, process, seconds=60)
                    self.round_trip(f"http://127.0.0.1:{port}")
                finally:
                    process.terminate()
                    try:
                        process.wait(10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(5)

    def round_trip(self, base_url: str) -> None:
        client = TaoBotClient(base_url, AccountKeys.generate(), "bot-device", admin_token=ADMIN_TOKEN)
        asyncio.run(register_with_reconnect(client, "Parts Bot", None))
        own = client.keys.account_id
        data = os.urandom(200 * 1024 * 1024)
        blob = asyncio.run(client.upload_encrypted_file(own, data))
        assert blob.parts is not None
        part = 64 * 1024 * 1024
        self.assertEqual(
            [p.size_bytes for p in blob.parts], [part, part, part, len(data) - 3 * (part - 28) + 28]
        )
        self.assertEqual(asyncio.run(client.download_encrypted_file(blob)), data)
        # As the payload of a message carries it: parsed back, it opens the same.
        parsed = FileBlob.from_payload(blob.as_payload())
        self.assertEqual(asyncio.run(client.download_encrypted_file(parsed)), data)
        # A file of 64 MiB less the 28 bytes of nonce and tag still goes as one.
        fits = os.urandom(part - 28)
        single = asyncio.run(client.upload_encrypted_file(own, fits))
        self.assertIsNone(single.parts)
        self.assertEqual(asyncio.run(client.download_encrypted_file(single)), fits)


if __name__ == "__main__":
    unittest.main()
