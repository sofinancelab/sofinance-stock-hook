#!/usr/bin/env python3
"""Unit tests for the StockHoursHook MCP server. No RPC and no private key on disk."""

from __future__ import annotations

import io
import json
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import server

HOOK = "0x1111111111111111111111111111111111111111"
TOKEN0 = "0x2222222222222222222222222222222222222222"
TOKEN1 = "0x3333333333333333333333333333333333333333"
ROUTER = "0x4444444444444444444444444444444444444444"
AGENT = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"
POOL = "0x" + "ab" * 32
SECRET = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
TX = "0x" + "cd" * 32


def deployment(directory: str) -> str:
    path = pathlib.Path(directory) / "demo.json"
    path.write_text(
        json.dumps(
            {
                "poolId": POOL,
                "hook": HOOK,
                "token0": TOKEN0,
                "token1": TOKEN1,
                "swapRouter": ROUTER,
                "symbol0": "tTSLA",
                "symbol1": "tTSLAx",
                "poolKey": {
                    "currency0": TOKEN0,
                    "currency1": TOKEN1,
                    "fee": "0x800000",
                    "tickSpacing": 60,
                    "hooks": HOOK,
                },
            }
        )
    )
    return str(path)


def status_text() -> str:
    fields = [
        "2",
        "10000 [1e4]",
        "false",
        "false",
        "false",
        "false",
        "false",
        "true",
        "0",
        "6",
        "true",
        "20260620",
        "72000",
        "34200",
        "57600",
        "10000000000",
        "1782000000",
        "0",
        "345600",
        "true",
        "false",
        "19",
    ]
    return "\n".join(fields) + "\n"


class ScriptedCast:
    def __init__(self, chain: str = "31337") -> None:
        self.chain = chain
        self.calls: list[list[str]] = []

    def __call__(self, args: list[str]) -> str:
        self.calls.append(args)
        if args[0] == "chain-id":
            return self.chain + "\n"
        if args[0] == "call" and "getStatus" in args[2]:
            return status_text()
        if args[0] == "call" and "bestLimitTick" in args[2]:
            side = args[4]
            return ("true\n0\n" if side == "false" else "false\n0\n")
        if args[0] == "call" and "getLimitOrder" in args[2]:
            return "\n".join([AGENT, POOL, "0", "false", "true", "400000000000000", "0"]) + "\n"
        if args[0] == "send":
            if SECRET in args:
                return f"transactionHash {TX} key {SECRET}\n"
            return f"transactionHash {TX}\n"
        if args[0] == "rpc":
            topic = "0x" + "0" * 24 + "1"
            return json.dumps(
                {"logs": [{"topics": [server.PLACED_TOPIC, POOL, topic, "0x" + "0" * 24 + AGENT[2:]]}]}
            )
        raise server.ToolError(f"unexpected cast {args[0]} including {SECRET}")


class ServerTest(unittest.TestCase):
    def server(self, chain: str = "31337", key: str | None = None) -> tuple[server.HookServer, ScriptedCast]:
        directory = tempfile.mkdtemp()
        cast = ScriptedCast(chain)
        env = {
            "MCP_RPC_URL": "http://127.0.0.1:18548",
            "MCP_DEPLOYMENT": deployment(directory),
            "MCP_UNLOCKED_ADDRESS": AGENT,
        }
        if key:
            env["MCP_PRIVATE_KEY"] = key
        return server.HookServer(env, cast), cast

    def test_initialize_and_tool_list(self) -> None:
        hook, _cast = self.server()
        init = hook.handle({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        self.assertEqual(init["result"]["protocolVersion"], server.PROTOCOL)
        self.assertEqual(init["result"]["serverInfo"]["name"], "stock-hours-hook")
        listed = hook.handle({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        names = [tool["name"] for tool in listed["result"]["tools"]]
        self.assertEqual(
            names,
            [
                "get_pool_status",
                "place_market_order",
                "place_limit_order",
                "cancel_limit_order",
                "claim_limit_order",
                "get_order",
            ],
        )
        blob = json.dumps(listed).lower()
        # Pieces stay split so the denylist itself is not copy in this file.
        banned = (
            "back" + "test",
            "e" + "arn",
            "yi" + "eld",
            "a" + "py",
            "guaran" + "teed",
            "open " + "source",
            "自動" + "管理",
        )
        for word in banned:
            self.assertNotIn(word, blob)

    def test_notification_has_no_response(self) -> None:
        hook, _cast = self.server()
        self.assertIsNone(hook.handle({"jsonrpc": "2.0", "method": "notifications/initialized"}))

    def test_pool_status_reads_regime_fee_vol_and_book(self) -> None:
        hook, _cast = self.server()
        result = hook.handle(
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "get_pool_status", "arguments": {}}}
        )
        self.assertFalse(result["result"]["isError"])
        payload = json.loads(result["result"]["content"][0]["text"])
        self.assertEqual(payload["regime"], "closed")
        self.assertEqual(payload["fee"], 10000)
        self.assertEqual(payload["feeBps"], 100)
        self.assertEqual(payload["feeLabel"], "1.00%")
        self.assertEqual(payload["volatilityBps"], 19)
        self.assertFalse(payload["volatilityStale"])
        self.assertTrue(payload["book"]["sellToken1"]["active"])
        self.assertEqual(payload["book"]["sellToken1"]["bestTick"], 0)
        self.assertFalse(payload["book"]["sellToken0"]["active"])

    def test_refuses_mainnet_and_base_without_sending(self) -> None:
        for chain in ("1", "8453", "10"):
            hook, cast = self.server(chain)
            result = hook.handle(
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {"name": "get_pool_status", "arguments": {}},
                }
            )
            self.assertTrue(result["result"]["isError"])
            self.assertIn(f"refusing chain id {int(chain)}", result["result"]["content"][0]["text"])
            self.assertEqual([call[0] for call in cast.calls], ["chain-id"])

    def test_base_sepolia_is_allowed(self) -> None:
        hook, _cast = self.server("84532")
        result = hook.handle(
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "get_pool_status", "arguments": {}}}
        )
        self.assertFalse(result["result"]["isError"])

    def test_zero_amount_and_unknown_tool(self) -> None:
        hook, cast = self.server()
        zero = hook.handle(
            {
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": {
                    "name": "place_limit_order",
                    "arguments": {"account": AGENT, "zeroForOne": False, "tick": 0, "amount": "0"},
                },
            }
        )
        self.assertTrue(zero["result"]["isError"])
        self.assertNotIn("send", [call[0] for call in cast.calls])
        unknown = hook.handle(
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "nope", "arguments": {}}}
        )
        self.assertTrue(unknown["result"]["isError"])

    def test_place_limit_parses_the_order_id_and_hides_a_key(self) -> None:
        hook, cast = self.server(key=SECRET)
        placed = hook.handle(
            {
                "jsonrpc": "2.0",
                "id": 8,
                "method": "tools/call",
                "params": {
                    "name": "place_limit_order",
                    "arguments": {"account": AGENT, "zeroForOne": False, "tick": 0, "amount": "400000000000000"},
                },
            }
        )
        self.assertFalse(placed["result"]["isError"], placed["result"])
        payload = json.loads(placed["result"]["content"][0]["text"])
        self.assertEqual(payload["orderId"], "1")
        self.assertNotIn(SECRET, json.dumps(placed))
        sends = [call for call in cast.calls if call[0] == "send"]
        self.assertTrue(sends)
        self.assertIn("--unlocked", sends[-1])
        self.assertNotIn(SECRET, sends[-1])

    def test_market_order_uses_the_open_price_limit(self) -> None:
        hook, cast = self.server()
        result = hook.handle(
            {
                "jsonrpc": "2.0",
                "id": 9,
                "method": "tools/call",
                "params": {
                    "name": "place_market_order",
                    "arguments": {"account": AGENT, "zeroForOne": True, "amount": "1000000000000000"},
                },
            }
        )
        self.assertFalse(result["result"]["isError"], result["result"])
        swap = [call for call in cast.calls if call[0] == "send" and "swap(" in call[2]][0]
        self.assertIn(str(server.MIN_SQRT), swap[4])
        self.assertIn("-1000000000000000", swap[4])

    def test_framing_round_trip(self) -> None:
        hook, _cast = self.server()
        incoming = io.BytesIO(server.encode_message({"jsonrpc": "2.0", "id": 1, "method": "ping"}))
        outgoing = io.BytesIO()
        message = server.read_message(incoming)
        response = hook.handle(message)
        outgoing.write(server.encode_message(response))
        outgoing.seek(0)
        decoded = server.read_message(outgoing)
        self.assertEqual(decoded["result"], {})

    def test_cast_failure_redacts_the_key(self) -> None:
        hook, _cast = self.server(key=SECRET)

        def explode(_args: list[str]) -> str:
            raise server.ToolError(f"cast failed with {SECRET}")

        hook.cast = explode
        result = hook.handle(
            {"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": "get_pool_status", "arguments": {}}}
        )
        text = result["result"]["content"][0]["text"]
        self.assertNotIn(SECRET, text)
        self.assertIn("[redacted]", text)


if __name__ == "__main__":
    unittest.main()
