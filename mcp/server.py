#!/usr/bin/env python3
"""Stdio MCP server for StockHoursHook pools.

Speaks JSON-RPC 2.0 with Content-Length framing: initialize, tools/list, and tools/call.
The Python standard library and `cast` are the only dependencies. A private key is read
from the environment when a call needs one, and it is never written to a response.
Chain ids 1 and 8453 are refused. Only Anvil (31337) and Base Sepolia (84532) are allowed.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from typing import Callable

ALLOWED_CHAINS = {31337, 84532}
REFUSED_CHAINS = {1, 8453}
PROTOCOL = "2024-11-05"

STATUS_SIG = (
    "getStatus(bytes32)"
    "((uint8,uint24,bool,bool,bool,bool,bool,bool,uint8,uint8,bool,uint32,uint32,uint32,uint32,"
    "int256,uint256,uint256,uint32,bool,bool,uint24))"
)
BEST_SIG = "bestLimitTick(bytes32,bool)(bool,int24)"
ORDER_SIG = "getLimitOrder(uint256)(address,bytes32,int24,bool,bool,uint128,uint128)"
POOL_KEY = "(address,address,uint24,int24,address)"
SWAP_SIG = f"swap({POOL_KEY},(bool,int256,uint160),(bool,bool),bytes)"
PLACE_SIG = f"placeLimitOrder({POOL_KEY},bool,int24,uint128)"
CANCEL_SIG = f"cancelLimitOrder({POOL_KEY},uint256)"
CLAIM_SIG = f"claimLimitOrder({POOL_KEY},uint256)"
PLACED_TOPIC = "0xa8b720edcf8bc33900832aaf9d3e80edc9ea1e84db1fbc257a928ba84f730596"
MIN_SQRT = 4_295_128_739 + 1
MAX_SQRT = 1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342 - 1

REGIMES = {0: "open", 1: "ramping", 2: "closed", 3: "stale"}

Cast = Callable[[list[str]], str]


class ToolError(Exception):
    """A tools/call failure the client should see, with any private key already removed."""


def redact(text: str, secret: str | None) -> str:
    if not secret or not text:
        return text
    return text.replace(secret, "[redacted]")


def _is_address(value: str) -> bool:
    body = value[2:] if value.startswith(("0x", "0X")) else ""
    return len(body) == 40 and all(char in "0123456789abcdefABCDEF" for char in body)


def _as_bool(value) -> bool:
    if isinstance(value, bool):
        return value
    raise ToolError("expected a boolean")


def _as_int(value, name: str) -> int:
    if isinstance(value, bool) or value is None:
        raise ToolError(f"{name} must be an integer")
    if isinstance(value, int):
        return value
    if isinstance(value, str):
        token = value.strip()
        try:
            return int(token, 0) if token.startswith(("0x", "0X")) else int(token)
        except ValueError as exc:
            raise ToolError(f"{name} must be an integer") from exc
    raise ToolError(f"{name} must be an integer")


def _tokens(text: str) -> list:
    """Values from `cast call`. Annotations like `[1e4]` and tuple punctuation are ignored."""
    raw = text.strip()
    if raw.startswith("{") or raw.startswith("["):
        data = json.loads(raw)
        if isinstance(data, dict):
            for key in ("result", "data"):
                if key in data and isinstance(data[key], list):
                    data = data[key]
                    break
        if isinstance(data, list):
            if len(data) == 1 and isinstance(data[0], list):
                return data[0]
            return data
    cleaned = re.sub(r"\[[^\]]*\]", " ", raw)
    cleaned = cleaned.replace("(", " ").replace(")", " ").replace(",", " ")
    values = [token for token in cleaned.split() if not token.endswith(":")]
    if not values:
        raise ToolError("empty cast response")
    return values


def _tx_hash(text: str) -> str:
    labeled = re.search(r"transactionHash\s+(0x[0-9a-fA-F]{64})", text)
    if labeled:
        return labeled.group(1)
    found = re.findall(r"0x[0-9a-fA-F]{64}", text)
    if not found:
        raise ToolError("cast send did not return a transaction hash")
    return found[-1]


def _bool_at(values: list, index: int) -> bool:
    item = values[index]
    if isinstance(item, bool):
        return item
    return str(item).split()[0].lower() == "true"


def _int_at(values: list, index: int) -> int:
    item = values[index]
    if isinstance(item, bool):
        raise ToolError("cast returned a boolean where an integer was required")
    if isinstance(item, int):
        return item
    token = str(item).split()[0].replace(",", "")
    if token.startswith(("0x", "0X")):
        return int(token, 16)
    return int(token)


def fee_label(fee: int) -> str:
    """Uniswap fee units are hundredths of a bip. 10000 is 1.00%."""
    return f"{fee / 10_000:.2f}%"


def encode_message(payload: dict) -> bytes:
    body = json.dumps(payload, separators=(",", ":")).encode()
    return f"Content-Length: {len(body)}\r\n\r\n".encode() + body


def read_message(stream) -> dict | None:
    headers: dict[bytes, bytes] = {}
    while True:
        line = stream.readline()
        if line == b"":
            return None
        if line in (b"\r\n", b"\n"):
            break
        if b":" not in line:
            continue
        name, value = line.split(b":", 1)
        headers[name.strip().lower()] = value.strip()
    length = int(headers.get(b"content-length", b"0"))
    if length <= 0:
        return None
    body = stream.read(length)
    if len(body) < length:
        return None
    return json.loads(body.decode())


class SubprocessCast:
    """Runs `cast`. A private key passed in argv is stripped from any error text."""

    def __init__(self, secret: str | None) -> None:
        self.secret = secret

    def __call__(self, args: list[str]) -> str:
        completed = subprocess.run(["cast", *args], check=False, capture_output=True, text=True)
        if completed.returncode != 0:
            detail = redact((completed.stderr or "") + (completed.stdout or ""), self.secret).strip()
            raise ToolError(detail or "cast failed")
        return completed.stdout


class HookServer:
    def __init__(self, env: dict[str, str] | None = None, cast: Cast | None = None) -> None:
        env = os.environ if env is None else env
        self.rpc = env.get("MCP_RPC_URL", "")
        self.deployment_path = env.get("MCP_DEPLOYMENT", "")
        self.private_key = env.get("MCP_PRIVATE_KEY") or env.get("PRIVATE_KEY") or None
        self.unlocked = env.get("MCP_UNLOCKED_ADDRESS") or None
        self.cast = cast if cast is not None else SubprocessCast(self.private_key)
        self._deployment: dict | None = None
        self._chain: int | None = None

    def handle(self, message: dict) -> dict | None:
        method = message.get("method")
        ident = message.get("id")
        if method in {"notifications/initialized", "initialized"}:
            return None
        if method == "initialize":
            return self._ok(ident, self._initialize(message.get("params") or {}))
        if method == "tools/list":
            return self._ok(ident, {"tools": TOOLS})
        if method == "ping":
            return self._ok(ident, {})
        if method == "tools/call":
            return self._ok(ident, self._call((message.get("params") or {})))
        if ident is None:
            return None
        return self._err(ident, -32601, "method not found")

    def _initialize(self, params: dict) -> dict:
        version = params.get("protocolVersion") or PROTOCOL
        if version != PROTOCOL:
            version = PROTOCOL
        return {
            "protocolVersion": version,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "stock-hours-hook", "version": "1.0.0"},
        }

    def _call(self, params: dict) -> dict:
        name = params.get("name")
        arguments = params.get("arguments") or {}
        if not isinstance(arguments, dict):
            return _tool_error("arguments must be an object")
        try:
            if name == "get_pool_status":
                payload = self.pool_status()
            elif name == "place_market_order":
                payload = self.place_market(arguments)
            elif name == "place_limit_order":
                payload = self.place_limit(arguments)
            elif name == "cancel_limit_order":
                payload = self.cancel_limit(arguments)
            elif name == "claim_limit_order":
                payload = self.claim_limit(arguments)
            elif name == "get_order":
                payload = self.get_order(arguments)
            else:
                return _tool_error(f"unknown tool {name}")
        except ToolError as exc:
            return _tool_error(redact(str(exc), self.private_key))
        except (OSError, ValueError, json.JSONDecodeError) as exc:
            return _tool_error(redact(str(exc), self.private_key))
        return {"content": [{"type": "text", "text": json.dumps(payload)}], "isError": False}

    def pool_status(self) -> dict:
        self._guard_chain()
        doc = self._doc()
        status = self._call_view(doc["hook"], STATUS_SIG, doc["poolId"])
        regime_id = _int_at(status, 0)
        fee = _int_at(status, 1)
        sell0 = self._best(doc, True)
        sell1 = self._best(doc, False)
        return {
            "poolId": doc["poolId"],
            "symbol0": doc.get("symbol0", ""),
            "symbol1": doc.get("symbol1", ""),
            "regime": REGIMES.get(regime_id, "stale"),
            "marketOpen": _bool_at(status, 2),
            "feedStale": _bool_at(status, 4),
            "fee": fee,
            "feeBps": fee // 100,
            "feeLabel": fee_label(fee),
            "volatilityBps": _int_at(status, 21),
            "volatilityStale": _bool_at(status, 20),
            "volatilityEnabled": _bool_at(status, 19),
            "book": {"sellToken0": sell0, "sellToken1": sell1},
        }

    def place_market(self, args: dict) -> dict:
        self._guard_chain()
        doc = self._doc()
        account = self._account(args)
        zero_for_one = _as_bool(args.get("zeroForOne"))
        amount = _as_int(args.get("amount"), "amount")
        if amount <= 0:
            raise ToolError("amount must be positive")
        limit = MIN_SQRT if zero_for_one else MAX_SQRT
        specified = -amount
        token = doc["token0"] if zero_for_one else doc["token1"]
        self._send(token, "approve(address,uint256)", [doc["swapRouter"], str(amount)], account)
        params = f"({str(zero_for_one).lower()},{specified},{limit})"
        receipt = self._send(doc["swapRouter"], SWAP_SIG, [self._key(doc), params, "(false,false)", "0x"], account)
        status = self.pool_status()
        return {
            "tx": receipt["tx"],
            "zeroForOne": zero_for_one,
            "amountIn": amount,
            "regime": status["regime"],
            "fee": status["fee"],
            "feeLabel": status["feeLabel"],
        }

    def place_limit(self, args: dict) -> dict:
        self._guard_chain()
        doc = self._doc()
        account = self._account(args)
        zero_for_one = _as_bool(args.get("zeroForOne"))
        tick = _as_int(args.get("tick"), "tick")
        amount = _as_int(args.get("amount"), "amount")
        if amount <= 0 or amount > 2**128 - 1:
            raise ToolError("amount must fit a positive uint128")
        if tick < -(2**23) or tick > 2**23 - 1:
            raise ToolError("tick is out of range")
        token = doc["token0"] if zero_for_one else doc["token1"]
        self._send(token, "approve(address,uint256)", [doc["hook"], str(amount)], account)
        receipt = self._send(
            doc["hook"],
            PLACE_SIG,
            [self._key(doc), str(zero_for_one).lower(), str(tick), str(amount)],
            account,
        )
        order_id = _order_id(receipt["logs"])
        return {"tx": receipt["tx"], "orderId": order_id, "tick": tick, "amount": amount, "zeroForOne": zero_for_one}

    def cancel_limit(self, args: dict) -> dict:
        return self._order_tx(args, CANCEL_SIG, "cancelled")

    def claim_limit(self, args: dict) -> dict:
        return self._order_tx(args, CLAIM_SIG, "claimed")

    def get_order(self, args: dict) -> dict:
        self._guard_chain()
        doc = self._doc()
        order_id = _as_int(args.get("orderId"), "orderId")
        if order_id <= 0:
            raise ToolError("orderId must be positive")
        values = self._call_view(doc["hook"], ORDER_SIG, str(order_id))
        return {
            "orderId": order_id,
            "maker": str(values[0]),
            "poolId": str(values[1]),
            "tick": _int_at(values, 2),
            "zeroForOne": _bool_at(values, 3),
            "live": _bool_at(values, 4),
            "inputRemaining": _int_at(values, 5),
            "outputClaimable": _int_at(values, 6),
        }

    def _order_tx(self, args: dict, signature: str, action: str) -> dict:
        self._guard_chain()
        doc = self._doc()
        account = self._account(args)
        order_id = _as_int(args.get("orderId"), "orderId")
        if order_id <= 0:
            raise ToolError("orderId must be positive")
        before = self.get_order({"orderId": order_id})
        receipt = self._send(doc["hook"], signature, [self._key(doc), str(order_id)], account)
        after = self.get_order({"orderId": order_id})
        return {"tx": receipt["tx"], "action": action, "before": before, "after": after}

    def _best(self, doc: dict, zero_for_one: bool) -> dict:
        values = self._call_view(doc["hook"], BEST_SIG, doc["poolId"], str(zero_for_one).lower())
        return {"active": _bool_at(values, 0), "bestTick": _int_at(values, 1)}

    def _call_view(self, address: str, signature: str, *args: str) -> list:
        text = self.cast(["call", address, signature, *args, "--rpc-url", self.rpc])
        return _tokens(text)

    def _send(self, address: str, signature: str, args: list[str], account: str) -> dict:
        command = ["send", address, signature, *args, "--rpc-url", self.rpc, *self._signer(account)]
        text = self.cast(command)
        tx = _tx_hash(text)
        receipt = json.loads(self.cast(["rpc", "eth_getTransactionReceipt", tx, "--rpc-url", self.rpc]))
        return {"tx": tx, "logs": receipt.get("logs") or []}

    def _signer(self, account: str) -> list[str]:
        if account:
            return ["--unlocked", "--from", account]
        if self.unlocked:
            return ["--unlocked", "--from", self.unlocked]
        if self.private_key:
            return ["--private-key", self.private_key]
        raise ToolError("pass account, or set MCP_UNLOCKED_ADDRESS or MCP_PRIVATE_KEY")

    def _account(self, args: dict) -> str:
        account = args.get("account") or self.unlocked or ""
        if account:
            if not isinstance(account, str) or not _is_address(account):
                raise ToolError("account must be an address")
            return account
        if self.private_key:
            return ""
        raise ToolError("pass account, or set MCP_UNLOCKED_ADDRESS or MCP_PRIVATE_KEY")

    def _key(self, doc: dict) -> str:
        key = doc["poolKey"]
        return f"({key['currency0']},{key['currency1']},{int(key['fee'], 16)},{int(key['tickSpacing'])},{key['hooks']})"

    def _doc(self) -> dict:
        if self._deployment is not None:
            return self._deployment
        if not self.deployment_path:
            raise ToolError("set MCP_DEPLOYMENT to the pool deployment file")
        with open(self.deployment_path) as handle:
            self._deployment = json.load(handle)
        return self._deployment

    def _guard_chain(self) -> None:
        if self._chain is not None:
            return
        if not self.rpc:
            raise ToolError("set MCP_RPC_URL")
        text = self.cast(["chain-id", "--rpc-url", self.rpc]).strip()
        chain = int(text, 0)
        if chain in REFUSED_CHAINS or chain not in ALLOWED_CHAINS:
            raise ToolError(f"refusing chain id {chain}")
        self._chain = chain

    def _ok(self, ident, result: dict) -> dict:
        return {"jsonrpc": "2.0", "id": ident, "result": result}

    def _err(self, ident, code: int, message: str) -> dict:
        return {"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": redact(message, self.private_key)}}


def _tool_error(message: str) -> dict:
    return {"content": [{"type": "text", "text": message}], "isError": True}


def _order_id(logs: list) -> str:
    for log in logs:
        topics = [str(topic).lower() for topic in log.get("topics") or []]
        if topics and topics[0] == PLACED_TOPIC and len(topics) >= 3:
            return str(int(topics[2], 16))
    raise ToolError("place transaction did not emit LimitOrderPlaced")


def _tool(name: str, description: str, properties: dict, required: list[str]) -> dict:
    return {
        "name": name,
        "description": description,
        "inputSchema": {"type": "object", "properties": properties, "required": required},
    }


_ACCOUNT = {"type": "string", "description": "Unlocked account that signs the transaction. No private key."}
_AMOUNT = {"type": "string", "description": "Exact input amount, as a positive integer."}
_SIDE = {"type": "boolean", "description": "True sells token0 for token1."}

TOOLS = [
    _tool(
        "get_pool_status",
        "NYSE regime, the trading fee a swap would pay, realized volatility, and the best resting ticks.",
        {},
        [],
    ),
    _tool(
        "place_market_order",
        "Swap through the v4 router. During an open session, better resting orders fill first and LPs collect trading fees on the remainder.",
        {"account": _ACCOUNT, "zeroForOne": _SIDE, "amount": _AMOUNT},
        ["zeroForOne", "amount"],
    ),
    _tool(
        "place_limit_order",
        "Rest a limit order on the hook. It fills only while the NYSE session is open and the oracle is fresh.",
        {
            "account": _ACCOUNT,
            "zeroForOne": _SIDE,
            "tick": {"type": "integer", "description": "Maker price tick."},
            "amount": _AMOUNT,
        },
        ["zeroForOne", "tick", "amount"],
    ),
    _tool(
        "cancel_limit_order",
        "Return the unfilled input of an order to its maker.",
        {"account": _ACCOUNT, "orderId": {"type": "string"}},
        ["orderId"],
    ),
    _tool(
        "claim_limit_order",
        "Pay the maker the filled output of an order.",
        {"account": _ACCOUNT, "orderId": {"type": "string"}},
        ["orderId"],
    ),
    _tool(
        "get_order",
        "Read one order's remaining input and claimable output.",
        {"orderId": {"type": "string"}},
        ["orderId"],
    ),
]


def serve(server: HookServer, stdin, stdout) -> None:
    while True:
        message = read_message(stdin)
        if message is None:
            return
        response = server.handle(message)
        if response is None:
            continue
        stdout.write(encode_message(response))
        stdout.flush()


def main() -> int:
    serve(HookServer(), sys.stdin.buffer, sys.stdout.buffer)
    return 0


if __name__ == "__main__":
    sys.exit(main())
