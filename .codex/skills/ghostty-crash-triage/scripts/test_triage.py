from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from triage import (
    Config,
    DsymMatch,
    EventSummary,
    GhosttyImage,
    TriageError,
    find_matching_binary,
    triage,
)


class SymbolicationArtifactTests(unittest.TestCase):
    def test_finds_executable_with_matching_uuid_and_arch(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            wrong_binary = root / "current" / "ghostty"
            matching_binary = root / "archive" / "ghostty"
            dsym_dwarf = (
                root
                / "archive"
                / "Ghostty.app.dSYM"
                / "Contents"
                / "Resources"
                / "DWARF"
                / "ghostty"
            )
            for candidate in (wrong_binary, matching_binary, dsym_dwarf):
                candidate.parent.mkdir(parents=True, exist_ok=True)
                candidate.touch()

            debug_id = "11111111-2222-3333-4444-555555555555"
            matching_uuid = debug_id.replace("-", "")

            def fake_dwarfdump(path: Path) -> list[tuple[str, str]]:
                if path in (matching_binary, dsym_dwarf):
                    return [("arm64", matching_uuid)]
                return [("arm64", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")]

            with mock.patch("triage.run_dwarfdump", side_effect=fake_dwarfdump):
                selected = find_matching_binary(debug_id, "arm64", [root])

            self.assertEqual(matching_binary, selected)

    def test_triage_rejects_mismatched_executable_for_matching_dsym(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            crash_file = root / "event.ghosttycrash"
            crash_file.write_bytes(b"envelope")
            mismatched_binary = root / "ghostty"
            mismatched_binary.touch()
            dsym_path = root / "archive" / "Ghostty.app.dSYM"
            event = EventSummary(
                event_id="event-id",
                timestamp="2026-08-24T00:00:00Z",
                level="fatal",
                release="test",
                environment="test",
                tags={},
                contexts={},
                ghostty_image=GhosttyImage(
                    code_file="ghostty",
                    debug_id="11111111-2222-3333-4444-555555555555",
                    image_addr="0x100000000",
                    image_size=1,
                ),
                minidump_filename="event.dmp",
            )

            with (
                mock.patch(
                    "triage.subprocess.run",
                    return_value=subprocess.CompletedProcess([], 0, "", ""),
                ),
                mock.patch("triage.parse_event_summary", return_value=event),
                mock.patch(
                    "triage.find_matching_dsym",
                    return_value=DsymMatch(
                        path=dsym_path,
                        uuid=event.ghostty_image.debug_id.replace("-", ""),
                        arch="arm64",
                        is_dsym_bundle=True,
                    ),
                ),
                mock.patch("triage.find_matching_binary", return_value=None),
            ):
                with self.assertRaisesRegex(
                    TriageError,
                    "UUID-matched ghostty executable",
                ):
                    triage(
                        crash_file,
                        root / "output",
                        [],
                        Config(dsym_search_paths=[str(root)]),
                    )


if __name__ == "__main__":
    unittest.main()
