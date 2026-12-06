#!/usr/bin/env python3
"""Keeper and oracle-owner actions for the live demo.

These calls are not MCP tools. The StockHoursHook server cannot post volatility
or move the mock stock print. A private key is read from a secrets file and
passed only to cast. It is never printed.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import subprocess
import sys


def load_secret(path: str) -> str:
    data = json.loads(pathlib.Path(path).read_text())
    key = str(data.get("private_key") or data.get("privateKey") or "")
    if not key.startswith("0x") or len(key) != 66:
        raise SystemExit("secret file has no usable key")
    return key


def redact(text: str, secret: str) -> str:
    return text.replace(secret, "[redacted]").replace(secret[2:], "[redacted]")


def cast(args: list[str], secret: str) -> str:
    completed = subprocess.run(["cast", *args], check=False, capture_output=True, text=True)
    out = redact((completed.stdout or "") + (completed.stderr or ""), secret)
    if completed.returncode != 0:
        raise SystemExit(out.strip() or "cast failed")
    return completed.stdout


def tx_hash(text: str) -> str:
    found = []
    token = ""
    for chunk in text.replace("\n", " ").split():
        if chunk.startswith("0x") and len(chunk) == 66 and all(c in "0123456789abcdefABCDEF" for c in chunk[2:]):
            found.append(chunk)
        token = chunk
    if not found:
        raise SystemExit("cast send did not return a transaction hash")
    return found[-1]


def chain_time(rpc: str) -> int:
    raw = subprocess.check_output(["cast", "block", "latest", "--rpc-url", rpc, "-f", "timestamp"], text=True)
    return int(raw.strip().split()[0])


def main() -> int:
    parser = argparse.ArgumentParser(description="Send one keeper or oracle-owner transaction. Not an MCP tool.")
    parser.add_argument("--rpc", required=True)
    parser.add_argument("--deployment", required=True)
    parser.add_argument("--secret-file", default=None, help="Optional if PRIVATE_KEY is set. Never printed.")
    parser.add_argument("action", choices=["volatility", "age-print", "fresh-print"])
    parser.add_argument("value", nargs="?", default=None, help="bps for volatility")
    args = parser.parse_args()
    env_key = os.environ.get("PRIVATE_KEY") or os.environ.get("MCP_PRIVATE_KEY") or ""
    if env_key:
        if not env_key.startswith("0x") or len(env_key) != 66:
            raise SystemExit("PRIVATE_KEY is not a usable key")
        secret = env_key
    elif args.secret_file:
        secret = load_secret(args.secret_file)
    else:
        raise SystemExit("set PRIVATE_KEY or pass --secret-file")
    doc = json.loads(pathlib.Path(args.deployment).read_text())
    rpc = args.rpc
    print("KEEPER  not an MCP tool")
    if args.action == "volatility":
        if args.value is None:
            raise SystemExit("volatility needs a bps value")
        bps = int(args.value)
        print(f"action updateVolatility")
        print(f"volatilityBps {bps}")
        text = cast(
            [
                "send",
                doc["volatilityOracle"],
                "updateVolatility(bytes32,uint24)",
                doc["poolId"],
                str(bps),
                "--rpc-url",
                rpc,
                "--private-key",
                secret,
            ],
            secret,
        )
    else:
        now = chain_time(rpc)
        updated = now if args.action == "fresh-print" else now - 5 * 24 * 60 * 60
        print("action MockPriceOracle.set")
        print(f"updatedAt {updated}")
        text = cast(
            [
                "send",
                doc["oracle"],
                "set(int256,uint256)",
                "10000000000",
                str(updated),
                "--rpc-url",
                rpc,
                "--private-key",
                secret,
            ],
            secret,
        )
    print(f"tx {tx_hash(text)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
