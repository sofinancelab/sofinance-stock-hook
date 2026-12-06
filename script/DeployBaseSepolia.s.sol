// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/console2.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {MockPriceOracle} from "../src/oracles/MockPriceOracle.sol";
import {StockHoursHook} from "../src/StockHoursHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {DeployGuard} from "./DeployGuard.sol";

/// @notice Deploy the hook on Base Sepolia and open one demo pool from the owner key.
/// @dev Chain id must be 84532. The PoolManager address is the Base Sepolia deployment from
///      https://developers.uniswap.org/docs/protocols/v4/deployments and is not overridable.
///
///      The broadcaster is the constructor owner, so `setDefaults` does not revert `NotOwner`.
///      The same key then deploys two test tokens, calls `configurePool`, and calls
///      `PoolManager.initialize` itself. `afterInitialize` reverts `PoolNotRegistered` without
///      that configure, and reverts `NotOwner` when `sender` is a router or the PositionManager.
///      The pool fee is `DYNAMIC_FEE_FLAG` (`0x800000`). No liquidity is added.
///
///      There is no official tokenized-stock test token on Base Sepolia. A 6-decimal test USD
///      also does not fit this 18-decimal 1:1 pool, and this script cannot mint one. Both legs
///      are contracts deployed here: "SoFinance Test Stock" (`tSTOCK`) and "SoFinance Test USD"
///      (`tUSDC`). They are test-only.
///
///      The hook has no setter that must run after `initialize`. When this script deploys the
///      mock oracle, it pushes one print afterward so the new pool is not left on an empty feed.
///      It also deploys `VolatilityOracle`, authorizes the broadcaster as a keeper, registers a
///      volatility schedule (cap 1.00% between 20% and 80% annualized), and stores one fresh
///      20% print so the pool is not stuck on the stale trading fee. `LimitOrderBook` is the
///      library the hook delegatecalls. Its address is read from the linked hook bytecode.
///      `transferOwnership` is last, and only when `HOOK_OWNER` is a different address. That
///      address must `acceptOwnership` before it can change the pool. The pool already exists.
///
///      Logs the hook, the PoolKey, and the PoolId, and writes `deployments/base-sepolia.json`.
///      `initializeTx` in that file is filled by `script/fill_base_sepolia_deployment.py` from the
///      broadcast receipt. Forge does not return the transaction hash to the script.
///
///      Required env: PRIVATE_KEY, and a Base Sepolia RPC when broadcasting.
///      Optional env: HOOK_OWNER, ORACLE_ADDRESS.
contract DeployBaseSepolia is DeployGuard {
    using PoolIdLibrary for PoolKey;

    string public constant DEPLOYMENT_PATH = "deployments/base-sepolia.json";
    uint160 internal constant SQRT_PRICE_1_1 = 79_228_162_514_264_337_593_543_950_336;
    int24 internal constant TICK_SPACING = 60;

    StockHoursHook internal hook;
    VolatilityOracle internal volOracle;
    PoolKey internal poolKey;
    address internal oracle;
    address internal book;
    address internal stock;
    address internal usd;
    int24 internal openedTick;
    bool internal pushedMockPrint;

    function run() external {
        _requireBaseSepolia();

        uint256 key = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(key);
        address nextOwner = vm.envOr("HOOK_OWNER", deployer);
        oracle = vm.envOr("ORACLE_ADDRESS", address(0));
        bool deployMock = oracle == address(0);

        (address predictedHook, bytes32 salt) = _mine(IPoolManager(BASE_SEPOLIA_POOL_MANAGER), deployer);

        vm.startBroadcast(key);
        hook = _deployMined(IPoolManager(BASE_SEPOLIA_POOL_MANAGER), deployer, salt, predictedHook);
        volOracle = new VolatilityOracle(deployer);
        volOracle.setKeeper(deployer, true);
        if (deployMock) {
            oracle = address(new MockPriceOracle());
            console2.log("Deployed MockPriceOracle", oracle);
        }
        hook.setDefaults(3_000, 10_000, 30_000, 1 hours, 4 days, 0, oracle);

        stock = address(new MockERC20("SoFinance Test Stock", "tSTOCK", 18));
        usd = address(new MockERC20("SoFinance Test USD", "tUSDC", 18));
        (address currency0, address currency1) = _sorted(stock, usd);
        poolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(hook))
        });

        // Allowlist first. initialize checks it, and the caller here is the owner, not a router.
        hook.configurePool(poolKey, 3_000, 10_000, 30_000, 1 hours, 4 days, 0, oracle);
        hook.configureVolatility(poolKey, address(volOracle), 10_000, 2_000, 8_000);
        openedTick = IPoolManager(BASE_SEPOLIA_POOL_MANAGER).initialize(poolKey, SQRT_PRICE_1_1);
        if (deployMock) {
            MockPriceOracle(oracle).set(100e8, block.timestamp);
            pushedMockPrint = true;
        }
        volOracle.updateVolatility(poolKey.toId(), 2_000);
        if (nextOwner != deployer) hook.transferOwnership(nextOwner);
        vm.stopBroadcast();

        book = _limitOrderBook(address(hook));

        PoolId id = poolKey.toId();
        console2.log("hook", address(hook));
        console2.log("VolatilityOracle", address(volOracle));
        console2.log("LimitOrderBook", book);
        console2.log("currency0", Currency.unwrap(poolKey.currency0));
        console2.log("currency1", Currency.unwrap(poolKey.currency1));
        console2.log("fee", uint256(poolKey.fee));
        console2.log("tickSpacing", uint256(uint24(poolKey.tickSpacing)));
        console2.log("hooks", address(poolKey.hooks));
        console2.log("poolId", vm.toString(PoolId.unwrap(id)));
        console2.log("testStock", stock);
        console2.log("testUsd", usd);
        console2.log("Initialized tick");
        console2.logInt(openedTick);
        if (pushedMockPrint) console2.log("Post-init mock print pushed");
        console2.log("PoolManager", BASE_SEPOLIA_POOL_MANAGER);
        console2.log("Owner", deployer);
        if (nextOwner != deployer) console2.log("Pending owner", nextOwner);
        console2.log("Deployment file", DEPLOYMENT_PATH);

        _writeDeployment(deployer, nextOwner == deployer ? address(0) : nextOwner, id);
    }

    function _sorted(address a, address b) internal pure returns (address currency0, address currency1) {
        (currency0, currency1) = a < b ? (a, b) : (b, a);
    }

    function _writeDeployment(address owner_, address pendingOwner, PoolId id) internal {
        vm.createDir("deployments", true);
        // `writeLine` appends, so clear the file first.
        vm.writeFile(DEPLOYMENT_PATH, "");
        vm.writeLine(DEPLOYMENT_PATH, "{");
        _lineUint("chainId", block.chainid);
        _lineAddress("poolManager", BASE_SEPOLIA_POOL_MANAGER);
        _lineAddress("hook", address(hook));
        _lineAddress("owner", owner_);
        _lineAddress("pendingOwner", pendingOwner);
        _lineAddress("oracle", oracle);
        _lineAddress("volatilityOracle", address(volOracle));
        _lineAddress("limitOrderBook", book);
        _lineUint("volFeeCap", 10_000);
        _lineUint("volLowBps", 2_000);
        _lineUint("volHighBps", 8_000);
        _lineAddress("testStock", stock);
        _lineAddress("testUsd", usd);
        vm.writeLine(DEPLOYMENT_PATH, '  "poolKey": {');
        _lineAddress("currency0", Currency.unwrap(poolKey.currency0), "    ");
        _lineAddress("currency1", Currency.unwrap(poolKey.currency1), "    ");
        vm.writeLine(DEPLOYMENT_PATH, string.concat('    "fee": "', _feeHex(poolKey.fee), '",'));
        vm.writeLine(
            DEPLOYMENT_PATH,
            string.concat('    "tickSpacing": ', vm.toString(uint256(uint24(poolKey.tickSpacing))), ",")
        );
        vm.writeLine(DEPLOYMENT_PATH, string.concat('    "hooks": "', vm.toString(address(poolKey.hooks)), '"'));
        vm.writeLine(DEPLOYMENT_PATH, "  },");
        vm.writeLine(DEPLOYMENT_PATH, string.concat('  "poolId": "', vm.toString(PoolId.unwrap(id)), '",'));
        vm.writeLine(DEPLOYMENT_PATH, '  "initializeTx": ""');
        vm.writeLine(DEPLOYMENT_PATH, "}");
    }

    function _lineUint(string memory key, uint256 value) internal {
        vm.writeLine(DEPLOYMENT_PATH, string.concat('  "', key, '": ', vm.toString(value), ","));
    }

    function _lineAddress(string memory key, address value) internal {
        _lineAddress(key, value, "  ");
    }

    function _lineAddress(string memory key, address value, string memory indent) internal {
        vm.writeLine(DEPLOYMENT_PATH, string.concat(indent, '"', key, '": "', vm.toString(value), '",'));
    }

    /// @dev `DYNAMIC_FEE_FLAG` is `0x800000`. Six hex digits, zero padded.
    function _feeHex(uint24 fee) internal pure returns (string memory) {
        bytes16 alphabet = "0123456789abcdef";
        bytes memory out = new bytes(6);
        for (uint256 i; i < 6; ++i) {
            out[5 - i] = bytes1(alphabet[(fee >> (4 * i)) & 0xf]);
        }
        return string.concat("0x", string(out));
    }
}
