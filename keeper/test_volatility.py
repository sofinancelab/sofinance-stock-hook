#!/usr/bin/env python3
"""Unit tests for the volatility keeper. Standard library only."""

from __future__ import annotations

import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import volatility_keeper as vk

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "keeper" / "examples" / "prices.csv"
DAILY = [
    (1_781_703_000, 100.0),
    (1_781_789_400, 110.0),
    (1_781_875_800, 100.0),
    (1_781_962_200, 110.0),
    (1_782_048_600, 100.0),
]
POOL = "0x" + "11" * 32
ORACLE = "0x" + "22" * 20
SECRET = "0x" + "ab" * 32


class RealizedVolTest(unittest.TestCase):
    def test_alternating_daily_series_matches_the_fixture(self) -> None:
        result = vk.realized_vol_bps(DAILY)
        self.assertEqual(result.bps, 21_026)
        self.assertEqual(result.samples, 5)
        self.assertEqual(result.returns, 4)
        self.assertEqual(result.median_dt, 86_400)
        self.assertFalse(result.clamped)

    def test_csv_fixture_matches_the_in_memory_series(self) -> None:
        from_csv = vk.realized_vol_bps(vk.CsvPriceFeed(str(FIXTURE)).fetch())
        self.assertEqual(from_csv.bps, vk.realized_vol_bps(DAILY).bps)

    def test_unsorted_and_header_rows_do_not_change_the_result(self) -> None:
        shuffled = list(reversed(DAILY))
        self.assertEqual(vk.realized_vol_bps(shuffled).bps, 21_026)

    def test_constant_growth_is_zero(self) -> None:
        price = 100.0
        points = [(1_000, price)]
        for step in range(1, 5):
            price *= 1.01
            points.append((1_000 + step * 86_400, price))
        result = vk.realized_vol_bps(points)
        self.assertEqual(result.bps, 0)
        self.assertFalse(result.clamped)

    def test_window_uses_the_last_prices(self) -> None:
        result = vk.realized_vol_bps(DAILY, window=3)
        self.assertEqual(result.samples, 3)
        self.assertEqual(result.returns, 2)
        self.assertEqual(result.bps, 25_751)

    def test_huge_move_clamps_to_the_oracle_maximum(self) -> None:
        points = [(0, 1.0), (1, 1_000.0), (2, 1.0), (3, 1_000.0)]
        result = vk.realized_vol_bps(points, max_bps=100_000)
        self.assertTrue(result.clamped)
        self.assertEqual(result.bps, 100_000)
        self.assertGreater(result.raw_bps, 100_000)

    def test_rejects_short_or_non_positive_series(self) -> None:
        with self.assertRaises(ValueError):
            vk.realized_vol_bps(DAILY[:2])
        with self.assertRaises(ValueError):
            vk.realized_vol_bps([(1, 100.0), (2, 0.0), (3, 100.0), (4, 100.0)])
        with self.assertRaises(ValueError):
            vk.realized_vol_bps(DAILY, window=2)

    def test_zero_time_steps_are_skipped(self) -> None:
        points = [(1, 100.0), (1, 50.0), (86_401, 110.0), (172_801, 100.0), (259_201, 110.0)]
        result = vk.realized_vol_bps(points)
        self.assertGreaterEqual(result.returns, 2)
        self.assertGreater(result.bps, 0)


class CommandTest(unittest.TestCase):
    def test_dry_run_prints_bps_and_ignores_a_key_in_the_environment(self) -> None:
        stdout = io.StringIO()
        stderr = io.StringIO()
        previous = vk.os.environ.get(vk.ENV_PRIVATE_KEY)
        vk.os.environ[vk.ENV_PRIVATE_KEY] = SECRET
        try:
            with redirect_stdout(stdout), redirect_stderr(stderr):
                code = vk.main(["--prices", str(FIXTURE), "--dry-run", "--pool-id", POOL])
        finally:
            if previous is None:
                vk.os.environ.pop(vk.ENV_PRIVATE_KEY, None)
            else:
                vk.os.environ[vk.ENV_PRIVATE_KEY] = previous
        self.assertEqual(code, 0)
        text = stdout.getvalue()
        self.assertIn("volatility_bps=21026", text)
        self.assertNotIn(SECRET, text)
        self.assertNotIn(SECRET, stderr.getvalue())

    def test_submit_redacts_the_key_from_cast_output(self) -> None:
        seen: dict[str, list[str]] = {}

        class Completed:
            returncode = 1
            stdout = f"sending with {SECRET}"
            stderr = "rpc failed"

        def runner(command, check, capture_output, text):
            seen["command"] = command
            self.assertFalse(check)
            self.assertTrue(capture_output)
            self.assertTrue(text)
            return Completed()

        stdout = io.StringIO()
        stderr = io.StringIO()
        previous = vk.os.environ.get(vk.ENV_PRIVATE_KEY)
        vk.os.environ[vk.ENV_PRIVATE_KEY] = SECRET
        try:
            with redirect_stdout(stdout), redirect_stderr(stderr):
                code = vk.main(
                    [
                        "--prices",
                        str(FIXTURE),
                        "--rpc-url",
                        "http://127.0.0.1:18546",
                        "--oracle",
                        ORACLE,
                        "--pool-id",
                        POOL,
                    ],
                    runner=runner,
                )
        finally:
            if previous is None:
                vk.os.environ.pop(vk.ENV_PRIVATE_KEY, None)
            else:
                vk.os.environ[vk.ENV_PRIVATE_KEY] = previous

        self.assertEqual(code, 3)
        self.assertIn("--private-key", seen["command"])
        self.assertIn(SECRET, seen["command"])
        combined = stdout.getvalue() + stderr.getvalue()
        self.assertNotIn(SECRET, combined)
        self.assertIn("[redacted]", combined)
        self.assertIn("cast send failed", stderr.getvalue())

    def test_unlocked_address_does_not_put_a_key_on_the_command(self) -> None:
        seen: dict[str, list[str]] = {}

        class Completed:
            returncode = 0
            stdout = "ok"
            stderr = ""

        def runner(command, check, capture_output, text):
            seen["command"] = command
            return Completed()

        previous = vk.os.environ.get(vk.ENV_PRIVATE_KEY)
        vk.os.environ[vk.ENV_PRIVATE_KEY] = SECRET
        stdout = io.StringIO()
        try:
            with redirect_stdout(stdout):
                code = vk.main(
                    [
                        "--prices",
                        str(FIXTURE),
                        "--rpc-url",
                        "http://127.0.0.1:18546",
                        "--oracle",
                        ORACLE,
                        "--pool-id",
                        POOL,
                        "--unlocked-address",
                        "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266",
                    ],
                    runner=runner,
                )
        finally:
            if previous is None:
                vk.os.environ.pop(vk.ENV_PRIVATE_KEY, None)
            else:
                vk.os.environ[vk.ENV_PRIVATE_KEY] = previous

        self.assertEqual(code, 0)
        self.assertIn("submitted=true", stdout.getvalue())
        self.assertNotIn(SECRET, stdout.getvalue())
        self.assertIn("--unlocked", seen["command"])
        self.assertNotIn(SECRET, seen["command"])
        self.assertNotIn("--private-key", seen["command"])

    def test_cli_dry_run_process(self) -> None:
        completed = subprocess.run(
            [sys.executable, str(ROOT / "keeper" / "volatility_keeper.py"), "--prices", str(FIXTURE), "--dry-run"],
            check=False,
            capture_output=True,
            text=True,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn("volatility_bps=21026", completed.stdout)

    def test_bad_csv_exits_nonzero(self) -> None:
        with tempfile.NamedTemporaryFile("w", delete=False) as handle:
            handle.write("timestamp,price\n1,0\n2,1\n3,1\n")
            path = handle.name
        stderr = io.StringIO()
        with redirect_stderr(stderr):
            code = vk.main(["--prices", path, "--dry-run"])
        self.assertEqual(code, 2)
        self.assertIn("prices must be positive", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
