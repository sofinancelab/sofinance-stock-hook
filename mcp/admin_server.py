#!/usr/bin/env python3
"""ADMIN DEMO ONLY. Stdio MCP server for keeper and mock-oracle actions.

These tools are not trading tools. They post a volatility print or move the
mock stock print. A private key is read from PRIVATE_KEY or MCP_PRIVATE_KEY
and is never written to a response. Chain ids 1 and 8453 are refused.
"""

from __future__ import annotations

import json
import os
import sys

import server

PROTOCOL = server.PROTOCOL
ADMIN = "ADMIN DEMO ONLY. Not a trading tool."


class AdminServer:
    def __init__(self, env: dict[str, str] | None = None, cast: server.Cast | None = None) -> None:
        env = os.environ if env is None else env
        self.env = env
        self.rpc = env.get("MCP_RPC_URL", "")
        self.deployment_path = env.get("MCP_DEPLOYMENT", "")
        key = env.get("MCP_PRIVATE_KEY") or env.get("PRIVATE_KEY") or None
        self.private_key = key or None
        self.unlocked = env.get("MCP_UNLOCKED_ADDRESS") or None
        self.cast = cast if cast is not None else server.SubprocessCast(self.private_key)
        self._deployment: dict | None = None
        self._chain: int | None = None

    def handle(self, message: dict) -> dict | None:
        method = message.get("method")
        ident = message.get("id")
        if method in {"notifications/initialized", "initialized"}:
            return None
        if method == "initialize":
            return self._ok(
                ident,
                {
                    "protocolVersion": PROTOCOL,
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "stock-hours-admin", "version": "1.0.0"},
                },
            )
        if method == "tools/list":
            return self._ok(ident, {"tools": TOOLS})
        if method == "ping":
            return self._ok(ident, {})
        if method == "tools/call":
            return self._ok(ident, self._call(message.get("params") or {}))
        if ident is None:
            return None
        return self._err(ident, -32601, "method not found")

    def _call(self, params: dict) -> dict:
        name = params.get("name")
        arguments = params.get("arguments") or {}
        if not isinstance(arguments, dict):
            return server._tool_error("arguments must be an object")
        try:
            if name == "admin_set_volatility":
                payload = self.set_volatility(arguments)
            elif name == "admin_age_price":
                payload = self._set_print(arguments, aged=True)
            elif name == "admin_refresh_price":
                payload = self._set_print(arguments, aged=False)
            else:
                return server._tool_error(f"unknown tool {name}")
        except server.ToolError as exc:
            return server._tool_error(server.redact(str(exc), self.private_key))
        except (OSError, ValueError) as exc:
            return server._tool_error(server.redact(str(exc), self.private_key))
        return {"content": [{"type": "text", "text": json.dumps(payload)}], "isError": False}

    def set_volatility(self, args: dict) -> dict:
        self._guard_chain()
        doc = self._doc()
        bps = server._as_int(args.get("volatilityBps"), "volatilityBps")
        if bps < 0 or bps > 100_000:
            raise server.ToolError("volatilityBps must be from 0 to 100000")
        account = self._account(args)
        receipt = self._send(
            doc["volatilityOracle"],
            "updateVolatility(bytes32,uint24)",
            [doc["poolId"], str(bps)],
            account,
        )
        return {
            "admin": True,
            "action": "updateVolatility",
            "volatilityBps": bps,
            "tx": receipt["tx"],
            "note": "Keeper action. Does not change the hook owner.",
        }

    def _set_print(self, args: dict, aged: bool) -> dict:
        self._guard_chain()
        doc = self._doc()
        account = self._account(args)
        now = self._timestamp()
        observed = self.cast(
            ["call", doc["oracle"], "latestObservation()(int256,uint256)", "--rpc-url", self.rpc]
        )
        values = server._tokens(observed)
        price = server._int_at(values, 0)
        if price <= 0:
            price = 100 * 10**8
        if aged:
            days = server._as_int(args.get("days") or 5, "days")
            if days <= 0:
                raise server.ToolError("days must be positive")
            updated = now - days * 24 * 60 * 60
            action = "age mock print"
        else:
            updated = now
            action = "refresh mock print"
        receipt = self._send(doc["oracle"], "set(int256,uint256)", [str(price), str(updated)], account)
        return {
            "admin": True,
            "action": action,
            "price": price,
            "updatedAt": updated,
            "tx": receipt["tx"],
            "note": "MockPriceOracle.owner is immutable. Only that owner can call set.",
        }

    def _timestamp(self) -> int:
        text = self.cast(["block", "latest", "--rpc-url", self.rpc, "-f", "timestamp"]).strip()
        return int(text.split()[0], 0)

    def _send(self, address: str, signature: str, args: list[str], account: str) -> dict:
        command = ["send", address, signature, *args, "--rpc-url", self.rpc, *self._signer(account)]
        text = self.cast(command)
        return {"tx": server._tx_hash(text)}

    def _signer(self, account: str) -> list[str]:
        if account:
            return ["--unlocked", "--from", account]
        if self.private_key:
            return ["--private-key", self.private_key]
        raise server.ToolError("pass account, or set MCP_UNLOCKED_ADDRESS or PRIVATE_KEY")

    def _account(self, args: dict) -> str:
        account = args.get("account") or self.unlocked or ""
        if account:
            if not server._is_address(account):
                raise server.ToolError("account must be an address")
            return account
        if self.private_key:
            return ""
        raise server.ToolError("pass account, or set MCP_UNLOCKED_ADDRESS or PRIVATE_KEY")

    def _doc(self) -> dict:
        if self._deployment is not None:
            return self._deployment
        self._deployment = server.load_deployment(self.env)
        return self._deployment

    def _guard_chain(self) -> None:
        if self._chain is not None:
            return
        if not self.rpc:
            raise server.ToolError("set MCP_RPC_URL")
        chain = int(self.cast(["chain-id", "--rpc-url", self.rpc]).strip(), 0)
        if chain in server.REFUSED_CHAINS or chain not in server.ALLOWED_CHAINS:
            raise server.ToolError(f"refusing chain id {chain}")
        self._chain = chain

    def _ok(self, ident, result: dict) -> dict:
        return {"jsonrpc": "2.0", "id": ident, "result": result}

    def _err(self, ident, code: int, message: str) -> dict:
        return {
            "jsonrpc": "2.0",
            "id": ident,
            "error": {"code": code, "message": server.redact(message, self.private_key)},
        }


def _admin(name: str, description: str, properties: dict, required: list[str]) -> dict:
    return server._tool(name, f"{ADMIN} {description}", properties, required)


_BPS = {"type": "integer", "description": "Annualized volatility in basis points. 8000 is 80%."}
_DAYS = {"type": "integer", "description": "How many days in the past to place the mock print. Default 5."}

TOOLS = [
    _admin(
        "admin_set_volatility",
        "Post a realized-volatility print to VolatilityOracle. The signer must already be a keeper. This does not change hook ownership.",
        {"account": server._ACCOUNT, "volatilityBps": _BPS},
        ["volatilityBps"],
    ),
    _admin(
        "admin_age_price",
        "Move the mock stock print into the past so the pool charges the stale trading fee. The signer must be the immutable mock-oracle owner.",
        {"account": server._ACCOUNT, "days": _DAYS},
        [],
    ),
    _admin(
        "admin_refresh_price",
        "Set the mock stock print to the current chain time so the feed is fresh again. The signer must be the immutable mock-oracle owner.",
        {"account": server._ACCOUNT},
        [],
    ),
]


def main() -> int:
    server.serve(AdminServer(), sys.stdin.buffer, sys.stdout.buffer)
    return 0


if __name__ == "__main__":
    sys.exit(main())
