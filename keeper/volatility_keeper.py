#!/usr/bin/env python3
"""Windowed realized volatility, and a local submit path for VolatilityOracle.

The number is annualized realized volatility in basis points (10_000 bps is 100%).
It is the input to StockHoursHook's trading fee. This file uses the Python standard
library only. It does not print a private key.
"""

from __future__ import annotations

import argparse
import csv
import math
import os
import subprocess
import sys
from dataclasses import dataclass

# 365 * 24 * 60 * 60. The token trades outside the NYSE session, so the year is
# a full calendar year rather than a 252-session year.
SECONDS_PER_YEAR = 31_536_000
DEFAULT_MAX_BPS = 100_000
ENV_PRIVATE_KEY = "KEEPER_PRIVATE_KEY"


class PriceFeed:
    """Source of (unix timestamp, price) points. Replace this to read another feed."""

    def fetch(self) -> list[tuple[int, float]]:
        raise NotImplementedError


class CsvPriceFeed(PriceFeed):
    """CSV with `timestamp,price`. A header or a row starting with # is skipped."""

    def __init__(self, path: str) -> None:
        self.path = path

    def fetch(self) -> list[tuple[int, float]]:
        points: list[tuple[int, float]] = []
        with open(self.path, newline="") as handle:
            for row in csv.reader(handle):
                if not row:
                    continue
                first = row[0].strip()
                if not first or first.startswith("#"):
                    continue
                if first.lower() in {"timestamp", "time", "ts"}:
                    continue
                if len(row) < 2:
                    raise ValueError(f"expected timestamp,price; got {row!r}")
                points.append((int(first), float(row[1].strip())))
        return points


class SeriesPriceFeed(PriceFeed):
    """In-memory series for a dry-run or a unit test."""

    def __init__(self, points: list[tuple[int, float]]) -> None:
        self.points = list(points)

    def fetch(self) -> list[tuple[int, float]]:
        return list(self.points)


@dataclass(frozen=True)
class VolResult:
    bps: int
    raw_bps: float
    samples: int
    returns: int
    median_dt: int
    clamped: bool


def realized_vol_bps(
    points: list[tuple[int, float]],
    window: int | None = None,
    max_bps: int = DEFAULT_MAX_BPS,
) -> VolResult:
    """Sample standard deviation of log returns, annualized from the median step.

    `window` keeps the last N prices after sorting by time. Steps with a non-positive
    price raise. Steps with a zero or negative time delta are skipped. Fewer than two
    usable returns raises. A result above `max_bps` is clamped so the oracle write
    can still land at the contract maximum.
    """

    if window is not None and window < 3:
        raise ValueError("window must be at least 3 prices")
    if max_bps < 0:
        raise ValueError("max_bps must be non-negative")

    ordered = sorted(points, key=lambda item: item[0])
    if window is not None:
        ordered = ordered[-window:]
    if len(ordered) < 3:
        raise ValueError("need at least 3 prices")

    returns: list[float] = []
    deltas: list[int] = []
    for (left_time, left_price), (right_time, right_price) in zip(ordered, ordered[1:]):
        if left_price <= 0 or right_price <= 0:
            raise ValueError("prices must be positive")
        delta = right_time - left_time
        if delta <= 0:
            continue
        returns.append(math.log(right_price / left_price))
        deltas.append(delta)
    if len(returns) < 2:
        raise ValueError("need at least 2 positive time steps")

    mean = sum(returns) / len(returns)
    variance = sum((item - mean) ** 2 for item in returns) / (len(returns) - 1)
    median_dt = _median_int(deltas)
    sigma = math.sqrt(variance) * math.sqrt(SECONDS_PER_YEAR / median_dt)
    raw_bps = sigma * 10_000
    bps = int(round(raw_bps))
    if bps < 0:
        bps = 0
    clamped = bps > max_bps
    if clamped:
        bps = max_bps
    return VolResult(
        bps=bps,
        raw_bps=raw_bps,
        samples=len(ordered),
        returns=len(returns),
        median_dt=median_dt,
        clamped=clamped,
    )


def _median_int(values: list[int]) -> int:
    ordered = sorted(values)
    mid = len(ordered) // 2
    if len(ordered) % 2 == 1:
        return ordered[mid]
    return int(round((ordered[mid - 1] + ordered[mid]) / 2))


def format_result(result: VolResult, pool_id: str | None) -> str:
    lines = [
        f"volatility_bps={result.bps}",
        f"raw_bps={result.raw_bps:.6f}",
        f"samples={result.samples}",
        f"returns={result.returns}",
        f"median_dt={result.median_dt}",
        f"clamped={'true' if result.clamped else 'false'}",
    ]
    if pool_id:
        lines.append(f"pool_id={pool_id}")
    return "\n".join(lines)


def cast_command(
    oracle: str,
    pool_id: str,
    bps: int,
    rpc_url: str,
    unlocked_address: str | None,
    private_key: str | None,
) -> list[str]:
    command = [
        "cast",
        "send",
        oracle,
        "updateVolatility(bytes32,uint24)",
        pool_id,
        str(bps),
        "--rpc-url",
        rpc_url,
    ]
    if unlocked_address:
        command.extend(["--unlocked", "--from", unlocked_address])
    elif private_key:
        command.extend(["--private-key", private_key])
    else:
        raise ValueError(f"set {ENV_PRIVATE_KEY} or pass --unlocked-address")
    return command


def redact(text: str, secret: str | None) -> str:
    if not secret or not text:
        return text
    return text.replace(secret, "[redacted]")


def _is_address(value: str) -> bool:
    body = value[2:] if value.startswith("0x") else ""
    return len(body) == 40 and all(char in "0123456789abcdefABCDEF" for char in body)


def _is_pool_id(value: str) -> bool:
    body = value[2:] if value.startswith("0x") else ""
    return len(body) == 64 and all(char in "0123456789abcdefABCDEF" for char in body)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Compute realized volatility and optionally submit it.")
    parser.add_argument("--prices", required=True, help="CSV file of timestamp,price")
    parser.add_argument("--window", type=int, default=None, help="Use the last N prices. Default: all")
    parser.add_argument("--max-bps", type=int, default=DEFAULT_MAX_BPS, help="Clamp submitted bps to this maximum")
    parser.add_argument("--dry-run", action="store_true", help="Print the result and do not send a transaction")
    parser.add_argument("--rpc-url", default=None, help="Required unless --dry-run")
    parser.add_argument("--oracle", default=None, help="VolatilityOracle address")
    parser.add_argument("--pool-id", default=None, help="32-byte pool id, 0x plus 64 hex characters")
    parser.add_argument(
        "--unlocked-address",
        default=None,
        help="Send from this unlocked account. Use this on local Anvil. No key is read.",
    )
    return parser


def main(argv: list[str] | None = None, runner=subprocess.run) -> int:
    args = build_parser().parse_args(argv)
    private_key = os.environ.get(ENV_PRIVATE_KEY) or None
    try:
        result = realized_vol_bps(CsvPriceFeed(args.prices).fetch(), window=args.window, max_bps=args.max_bps)
    except (OSError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.pool_id is not None and not _is_pool_id(args.pool_id):
        print("error: pool id must be 0x plus 64 hex characters", file=sys.stderr)
        return 2

    print(format_result(result, args.pool_id))
    if args.dry_run:
        return 0

    if not args.rpc_url or not args.oracle or not args.pool_id:
        print("error: --rpc-url, --oracle, and --pool-id are required to submit", file=sys.stderr)
        return 2
    if not _is_address(args.oracle):
        print("error: oracle must be an address", file=sys.stderr)
        return 2
    if args.unlocked_address is not None and not _is_address(args.unlocked_address):
        print("error: unlocked address must be an address", file=sys.stderr)
        return 2

    try:
        # An unlocked account wins, so a key sitting in the environment is not sent.
        key_for_cast = None if args.unlocked_address else private_key
        command = cast_command(
            args.oracle, args.pool_id, result.bps, args.rpc_url, args.unlocked_address, key_for_cast
        )
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    completed = runner(command, check=False, capture_output=True, text=True)
    stdout = redact(getattr(completed, "stdout", "") or "", private_key)
    stderr = redact(getattr(completed, "stderr", "") or "", private_key)
    if completed.returncode != 0:
        if stdout:
            print(stdout, file=sys.stderr)
        if stderr:
            print(stderr, file=sys.stderr)
        print("error: cast send failed", file=sys.stderr)
        return 3
    print("submitted=true")
    return 0


if __name__ == "__main__":
    sys.exit(main())
