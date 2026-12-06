#!/usr/bin/env python3
"""Unit tests for the StockHoursHook MCP server. No RPC and no private key on disk."""

from __future__ import annotations

import io
import json
import pathlib
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import admin_server
import positions
import server

HOOK = "0x1111111111111111111111111111111111111111"
TOKEN0 = "0x2222222222222222222222222222222222222222"
TOKEN1 = "0x3333333333333333333333333333333333333333"
ROUTER = "0x4444444444444444444444444444444444444444"
AGENT = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"
ORACLE = "0x8888888888888888888888888888888888888888"
PRICE = "0x9999999999999999999999999999999999999999"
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
                "volatilityOracle": ORACLE,
                "oracle": PRICE,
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
        if args[0] == "call" and "latestObservation" in args[2]:
            return "10000000000\n1782000000\n"
        if args[0] == "block":
            return "1782000000\n"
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
                "quote",
                "place_market_order",
                "place_limit_order",
                "cancel_limit_order",
                "claim_limit_order",
                "get_order",
                "add_liquidity",
                "remove_liquidity",
                "collect_fees",
                "get_positions",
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
            "auto" + "-rebalance",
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

    def test_line_framing_reply_matches(self) -> None:
        hook, _ = self.server()
        incoming = io.BytesIO(b'{"jsonrpc":"2.0","id":7,"method":"ping"}\n')
        outgoing = io.BytesIO()
        server.serve(hook, incoming, outgoing)
        reply = json.loads(outgoing.getvalue().decode().strip())
        self.assertEqual(reply["id"], 7)
        self.assertNotIn(b"Content-Length", outgoing.getvalue())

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


class LiquidityCast(ScriptedCast):
    def __call__(self, args: list[str]) -> str:
        if args[0] == "abi-encode":
            self.calls.append(args)
            return "0xabc\n"
        if args[0] == "block":
            self.calls.append(args)
            return "1782000000\n"
        signature = args[2] if len(args) > 2 else ""
        if args[0] == "call" and "getSlot0" in signature:
            self.calls.append(args)
            return "79228162514264337593543950336\n0\n0\n3000\n"
        if args[0] == "call" and "quoteExactInputSingle" in signature:
            self.calls.append(args)
            return "990000000000000\n21000\n"
        if args[0] == "call" and "nextTokenId" in signature:
            self.calls.append(args)
            return "3\n"
        if args[0] == "call" and signature.startswith("ownerOf"):
            self.calls.append(args)
            owner = AGENT if args[3] == "2" else "0x0000000000000000000000000000000000000009"
            return owner + "\n"
        if args[0] == "call" and "getPoolAndPositionInfo" in signature:
            self.calls.append(args)
            packed = (0x258 << 32) | (((1 << 24) - 600) << 8)
            return f"{TOKEN0}\n{TOKEN1}\n8388608\n60\n{HOOK}\n{packed}\n"
        if args[0] == "call" and "getPositionLiquidity" in signature:
            self.calls.append(args)
            return "1000\n"
        if args[0] == "rpc":
            self.calls.append(args)
            mint = {
                "logs": [
                    {
                        "topics": [
                            positions.TRANSFER_TOPIC,
                            positions.ZERO_TOPIC,
                            "0x" + "11" * 32,
                            "0x" + "2".zfill(64),
                        ]
                    }
                ]
            }
            return json.dumps(mint)
        return super().__call__(args)


PM = "0x5555555555555555555555555555555555555555"
STATE = "0x6666666666666666666666666666666666666666"
QUOTER = "0x7777777777777777777777777777777777777777"


def rich_deployment(directory: str) -> str:
    path = deployment(directory)
    data = json.loads(pathlib.Path(path).read_text())
    data["positionManager"] = PM
    data["stateView"] = STATE
    data["quoter"] = QUOTER
    data["permit2"] = positions.PERMIT2
    pathlib.Path(path).write_text(json.dumps(data))
    return path


class LiquidityTests(unittest.TestCase):
    def server(self, chain: str = "31337") -> tuple[server.HookServer, LiquidityCast]:
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory)
        cast = LiquidityCast(chain)
        hook = server.HookServer(
            {"MCP_RPC_URL": "http://127.0.0.1:1", "MCP_DEPLOYMENT": rich_deployment(directory), "MCP_UNLOCKED_ADDRESS": AGENT},
            cast,
        )
        return hook, cast

    def call(self, hook: server.HookServer, name: str, arguments: dict) -> dict:
        result = hook.handle(
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
        )
        self.assertFalse(result["result"]["isError"], result["result"])
        return json.loads(result["result"]["content"][0]["text"])

    def test_quote_does_not_send(self) -> None:
        hook, cast = self.server()
        payload = self.call(hook, "quote", {"zeroForOne": True, "amount": "1000000000000000"})
        self.assertEqual(payload["amountOut"], 990000000000000)
        self.assertEqual(payload["fee"], 10000)
        self.assertFalse(payload["sent"])
        self.assertFalse([call for call in cast.calls if call[0] == "send"])

    def test_base_sepolia_defaults_the_quoter(self) -> None:
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory)
        cast = LiquidityCast("84532")
        hook = server.HookServer(
            {"MCP_RPC_URL": "http://127.0.0.1:1", "MCP_DEPLOYMENT": deployment(directory), "MCP_UNLOCKED_ADDRESS": AGENT},
            cast,
        )
        self.call(hook, "quote", {"zeroForOne": False, "amount": "1"})
        quoted = [call for call in cast.calls if call[0] == "call" and "quoteExactInputSingle" in call[2]][0]
        self.assertEqual(quoted[1], positions.BASE_SEPOLIA_QUOTER)

    def test_add_liquidity_uses_permit2_and_mints(self) -> None:
        hook, cast = self.server()
        payload = self.call(
            hook,
            "add_liquidity",
            {"account": AGENT, "tickLower": -600, "tickUpper": 600, "liquidity": "1000"},
        )
        self.assertEqual(payload["tokenId"], "2")
        self.assertEqual(payload["tickLower"], -600)
        sends = [call for call in cast.calls if call[0] == "send"]
        self.assertEqual(len(sends), 5)
        self.assertIn(positions.PERMIT2, sends[0])
        self.assertEqual(sends[-1][1], PM)
        encoded = [call for call in cast.calls if call[0] == "abi-encode"]
        self.assertTrue(any("0x021212" in call for call in encoded))
        self.assertNotIn(SECRET, json.dumps(cast.calls))

    def test_range_ticks_snap_to_spacing(self) -> None:
        hook, _cast = self.server()
        payload = self.call(hook, "add_liquidity", {"account": AGENT, "rangeTicks": 50, "amount0": "1000", "amount1": "1000"})
        self.assertEqual(payload["tickLower"], -60)
        self.assertEqual(payload["tickUpper"], 60)
        self.assertGreater(payload["liquidity"], 0)

    def test_remove_and_collect(self) -> None:
        hook, cast = self.server()
        removed = self.call(hook, "remove_liquidity", {"account": AGENT, "tokenId": "2"})
        self.assertEqual(removed["liquidity"], 1000)
        collected = self.call(hook, "collect_fees", {"account": AGENT, "tokenId": "2"})
        self.assertEqual(collected["liquidity"], 0)
        self.assertEqual(collected["action"], "collect_fees")
        encoded = [call for call in cast.calls if call[0] == "abi-encode"]
        self.assertTrue(any("0x011212" in call for call in encoded))

    def test_get_positions_filters_owner_and_hook(self) -> None:
        hook, _cast = self.server()
        payload = self.call(hook, "get_positions", {"account": AGENT})
        self.assertEqual(len(payload["positions"]), 1)
        self.assertEqual(payload["positions"][0]["tokenId"], 2)
        self.assertEqual(payload["positions"][0]["tickLower"], -600)
        self.assertEqual(payload["positions"][0]["tickUpper"], 600)

    def test_env_addresses_replace_the_file(self) -> None:
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory)
        cast = ScriptedCast()
        hook = server.HookServer(
            {
                "MCP_RPC_URL": "http://127.0.0.1:1",
                "MCP_DEPLOYMENT": deployment(directory),
                "HOOK": "0x2222222222222222222222222222222222222222",
                "POOL_ID": POOL,
            },
            cast,
        )
        status = json.loads(
            hook.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "get_pool_status"}})["result"][
                "content"
            ][0]["text"]
        )
        calls = [call for call in cast.calls if call[0] == "call" and call[2].startswith("getStatus")]
        self.assertEqual(calls[0][1], "0x2222222222222222222222222222222222222222")
        self.assertEqual(status["regime"], "closed")

    def test_blank_private_key_is_missing(self) -> None:
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory)
        hook = server.HookServer(
            {"MCP_RPC_URL": "http://127.0.0.1:1", "MCP_DEPLOYMENT": deployment(directory), "PRIVATE_KEY": ""},
            ScriptedCast(),
        )
        result = hook.handle(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {"name": "place_market_order", "arguments": {"zeroForOne": True, "amount": "1"}},
            }
        )
        self.assertTrue(result["result"]["isError"])


class PositionMathTests(unittest.TestCase):
    def test_tick_zero_and_range(self) -> None:
        self.assertEqual(positions.sqrt_price_at_tick(0), positions.Q96)
        self.assertEqual(positions.range_around(0, 600, 60), (-600, 600))
        self.assertEqual(positions.range_around(10, 50, 60), (-60, 60))
        lower, upper = positions.decode_ticks((0x258 << 32) | (((1 << 24) - 600) << 8))
        self.assertEqual((lower, upper), (-600, 600))
        liquidity = positions.liquidity_for_amounts(
            positions.Q96,
            positions.sqrt_price_at_tick(-60),
            positions.sqrt_price_at_tick(60),
            10**18,
            10**18,
        )
        self.assertGreater(liquidity, 0)


class AdminTests(unittest.TestCase):
    def server(self, key: str | None = None) -> tuple[admin_server.AdminServer, ScriptedCast]:
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory)
        cast = ScriptedCast()
        env = {"MCP_RPC_URL": "http://127.0.0.1:1", "MCP_DEPLOYMENT": deployment(directory), "MCP_UNLOCKED_ADDRESS": AGENT}
        if key is not None:
            env["PRIVATE_KEY"] = key
            env.pop("MCP_UNLOCKED_ADDRESS")
        return admin_server.AdminServer(env, cast), cast

    def test_tools_are_labeled_admin(self) -> None:
        admin, _cast = self.server()
        listed = admin.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        names = [tool["name"] for tool in listed["result"]["tools"]]
        self.assertEqual(names, ["admin_set_volatility", "admin_age_price", "admin_refresh_price"])
        for tool in listed["result"]["tools"]:
            self.assertTrue(tool["description"].startswith("ADMIN DEMO ONLY"))
        blob = json.dumps(listed).lower()
        for word in ("back" + "test", "e" + "arn", "yi" + "eld", "a" + "py", "guaran" + "teed", "open " + "source"):
            self.assertNotIn(word, blob)

    def test_set_volatility_does_not_touch_the_hook(self) -> None:
        admin, cast = self.server()
        result = admin.handle(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "admin_set_volatility", "arguments": {"volatilityBps": 8000}},
            }
        )
        self.assertFalse(result["result"]["isError"], result["result"])
        payload = json.loads(result["result"]["content"][0]["text"])
        self.assertEqual(payload["tx"], TX)
        sends = [call for call in cast.calls if call[0] == "send"]
        self.assertEqual(sends[0][1], ORACLE)
        self.assertNotIn(HOOK, sends[0])

    def test_private_key_signs_and_stays_out_of_the_result(self) -> None:
        admin, cast = self.server(key=SECRET)
        result = admin.handle(
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "admin_refresh_price", "arguments": {}}}
        )
        self.assertFalse(result["result"]["isError"], result["result"])
        self.assertNotIn(SECRET, json.dumps(result))
        sends = [call for call in cast.calls if call[0] == "send"]
        self.assertIn(SECRET, sends[0])
        self.assertIn("--private-key", sends[0])

    def test_refuses_mainnet(self) -> None:
        admin, _cast = self.server()
        admin.cast = ScriptedCast("1")
        result = admin.handle(
            {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "admin_age_price", "arguments": {"days": 5}},
            }
        )
        self.assertTrue(result["result"]["isError"])
        self.assertIn("refusing chain id 1", result["result"]["content"][0]["text"])


if __name__ == "__main__":
    unittest.main()
