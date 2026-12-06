"""PositionManager plan helpers. No RPC and no private keys."""

from __future__ import annotations

Q96 = 1 << 96
UINT128_MAX = (1 << 128) - 1
UINT160_MAX = (1 << 160) - 1
UINT256_MAX = (1 << 256) - 1
UINT48_MAX = (1 << 48) - 1

# PositionManager action ids. CLOSE_CURRENCY settles a debt or takes a credit.
MINT_POSITION = 0x02
DECREASE_LIQUIDITY = 0x01
CLOSE_CURRENCY = 0x12
ACTIONS_MINT = "0x021212"
ACTIONS_DECREASE = "0x011212"

TRANSFER_TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
ZERO_TOPIC = "0x" + "00" * 32

# Official Uniswap v4 periphery on Base Sepolia (chain 84532).
# https://developers.uniswap.org/docs/protocols/v4/deployments
BASE_SEPOLIA_POSITION_MANAGER = "0x4B2C77d209D3405F41a037Ec6c77F7F5b8e2ca80"
BASE_SEPOLIA_QUOTER = "0x5e6B8B8AFA7e5CEF6C09dd2A67aBA9FB12C75623"
BASE_SEPOLIA_STATE_VIEW = "0x571291b572ed32ce6751a2cb2486ebee8defb9b4"
PERMIT2 = "0x000000000022D473030F116dDEE9F6B43aC78BA3"


def floor_to(tick: int, spacing: int) -> int:
    return (tick // spacing) * spacing


def ceil_to(tick: int, spacing: int) -> int:
    return -((-tick) // spacing) * spacing


def range_around(tick: int, radius: int, spacing: int) -> tuple[int, int]:
    if radius <= 0:
        raise ValueError("rangeTicks must be positive")
    if spacing <= 0:
        raise ValueError("tick spacing must be positive")
    lower = floor_to(tick - radius, spacing)
    upper = ceil_to(tick + radius, spacing)
    if upper <= lower:
        upper = lower + spacing
    return lower, upper


# Q128.128 multipliers from Uniswap TickMath, one per set bit of |tick|.
_TICK_MULTIPLIERS = (
    0xFFFcb933bd6fad37aa2d162d1a594001,
    0xFFF97272373d413259a46990580e213a,
    0xFFF2e50f5f656932ef12357cf3c7fdcc,
    0xFFE5caca7e10e4e61c3624eaa0941cd0,
    0xFFCB9843d60f6159c9db58835c926644,
    0xFF973b41fa98c081472e6896dfb254c0,
    0xFF2ea16466c96a3843ec78b326b52861,
    0xFE5dee046a99a2a811c461f1969c3053,
    0xFCBE86c7900a88aedcffc83b479aa3a4,
    0xF987a7253ac413176f2b074cf7815e54,
    0xF3392b0822b70005940c7a398e4b70f3,
    0xE7159475a2c29b7443b29c7fa6e889d9,
    0xD097f3bdfd2022b8845ad8f792aa5825,
    0xA9f746462d870fdf8a65dc1f90e061e5,
    0x70d869a156d2a1b890bb3df62baf32f7,
    0x31be135f97d08fd981231505542fcfa6,
    0x9aa508b5b7a84e1c677de54f3e99bc9,
    0x5d6af8dedb81196699c329225ee604,
    0x2216e584f5fa1ea926041bedfe98,
    0x48a170391f7dc42444e8fa2,
)


def sqrt_price_at_tick(tick: int) -> int:
    """sqrt(1.0001^tick) as a Q64.96 integer. Tick 0 is exactly 2^96."""
    if tick < -887272 or tick > 887272:
        raise ValueError("tick is outside the Uniswap range")
    abs_tick = abs(tick)
    price = 1 << 128
    for shift, multiplier in enumerate(_TICK_MULTIPLIERS):
        if abs_tick & (1 << shift):
            price = (price * multiplier) >> 128
    if tick > 0:
        price = ((1 << 256) - 1) // price
    return (price + (1 << 32) - 1) >> 32


def _muldiv(a: int, b: int, denominator: int) -> int:
    return (a * b) // denominator


def liquidity_for_amounts(
    sqrt_price: int, sqrt_lower: int, sqrt_upper: int, amount0: int, amount1: int
) -> int:
    if sqrt_lower > sqrt_upper:
        sqrt_lower, sqrt_upper = sqrt_upper, sqrt_lower
    if sqrt_price <= sqrt_lower:
        return _liquidity0(sqrt_lower, sqrt_upper, amount0)
    if sqrt_price < sqrt_upper:
        liq0 = _liquidity0(sqrt_price, sqrt_upper, amount0)
        liq1 = _liquidity1(sqrt_lower, sqrt_price, amount1)
        return min(liq0, liq1)
    return _liquidity1(sqrt_lower, sqrt_upper, amount1)


def _liquidity0(sqrt_a: int, sqrt_b: int, amount0: int) -> int:
    if sqrt_a > sqrt_b:
        sqrt_a, sqrt_b = sqrt_b, sqrt_a
    intermediate = _muldiv(sqrt_a, sqrt_b, Q96)
    return _muldiv(amount0, intermediate, sqrt_b - sqrt_a)


def _liquidity1(sqrt_a: int, sqrt_b: int, amount1: int) -> int:
    if sqrt_a > sqrt_b:
        sqrt_a, sqrt_b = sqrt_b, sqrt_a
    return _muldiv(amount1, Q96, sqrt_b - sqrt_a)


def decode_ticks(packed: int) -> tuple[int, int]:
    """PositionInfo layout: tickLower at bits 8..31, tickUpper at bits 32..55."""

    def sign24(value: int) -> int:
        value &= 0xFFFFFF
        if value >= 0x800000:
            value -= 0x1000000
        return value

    return sign24(packed >> 8), sign24(packed >> 32)


def minted_token_id(logs: list) -> str | None:
    """ERC-721 mint Transfer(0, to, tokenId). None when the receipt has no mint."""
    for log in logs:
        topics = [str(topic).lower() for topic in log.get("topics") or []]
        if len(topics) < 4 or topics[0] != TRANSFER_TOPIC:
            continue
        if topics[1] != ZERO_TOPIC:
            continue
        return str(int(topics[3], 16))
    return None
