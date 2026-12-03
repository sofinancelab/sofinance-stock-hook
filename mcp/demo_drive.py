#!/usr/bin/env python3
"""Drive the MCP server as two agents against a local Anvil demo pool.

Agent A rests a limit order. Agent B sends market swaps. The process checks that a
closed session does not fill the order, an open session fills it before the pool,
and a stale oracle charges the stale trading fee. No private key is read or printed.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import server

ROOT = pathlib.Path(__file__).resolve().parents[1]
MONDAY_OPEN = 1_782_135_000
LIMIT = 400_000_000_000_000
SWAP = 1_000_000_000_000_000


class DemoError(Exception):
    pass


def cast(args: list[str]) -> str:
    completed = subprocess.run(["cast", *args], check=False, capture_output=True, text=True)
    if completed.returncode != 0:
        raise DemoError((completed.stderr or completed.stdout or "cast failed").strip())
    return completed.stdout


def balance(rpc: str, token: str, account: str) -> int:
    text = cast(["call", token, "balanceOf(address)(uint256)", account, "--rpc-url", rpc])
    return int(text.split()[0])


def warp(rpc: str, timestamp: int) -> None:
    cast(["rpc", "evm_setNextBlockTimestamp", str(timestamp), "--rpc-url", rpc])
    cast(["rpc", "evm_mine", "--rpc-url", rpc])


def block_time(rpc: str) -> int:
    raw = cast(["rpc", "eth_getBlockByNumber", "latest", "false", "--rpc-url", rpc])
    timestamp = json.loads(raw)["timestamp"]
    return int(timestamp, 16)


def refresh_price(rpc: str, oracle: str, deployer: str) -> None:
    timestamp = block_time(rpc)
    cast(
        [
            "send",
            oracle,
            "set(int256,uint256)",
            "10000000000",
            str(timestamp),
            "--unlocked",
            "--from",
            deployer,
            "--rpc-url",
            rpc,
        ]
    )


def submit_vol(rpc: str, oracle: str, pool_id: str, deployer: str, prices: str) -> int:
    completed = subprocess.run(
        [
            sys.executable,
            str(ROOT / "keeper" / "volatility_keeper.py"),
            "--prices",
            prices,
            "--rpc-url",
            rpc,
            "--oracle",
            oracle,
            "--pool-id",
            pool_id,
            "--unlocked-address",
            deployer,
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    if completed.returncode != 0:
        raise DemoError(completed.stderr.strip() or "keeper failed")
    for line in completed.stdout.splitlines():
        if line.startswith("volatility_bps="):
            return int(line.split("=", 1)[1])
    raise DemoError("keeper did not print volatility_bps")


class Client:
    def __init__(self, proc: subprocess.Popen) -> None:
        self.proc = proc
        self.next_id = 1

    def request(self, method: str, params: dict) -> dict:
        ident = self.next_id
        self.next_id += 1
        self._write({"jsonrpc": "2.0", "id": ident, "method": method, "params": params})
        message = server.read_message(self.proc.stdout)
        if message is None:
            raise DemoError(self._stderr() or "MCP server closed the pipe")
        if "error" in message:
            raise DemoError(json.dumps(message["error"]))
        return message["result"]

    def notify(self, method: str) -> None:
        self._write({"jsonrpc": "2.0", "method": method})

    def tool(self, name: str, arguments: dict | None = None) -> dict:
        result = self.request("tools/call", {"name": name, "arguments": arguments or {}})
        text = result["content"][0]["text"]
        if result.get("isError"):
            raise DemoError(text)
        return json.loads(text)

    def _write(self, payload: dict) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(server.encode_message(payload))
        self.proc.stdin.flush()

    def _stderr(self) -> str:
        if self.proc.stderr is None:
            return ""
        return self.proc.stderr.read().decode()


def require(condition: bool, message: str) -> None:
    if not condition:
        raise DemoError(message)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--rpc-url", required=True)
    parser.add_argument("--deployment", required=True)
    args = parser.parse_args()

    doc = json.loads(pathlib.Path(args.deployment).read_text())
    env = os.environ.copy()
    env["MCP_RPC_URL"] = args.rpc_url
    env["MCP_DEPLOYMENT"] = str(pathlib.Path(args.deployment).resolve())
    env.pop("MCP_PRIVATE_KEY", None)
    env.pop("PRIVATE_KEY", None)
    proc = subprocess.Popen(
        [sys.executable, str(pathlib.Path(__file__).with_name("server.py"))],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    assert proc.stdin and proc.stdout
    try:
        _drive(proc, args.rpc_url, doc)
    except Exception:
        proc.kill()
        sys.stderr.write(proc.stderr.read().decode() if proc.stderr else "")
        raise
    else:
        proc.stdin.close()
        proc.wait(timeout=10)
    return 0


def _drive(proc: subprocess.Popen, rpc: str, doc: dict) -> None:
    client = Client(proc)
    init = client.request("initialize", {"protocolVersion": server.PROTOCOL, "capabilities": {}, "clientInfo": {"name": "demo", "version": "1"}})
    require(init["serverInfo"]["name"] == "stock-hours-hook", "unexpected server")
    client.notify("notifications/initialized")
    names = {tool["name"] for tool in client.request("tools/list", {})["tools"]}
    require(names == {tool["name"] for tool in server.TOOLS}, "tool list mismatch")

    closed = client.tool("get_pool_status")
    require(closed["regime"] == "closed", f"expected a closed session, got {closed['regime']}")
    require(closed["fee"] == 10_000, f"expected the 1.00% fee, got {closed['feeLabel']}")
    print(f"closed session fee {closed['feeLabel']}")

    placed = client.tool(
        "place_limit_order",
        {"account": doc["agentA"], "zeroForOne": False, "tick": 0, "amount": str(LIMIT)},
    )
    order_id = placed["orderId"]
    print(f"agent A resting order {order_id}")

    before = balance(rpc, doc["token1"], doc["agentB"])
    market = client.tool(
        "place_market_order",
        {"account": doc["agentB"], "zeroForOne": True, "amount": str(SWAP)},
    )
    require(market["fee"] == 10_000, f"closed swap fee {market['fee']}")
    resting = client.tool("get_order", {"orderId": order_id})
    require(resting["inputRemaining"] == LIMIT and resting["outputClaimable"] == 0, "closed session filled the order")
    closed_gain = balance(rpc, doc["token1"], doc["agentB"]) - before
    require(closed_gain > 0, "closed swap did not pay the taker")
    print(f"closed swap left the order resting and paid {closed_gain} of token1")

    warp(rpc, MONDAY_OPEN)
    refresh_price(rpc, doc["priceOracle"], doc["deployer"])
    opened = client.tool("get_pool_status")
    require(opened["regime"] == "open", f"expected the open session, got {opened['regime']}")
    require(opened["fee"] == 3_000, f"expected the 0.30% fee before the high print, got {opened['feeLabel']}")
    print(f"open session fee {opened['feeLabel']}")

    before = balance(rpc, doc["token1"], doc["agentB"])
    filled = client.tool(
        "place_market_order",
        {"account": doc["agentB"], "zeroForOne": True, "amount": str(SWAP)},
    )
    require(filled["regime"] == "open", f"fill swap regime {filled['regime']}")
    open_gain = balance(rpc, doc["token1"], doc["agentB"]) - before
    require(open_gain > closed_gain, f"no price improvement: open {open_gain} closed {closed_gain}")
    order = client.tool("get_order", {"orderId": order_id})
    require(order["inputRemaining"] == 0, f"order still resting with {order['inputRemaining']}")
    require(order["outputClaimable"] == LIMIT, f"claimable {order['outputClaimable']} != {LIMIT}")
    print(f"open swap filled the order first; taker received {open_gain} vs {closed_gain}")

    claim_token = doc["token0"]
    before_maker = balance(rpc, claim_token, doc["agentA"])
    client.tool("claim_limit_order", {"account": doc["agentA"], "orderId": order_id})
    claimed = balance(rpc, claim_token, doc["agentA"]) - before_maker
    require(claimed == LIMIT, f"claim paid {claimed}")
    done = client.tool("get_order", {"orderId": order_id})
    require(done["outputClaimable"] == 0, "claim did not clear the output")
    print(f"agent A claimed {claimed}")

    bps = submit_vol(rpc, doc["volatilityOracle"], doc["poolId"], doc["deployer"], str(ROOT / "keeper" / "examples" / "prices.csv"))
    high = client.tool("get_pool_status")
    require(high["regime"] == "open", f"high vol regime {high['regime']}")
    require(high["volatilityBps"] == bps, f"on-chain vol {high['volatilityBps']} != keeper {bps}")
    require(high["fee"] == 10_000, f"high vol fee {high['feeLabel']}")
    require(not high["volatilityStale"], "high vol print is stale")
    print(f"keeper vol {bps} bps raised the fee to {high['feeLabel']}")

    warp(rpc, block_time(rpc) + 2 * 60 * 60)
    stale = client.tool("get_pool_status")
    require(stale["regime"] == "stale", f"expected the stale regime, got {stale['regime']}")
    require(stale["fee"] == 30_000, f"expected the 3.00% fee, got {stale['feeLabel']}")
    print(f"stale oracle fee {stale['feeLabel']}")
    print("agent demo ok")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except DemoError as exc:
        print(f"demo failed: {exc}", file=sys.stderr)
        sys.exit(1)
