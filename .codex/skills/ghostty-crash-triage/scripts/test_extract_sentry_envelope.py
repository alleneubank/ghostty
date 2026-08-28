from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from extract_sentry_envelope import EnvelopeError, extract_envelope, parse_envelope


def envelope_item(header: dict[str, object], payload: bytes) -> bytes:
    encoded_header = json.dumps(
        {**header, "length": len(payload)},
        separators=(",", ":"),
    ).encode()
    return encoded_header + b"\n" + payload + b"\n"


def write_envelope(path: Path, attachment_name: str) -> bytes:
    event_payload = json.dumps({"event_id": "test-event"}).encode()
    minidump_payload = b"minidump"
    path.write_bytes(
        b"{}\n"
        + envelope_item({"type": "event"}, event_payload)
        + envelope_item(
            {
                "type": "attachment",
                "attachment_type": "event.minidump",
                "filename": attachment_name,
            },
            minidump_payload,
        )
    )
    return minidump_payload


class ExtractEnvelopeTests(unittest.TestCase):
    def test_rejects_invalid_item_lengths(self) -> None:
        invalid_lengths: tuple[object, ...] = ("4", 4.0, True, -1, 1024)

        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for index, length in enumerate(invalid_lengths):
                with self.subTest(length=length):
                    envelope = root / f"invalid-{index}.ghosttycrash"
                    item_header = json.dumps(
                        {"type": "event", "length": length},
                        separators=(",", ":"),
                    ).encode()
                    envelope.write_bytes(b"{}\n" + item_header + b"\nbody")

                    with self.assertRaises(EnvelopeError):
                        parse_envelope(envelope)

    def test_rejects_attachment_path_traversal(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            envelope = root / "crash.ghosttycrash"
            output = root / "output"
            escaped = root / "escaped.dmp"
            write_envelope(envelope, "../escaped.dmp")

            with self.assertRaisesRegex(EnvelopeError, "unsafe attachment filename"):
                extract_envelope(envelope, output)

            self.assertFalse(escaped.exists())

    def test_extracts_safe_attachment_basename(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            envelope = root / "crash.ghosttycrash"
            output = root / "output"
            payload = write_envelope(envelope, "event.dmp")

            summary_path = extract_envelope(envelope, output)

            self.assertEqual(output / "event_summary.json", summary_path)
            self.assertEqual(payload, (output / "event.dmp").read_bytes())


if __name__ == "__main__":
    unittest.main()
