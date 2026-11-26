#!/usr/bin/env python3
"""Fill initializeTx in deployments/base-sepolia.json from the Forge broadcast receipt.

Forge prepares the script's transactions before it sends them, so DeployBaseSepolia
cannot see the hash while it is running. Run this after `forge script --broadcast`.
It checks the receipt is the owner key's direct PoolManager.initialize and that the
pool key in the log matches the file. It does not send a transaction.
"""

from __future__ import annotations

import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEPLOYMENT = ROOT / "deployments" / "base-sepolia.json"
BROADCAST = ROOT / "broadcast" / "DeployBaseSepolia.s.sol" / "84532" / "run-latest.json"

INITIALIZE_TOPIC = "0xdd466e674ea557f56295e2d0218a125ea4b4f0f6f3307b95f85e6110838d6438"
POOL_INITIALIZED_TOPIC = "0xebcc9ffea17e08841d7588f2ecd87720e1cfb444bb3b5e662c4a5005c3c94ab2"


def _lower(value: str) -> str:
    return value.lower()


def _topic_address(topic: str) -> str:
    raw = topic.lower().removeprefix("0x")
    return "0x" + raw[-40:]


def _parse_pool_key(encoded: str) -> tuple[str, str, int, int, str]:
    inner = encoded.strip()
    if inner.startswith("(") and inner.endswith(")"):
        inner = inner[1:-1]
    parts = [part.strip() for part in inner.split(",")]
    if len(parts) != 5:
        raise SystemExit(f"initialize pool key did not have 5 fields: {encoded}")
    currency0, currency1, fee, tick_spacing, hooks = parts
    return _lower(currency0), _lower(currency1), int(fee), int(tick_spacing), _lower(hooks)


def _status_ok(status) -> bool:
    if isinstance(status, str):
        return int(status, 16) == 1
    return int(status) == 1


def main() -> None:
    if not DEPLOYMENT.is_file():
        raise SystemExit(f"missing {DEPLOYMENT}. Run DeployBaseSepolia first.")
    if not BROADCAST.is_file():
        raise SystemExit(f"missing {BROADCAST}. Re-run the script with --broadcast.")

    deployment = json.loads(DEPLOYMENT.read_text())
    broadcast = json.loads(BROADCAST.read_text())
    receipts = {item["transactionHash"].lower(): item for item in broadcast["receipts"]}

    pool_manager = _lower(deployment["poolManager"])
    initialize = None
    for tx in broadcast["transactions"]:
        function = tx.get("function") or ""
        sent_to = _lower((tx.get("transaction") or {}).get("to") or "")
        # The call is on IPoolManager, so Forge leaves contractName empty.
        if function.startswith("initialize(") and sent_to == pool_manager:
            initialize = tx
            break
    if initialize is None:
        raise SystemExit("broadcast has no PoolManager.initialize transaction")

    tx_hash = initialize["hash"]
    receipt = receipts.get(tx_hash.lower())
    if receipt is None:
        raise SystemExit(f"no receipt for initialize tx {tx_hash}")
    if not _status_ok(receipt["status"]):
        raise SystemExit(f"initialize tx {tx_hash} failed")

    sent_to = _lower(initialize["transaction"]["to"])
    if sent_to != pool_manager:
        raise SystemExit(f"initialize was sent to {sent_to}, not PoolManager {pool_manager}")
    sender = _lower(initialize["transaction"]["from"])
    if sender != _lower(deployment["owner"]):
        raise SystemExit(f"initialize sender {sender} is not the owner {deployment['owner']}")

    currency0, currency1, fee, tick_spacing, hooks = _parse_pool_key(initialize["arguments"][0])
    pool_key = deployment["poolKey"]
    expected = (
        _lower(pool_key["currency0"]),
        _lower(pool_key["currency1"]),
        int(pool_key["fee"], 16),
        int(pool_key["tickSpacing"]),
        _lower(pool_key["hooks"]),
    )
    actual = (currency0, currency1, fee, tick_spacing, hooks)
    if actual != expected:
        raise SystemExit(f"initialize PoolKey {actual} does not match the deployment file {expected}")
    if _lower(deployment["hook"]) != hooks:
        raise SystemExit("poolKey.hooks is not the deployed hook")

    pool_id = _lower(deployment["poolId"])
    saw_initialize = False
    saw_pool_initialized = False
    for log in receipt["logs"]:
        topics = [topic.lower() for topic in log["topics"]]
        if topics[0] == INITIALIZE_TOPIC:
            saw_initialize = True
            if topics[1] != pool_id:
                raise SystemExit("Initialize event pool id does not match the deployment file")
            if _topic_address(topics[2]) != currency0 or _topic_address(topics[3]) != currency1:
                raise SystemExit("Initialize event currencies do not match the deployment file")
        if topics[0] == POOL_INITIALIZED_TOPIC:
            saw_pool_initialized = True
            if topics[1] != pool_id:
                raise SystemExit("PoolInitialized pool id does not match the deployment file")
    if not saw_initialize or not saw_pool_initialized:
        raise SystemExit("initialize receipt is missing Initialize or PoolInitialized")

    deployment["initializeTx"] = tx_hash
    DEPLOYMENT.write_text(json.dumps(deployment, indent=2) + "\n")
    print("hook", deployment["hook"])
    print("currency0", pool_key["currency0"])
    print("currency1", pool_key["currency1"])
    print("fee", pool_key["fee"])
    print("tickSpacing", pool_key["tickSpacing"])
    print("hooks", pool_key["hooks"])
    print("poolId", deployment["poolId"])
    print("initializeTx", tx_hash)


if __name__ == "__main__":
    main()
