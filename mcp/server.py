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

import positions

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


def read_message(stream, framing: dict | None = None) -> dict | None:
    """Reads one message. Accepts Content-Length framing or one JSON object per line.

    MCP stdio clients such as Claude Code send newline-delimited JSON. When `framing`
    is a dict, its "mode" key is set to "lines" or "headers" so replies can match.
    """
    headers: dict[bytes, bytes] = {}
    while True:
        line = stream.readline()
        if line == b"":
            return None
        if not headers and line.lstrip().startswith(b"{"):
            if framing is not None:
                framing["mode"] = "lines"
            return json.loads(line.decode())
        if line in (b"\r\n", b"\n"):
            if not headers:
                continue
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
    if framing is not None:
        framing["mode"] = "headers"
    return json.loads(body.decode())


def _token_moves(logs: list, wallet: str, doc: dict, env: dict) -> dict:
    """Net ERC-20 transfers into the wallet in one receipt, keyed by symbol, in base units."""
    key = doc.get("poolKey") or {}
    symbols = {
        str(key.get("currency0", "")).lower(): doc.get("symbol0") or env.get("SYMBOL0", "token0"),
        str(key.get("currency1", "")).lower(): doc.get("symbol1") or env.get("SYMBOL1", "token1"),
    }
    padded = "0x" + wallet.lower()[2:].rjust(64, "0")
    moves: dict = {}
    for log in logs:
        topics = [str(t).lower() for t in (log.get("topics") or [])]
        if len(topics) != 3 or topics[0] != positions.TRANSFER_TOPIC:
            continue
        symbol = symbols.get(str(log.get("address", "")).lower())
        if symbol is None:
            continue
        value = int(log.get("data") or "0x0", 16)
        if topics[2] == padded:
            moves[symbol] = moves.get(symbol, 0) + value
        if topics[1] == padded:
            moves[symbol] = moves.get(symbol, 0) - value
    return {symbol: str(value) for symbol, value in moves.items()}


def _known_positions_path(env: dict) -> str:
    return env.get("MCP_POSITIONS_FILE") or ".stockhook-positions.json"


def _read_known(env: dict) -> list[int]:
    try:
        with open(_known_positions_path(env)) as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return []
    return [int(item) for item in data if str(item).isdigit()]


def _remember(env: dict, token_id) -> None:
    if token_id is None:
        return
    known = _read_known(env)
    value = int(str(token_id), 0)
    if value not in known:
        known.append(value)
    try:
        with open(_known_positions_path(env), "w") as handle:
            json.dump(known, handle)
    except OSError:
        pass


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
        self.env = env
        self.rpc = env.get("MCP_RPC_URL", "")
        self.deployment_path = env.get("MCP_DEPLOYMENT", "")
        key = env.get("MCP_PRIVATE_KEY") or env.get("PRIVATE_KEY") or None
        self.private_key = key or None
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
            elif name == "quote":
                payload = self.quote(arguments)
            elif name == "add_liquidity":
                payload = self.add_liquidity(arguments)
            elif name == "remove_liquidity":
                payload = self.remove_liquidity(arguments)
            elif name == "collect_fees":
                payload = self.collect_fees(arguments)
            elif name == "get_positions":
                payload = self.get_positions(arguments)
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
            **self._price_fields(),
        }

    def _price_fields(self) -> dict:
        """Current tick and price from StateView when one is configured."""
        try:
            doc = self._periphery()
            sqrt_price, tick = self._slot0(doc)
        except (ToolError, KeyError, ValueError):
            return {}
        price = (sqrt_price / 2**96) ** 2
        return {"tick": tick, "price": round(price, 6), "priceNote": "token1 per token0"}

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
        before = self.pool_status()
        receipt = self._send(doc["swapRouter"], SWAP_SIG, [self._key(doc), params, "(false,false)", "0x"], account)
        status = self.pool_status()
        try:
            moves = _token_moves(receipt["logs"], self._signer_address(account), doc, self.env)
        except ToolError:
            moves = {}
        return {
            "tx": receipt["tx"],
            "zeroForOne": zero_for_one,
            "amountIn": amount,
            "walletDelta": moves,
            "feeChargedLabel": before["feeLabel"],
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
        raise ToolError("pass account, or set MCP_UNLOCKED_ADDRESS or PRIVATE_KEY")

    def _account(self, args: dict) -> str:
        account = args.get("account") or self.unlocked or ""
        if account:
            if not isinstance(account, str) or not _is_address(account):
                raise ToolError("account must be an address")
            return account
        if self.private_key:
            return ""
        raise ToolError("pass account, or set MCP_UNLOCKED_ADDRESS or PRIVATE_KEY")

    def _signer_address(self, account: str) -> str:
        if account:
            return account
        if not self.private_key:
            raise ToolError("pass account, or set MCP_UNLOCKED_ADDRESS or PRIVATE_KEY")
        text = self.cast(["wallet", "address", "--private-key", self.private_key]).strip()
        if not _is_address(text):
            raise ToolError("could not derive the signer address")
        return text

    def quote(self, args: dict) -> dict:
        """Simulate a swap with eth_call. This does not send a transaction."""
        doc = self._periphery()
        quoter = doc.get("quoter")
        if not quoter:
            raise ToolError("set QUOTER to the v4 quoter")
        zero_for_one = _as_bool(args.get("zeroForOne"))
        amount = _as_int(args.get("amount"), "amount")
        if amount <= 0 or amount > 2**128 - 1:
            raise ToolError("amount must fit a positive uint128")
        status = self.pool_status()
        values = self._call_view(
            quoter,
            "quoteExactInputSingle(((address,address,uint24,int24,address),bool,uint128,bytes))(uint256,uint256)",
            f"({self._key(doc)},{str(zero_for_one).lower()},{amount},0x)",
        )
        return {
            "sent": False,
            "zeroForOne": zero_for_one,
            "amountIn": amount,
            "amountOut": _int_at(values, 0),
            "gasEstimate": _int_at(values, 1),
            "fee": status["fee"],
            "feeLabel": status["feeLabel"],
            "regime": status["regime"],
            "note": "amountOut is the quoter simulation after the hook fee. No transaction was sent.",
        }

    def add_liquidity(self, args: dict) -> dict:
        doc = self._periphery()
        manager = self._require(doc, "positionManager", "POSITION_MANAGER")
        account = self._account(args)
        recipient = self._signer_address(account)
        spacing = int(doc["poolKey"]["tickSpacing"])
        tick_lower, tick_upper = self._ticks(args, doc, spacing)
        sqrt_price, _tick = self._slot0(doc)
        liquidity, amount0_max, amount1_max = self._liquidity_request(args, sqrt_price, tick_lower, tick_upper)
        approvals = self._permit_pair(doc, account, amount0_max, amount1_max)
        param = self._abi(
            "f((address,address,uint24,int24,address),int24,int24,uint256,uint128,uint128,address,bytes)",
            self._key(doc),
            str(tick_lower),
            str(tick_upper),
            str(liquidity),
            str(amount0_max),
            str(amount1_max),
            recipient,
            "0x",
        )
        plan = self._plan(positions.ACTIONS_MINT, param, doc)
        deadline = self._deadline()
        receipt = self._send(manager, "modifyLiquidities(bytes,uint256)", [plan, str(deadline)], account)
        token_id = positions.minted_token_id(receipt["logs"])
        _remember(self.env, token_id)
        return {
            "tx": receipt["tx"],
            "approvals": approvals,
            "tokenId": token_id,
            "deposited": {k: str(-int(v)) for k, v in _token_moves(receipt["logs"], recipient, doc, self.env).items()},
            "tickLower": tick_lower,
            "tickUpper": tick_upper,
            "liquidity": liquidity,
            "recipient": recipient,
        }

    def remove_liquidity(self, args: dict) -> dict:
        return self._decrease(args, remove_all=args.get("liquidity") is None)

    def collect_fees(self, args: dict) -> dict:
        args = dict(args)
        args["liquidity"] = 0
        payload = self._decrease(args, remove_all=False)
        payload["action"] = "collect_fees"
        return payload

    def get_positions(self, args: dict) -> dict:
        doc = self._periphery()
        manager = self._require(doc, "positionManager", "POSITION_MANAGER")
        wallet = self._signer_address(self._account(args))
        next_id = _int_at(self._call_view(manager, "nextTokenId()(uint256)"), 0)
        window = int(self.env.get("MCP_POSITION_SCAN") or "250")
        start = max(1, next_id - window)
        found = []
        hook = doc["hook"].lower()
        known = _read_known(self.env)
        candidates = sorted(set(known + list(range(next_id - 1, start - 1, -1))), reverse=True)
        for token_id in candidates:
            try:
                owner = str(self._call_view(manager, "ownerOf(uint256)(address)", str(token_id))[0])
            except ToolError:
                continue
            if owner.lower() != wallet.lower():
                continue
            info = self.cast(
                [
                    "call",
                    manager,
                    "getPoolAndPositionInfo(uint256)((address,address,uint24,int24,address),uint256)",
                    str(token_id),
                    "--rpc-url",
                    self.rpc,
                ]
            )
            if hook not in info.lower():
                continue
            packed = _int_at(_tokens(info), -1)
            tick_lower, tick_upper = positions.decode_ticks(packed)
            liquidity = _int_at(self._call_view(manager, "getPositionLiquidity(uint256)(uint128)", str(token_id)), 0)
            if liquidity == 0:
                continue
            found.append(
                {
                    "tokenId": token_id,
                    "tickLower": tick_lower,
                    "tickUpper": tick_upper,
                    "liquidity": liquidity,
                    "owner": owner,
                }
            )
        return {"wallet": wallet, "positions": found}

    def _decrease(self, args: dict, remove_all: bool) -> dict:
        doc = self._periphery()
        manager = self._require(doc, "positionManager", "POSITION_MANAGER")
        account = self._account(args)
        token_id = _as_int(args.get("tokenId"), "tokenId")
        if token_id <= 0:
            raise ToolError("tokenId must be positive")
        if remove_all:
            liquidity = _int_at(self._call_view(manager, "getPositionLiquidity(uint256)(uint128)", str(token_id)), 0)
        else:
            liquidity = _as_int(args.get("liquidity"), "liquidity")
        if liquidity < 0:
            raise ToolError("liquidity must be zero or positive")
        param = self._abi(
            "f(uint256,uint256,uint128,uint128,bytes)",
            str(token_id),
            str(liquidity),
            "0",
            "0",
            "0x",
        )
        plan = self._plan(positions.ACTIONS_DECREASE, param, doc)
        receipt = self._send(manager, "modifyLiquidities(bytes,uint256)", [plan, str(self._deadline())], account)
        received = {}
        try:
            received = _token_moves(receipt["logs"], self._signer_address(account), doc, self.env)
        except ToolError:
            received = {}
        return {
            "tx": receipt["tx"],
            "tokenId": token_id,
            "liquidity": liquidity,
            "received": received,
            "action": "remove_liquidity",
        }

    def _ticks(self, args: dict, doc: dict, spacing: int) -> tuple[int, int]:
        if args.get("tickLower") is not None or args.get("tickUpper") is not None:
            lower = _as_int(args.get("tickLower"), "tickLower")
            upper = _as_int(args.get("tickUpper"), "tickUpper")
        else:
            radius = _as_int(args.get("rangeTicks"), "rangeTicks")
            _sqrt, tick = self._slot0(doc)
            try:
                lower, upper = positions.range_around(tick, radius, spacing)
            except ValueError as exc:
                raise ToolError(str(exc)) from exc
        if lower >= upper:
            raise ToolError("tickLower must be below tickUpper")
        if lower % spacing or upper % spacing:
            raise ToolError(f"ticks must be multiples of {spacing}")
        return lower, upper

    def _slot0(self, doc: dict) -> tuple[int, int]:
        view = self._require(doc, "stateView", "STATE_VIEW")
        values = self._call_view(view, "getSlot0(bytes32)(uint160,int24,uint24,uint24)", doc["poolId"])
        return _int_at(values, 0), _int_at(values, 1)

    def _liquidity_request(self, args: dict, sqrt_price: int, lower: int, upper: int) -> tuple[int, int, int]:
        has_liquidity = args.get("liquidity") is not None
        has_amounts = args.get("amount0") is not None or args.get("amount1") is not None
        if has_liquidity and has_amounts:
            raise ToolError("pass liquidity or amounts, not both")
        if has_liquidity:
            liquidity = _as_int(args.get("liquidity"), "liquidity")
            if liquidity <= 0:
                raise ToolError("liquidity must be positive")
            return liquidity, positions.UINT128_MAX, positions.UINT128_MAX
        amount0 = _as_int(args.get("amount0") or 0, "amount0")
        amount1 = _as_int(args.get("amount1") or 0, "amount1")
        if amount0 < 0 or amount1 < 0 or (amount0 == 0 and amount1 == 0):
            raise ToolError("pass a positive amount0, amount1, or liquidity")
        if amount0 > positions.UINT128_MAX or amount1 > positions.UINT128_MAX:
            raise ToolError("amounts must fit uint128")
        liquidity = positions.liquidity_for_amounts(
            sqrt_price,
            positions.sqrt_price_at_tick(lower),
            positions.sqrt_price_at_tick(upper),
            amount0,
            amount1,
        )
        if liquidity <= 0:
            raise ToolError("those amounts mint no liquidity in this range")
        return liquidity, amount0, amount1

    def _permit_pair(self, doc: dict, account: str, amount0: int, amount1: int) -> list[str]:
        permit2 = doc.get("permit2") or positions.PERMIT2
        manager = doc["positionManager"]
        txs = []
        for token, amount in ((doc["token0"], amount0), (doc["token1"], amount1)):
            if amount == 0:
                continue
            erc20_amount = positions.UINT256_MAX if amount == positions.UINT128_MAX else amount
            permit_amount = positions.UINT160_MAX if amount == positions.UINT128_MAX else amount
            approved = self._send(token, "approve(address,uint256)", [permit2, str(erc20_amount)], account)
            allowed = self._send(
                permit2,
                "approve(address,address,uint160,uint48)",
                [token, manager, str(permit_amount), str(positions.UINT48_MAX)],
                account,
            )
            txs.extend([approved["tx"], allowed["tx"]])
        return txs

    def _plan(self, actions: str, first_param: str, doc: dict) -> str:
        close0 = self._abi("f(address)", doc["token0"])
        close1 = self._abi("f(address)", doc["token1"])
        return self._abi("f(bytes,bytes[])", actions, f"[{first_param},{close0},{close1}]")

    def _abi(self, signature: str, *args: str) -> str:
        text = self.cast(["abi-encode", signature, *args]).strip()
        if not text.startswith("0x"):
            raise ToolError("abi-encode failed")
        return text

    def _deadline(self) -> int:
        text = self.cast(["block", "latest", "--rpc-url", self.rpc, "-f", "timestamp"]).strip()
        return int(text.split()[0], 0) + 3600

    def _periphery(self) -> dict:
        self._guard_chain()
        doc = self._doc()
        if self._chain == 84532:
            doc.setdefault("positionManager", positions.BASE_SEPOLIA_POSITION_MANAGER)
            doc.setdefault("quoter", positions.BASE_SEPOLIA_QUOTER)
            doc.setdefault("stateView", positions.BASE_SEPOLIA_STATE_VIEW)
            doc.setdefault("permit2", positions.PERMIT2)
        return doc

    def _require(self, doc: dict, field: str, env_name: str) -> str:
        value = doc.get(field)
        if not value:
            raise ToolError(f"set {env_name}")
        return value

    def _key(self, doc: dict) -> str:
        key = doc["poolKey"]
        return f"({key['currency0']},{key['currency1']},{int(key['fee'], 16)},{int(key['tickSpacing'])},{key['hooks']})"

    def _doc(self) -> dict:
        if self._deployment is not None:
            return self._deployment
        self._deployment = load_deployment(self.env)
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


def load_deployment(env: dict) -> dict:
    """Pool file plus address env vars. Env wins when both are set. No key is read."""
    doc: dict = {}
    path = env.get("MCP_DEPLOYMENT") or ""
    if path:
        with open(path) as handle:
            loaded = json.load(handle)
        if not isinstance(loaded, dict):
            raise ToolError("deployment file must be a JSON object")
        doc = loaded
    if doc.get("priceOracle") and not doc.get("oracle"):
        doc["oracle"] = doc["priceOracle"]
    pool_key = doc.get("poolKey") or {}
    if pool_key:
        doc.setdefault("token0", pool_key.get("currency0", ""))
        doc.setdefault("token1", pool_key.get("currency1", ""))
        doc.setdefault("hook", pool_key.get("hooks", ""))
    overlay = {
        "HOOK": "hook",
        "POOL_ID": "poolId",
        "TOKEN0": "token0",
        "TOKEN1": "token1",
        "SWAP_ROUTER": "swapRouter",
        "POSITION_MANAGER": "positionManager",
        "QUOTER": "quoter",
        "STATE_VIEW": "stateView",
        "PERMIT2": "permit2",
        "VOLATILITY_ORACLE": "volatilityOracle",
        "PRICE_ORACLE": "oracle",
        "SYMBOL0": "symbol0",
        "SYMBOL1": "symbol1",
        "POOL_MANAGER": "poolManager",
    }
    for env_name, field in overlay.items():
        value = env.get(env_name)
        if value:
            doc[field] = value
    if env.get("TICK_SPACING"):
        doc["tickSpacing"] = int(env["TICK_SPACING"])
    if not doc.get("poolKey") and doc.get("token0") and doc.get("token1") and doc.get("hook"):
        fee = str(doc.get("fee") or "0x800000")
        doc["poolKey"] = {
            "currency0": doc["token0"],
            "currency1": doc["token1"],
            "fee": fee if fee.startswith("0x") else hex(int(fee)),
            "tickSpacing": int(doc.get("tickSpacing") or 60),
            "hooks": doc["hook"],
        }
    if doc.get("poolKey"):
        if env.get("TOKEN0"):
            doc["poolKey"]["currency0"] = env["TOKEN0"]
        if env.get("TOKEN1"):
            doc["poolKey"]["currency1"] = env["TOKEN1"]
        if env.get("HOOK"):
            doc["poolKey"]["hooks"] = env["HOOK"]
        if env.get("TICK_SPACING"):
            doc["poolKey"]["tickSpacing"] = int(env["TICK_SPACING"])
        doc["poolKey"]["tickSpacing"] = int(doc["poolKey"]["tickSpacing"])
    if not doc.get("hook") or not doc.get("poolId") or not doc.get("poolKey"):
        raise ToolError("set MCP_DEPLOYMENT, or HOOK, POOL_ID, TOKEN0, and TOKEN1")
    doc.setdefault("symbol0", "tSTOCK")
    doc.setdefault("symbol1", "tUSDC")
    return doc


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
_AMOUNT = {"type": "string", "description": "Exact input amount in base units, as a positive integer. tSTOCK and tUSDC use 18 decimals, so 1 token is 1000000000000000000."}
_SIDE = {"type": "boolean", "description": "True sells token0 for token1."}

_TICK = {"type": "integer", "description": "Tick boundary. Must be a multiple of the pool tick spacing."}
_RANGE = {
    "type": "integer",
    "description": "Half-width in ticks around the current tick. Used when tickLower and tickUpper are omitted.",
}
_LIQUIDITY = {"type": "string", "description": "Position liquidity as a positive integer. Omit when passing token amounts."}
_TOKEN_AMOUNT = {"type": "string", "description": "Token amount in base units (18 decimals) as a positive integer. The maximum that may be taken."}

TOOLS = [
    _tool(
        "get_pool_status",
        "Read this before trading. Returns the NYSE session, whether the market is open, the trading fee a swap would pay, the volatility print, and the best resting limit ticks.",
        {},
        [],
    ),
    _tool(
        "quote",
        "Simulate one exact-input swap. Returns amountOut and the fee the pool would charge. Does not send a transaction.",
        {"zeroForOne": _SIDE, "amount": _AMOUNT},
        ["zeroForOne", "amount"],
    ),
    _tool(
        "place_market_order",
        "Send a swap now. While the NYSE session is open, a better resting limit order fills first and LPs collect trading fees on the rest. While the session is closed or the feed is stale, the book is skipped.",
        {"account": _ACCOUNT, "zeroForOne": _SIDE, "amount": _AMOUNT},
        ["zeroForOne", "amount"],
    ),
    _tool(
        "place_limit_order",
        "Rest a limit order at a tick. It fills only while the NYSE session is open and the price feed is fresh. zeroForOne true sells token0. Tick 0 is the 1:1 price on this pool.",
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
        "Return the unfilled input of a resting limit order to its maker.",
        {"account": _ACCOUNT, "orderId": {"type": "string", "description": "Order id returned by place_limit_order."}},
        ["orderId"],
    ),
    _tool(
        "claim_limit_order",
        "Pay the maker the filled output of a limit order.",
        {"account": _ACCOUNT, "orderId": {"type": "string", "description": "Order id returned by place_limit_order."}},
        ["orderId"],
    ),
    _tool(
        "get_order",
        "Read one limit order: remaining input and claimable output.",
        {"orderId": {"type": "string", "description": "Order id returned by place_limit_order."}},
        ["orderId"],
    ),
    _tool(
        "add_liquidity",
        "Mint a new Uniswap v4 position NFT in this hook pool through PositionManager. Pass tickLower and tickUpper, or rangeTicks for a band around the current tick. Pass liquidity, or amount0 and amount1. This spends the wallet's tokens.",
        {
            "account": _ACCOUNT,
            "tickLower": _TICK,
            "tickUpper": _TICK,
            "rangeTicks": _RANGE,
            "liquidity": _LIQUIDITY,
            "amount0": _TOKEN_AMOUNT,
            "amount1": _TOKEN_AMOUNT,
        },
        [],
    ),
    _tool(
        "remove_liquidity",
        "Decrease liquidity on a position NFT the wallet owns. Pass tokenId and liquidity, or omit liquidity to remove the whole position. Tokens return to the wallet.",
        {
            "account": _ACCOUNT,
            "tokenId": {"type": "string", "description": "Position NFT id from add_liquidity or get_positions."},
            "liquidity": _LIQUIDITY,
        },
        ["tokenId"],
    ),
    _tool(
        "collect_fees",
        "Collect trading fees owed to a position NFT without removing its liquidity. Pass tokenId.",
        {
            "account": _ACCOUNT,
            "tokenId": {"type": "string", "description": "Position NFT id."},
        },
        ["tokenId"],
    ),
    _tool(
        "get_positions",
        "List this pool's position NFTs owned by the wallet. Returns token id, ticks, and liquidity. Looks at the most recent 250 PositionManager ids.",
        {"account": _ACCOUNT},
        [],
    ),
]


def serve(server: HookServer, stdin, stdout) -> None:
    framing: dict = {"mode": "headers"}
    while True:
        message = read_message(stdin, framing)
        if message is None:
            return
        response = server.handle(message)
        if response is None:
            continue
        if framing["mode"] == "lines":
            stdout.write(json.dumps(response, separators=(",", ":")).encode() + b"\n")
        else:
            stdout.write(encode_message(response))
        stdout.flush()


def main() -> int:
    serve(HookServer(), sys.stdin.buffer, sys.stdout.buffer)
    return 0


if __name__ == "__main__":
    sys.exit(main())
