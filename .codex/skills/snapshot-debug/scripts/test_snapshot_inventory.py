#!/usr/bin/env python3

import pathlib
import struct
import tempfile
import unittest

from snapshot_inventory import parse_manifest


MANIFEST = struct.Struct("<4sHQBBHHIqQ32sQ32s")


class ParseManifestTest(unittest.TestCase):
    def test_parses_current_gssm_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            session_dir = pathlib.Path(temp_dir) / "surface-id"
            session_dir.mkdir()
            manifest_path = session_dir / "manifest"
            ready_digest = bytes(range(32))
            history_digest = bytes(reversed(range(32)))
            manifest_path.write_bytes(
                MANIFEST.pack(
                    b"GSSM",
                    1,
                    42,
                    1,
                    0,
                    120,
                    40,
                    7,
                    1_777_000_000,
                    4_096,
                    ready_digest,
                    8_192,
                    history_digest,
                )
            )

            parsed = parse_manifest(manifest_path)

            self.assertIsNotNone(parsed)
            assert parsed is not None
            self.assertEqual(parsed["uuid"], "surface-id")
            self.assertEqual(parsed["generation"], 42)
            self.assertEqual(parsed["ready_slot"], 1)
            self.assertEqual(parsed["history_slot"], 0)
            self.assertEqual(parsed["cols"], 120)
            self.assertEqual(parsed["rows"], 40)
            self.assertEqual(parsed["history_pages"], 7)
            self.assertEqual(parsed["timestamp"], 1_777_000_000)
            self.assertEqual(parsed["ready_size"], 4_096)
            self.assertEqual(parsed["ready_digest"], ready_digest.hex())
            self.assertEqual(parsed["history_size"], 8_192)
            self.assertEqual(parsed["history_digest"], history_digest.hex())


if __name__ == "__main__":
    unittest.main()
