# Fee-change controls

The hook owner can change a pool's fees today, in the same transaction as the call. Every owner setter emits an event. Ownership transfer is two steps: `transferOwnership` sets a pending owner, and that address must call `acceptOwnership`. There is no renounce.

This note lists ways to slow a fee change down, or to limit how far one change can move the fee. It does not choose one. The owner decides before mainnet, and nothing below is implemented.

The fee unit is a hundredth of a bip. The contract already rejects a fee above 100_000 (10%) and rejects a set where the base fee is above the closed fee or the closed fee is above the stale fee.

## Options

1. **Leave it as it is.** The owner calls `configurePool` or `setDefaults` and the new numbers are live in that transaction. A compromised owner, or a bad call, changes the fee in the next block. LPs see `PoolConfigured` or `DefaultsUpdated` and can exit after the fact.

2. **Timelock on every fee change.** The owner proposes a new fee set. The proposal is public. It becomes the live config only after a delay (one day and seven days are the usual lengths). The owner can cancel during the delay. LPs can remove liquidity before the new fee is charged. The delay applies to `configurePool` and to `setDefaults`. Oracle, ramp, and staleness-threshold changes can use the same queue or a separate one.

3. **Per-change cap, absolute.** Each call may move `baseFee`, `closedFee`, or `staleFee` by at most a fixed number of units (for example 500, which is 0.05%). A larger move reverts. The cap is the same for an increase and a decrease, or it can be tighter on increases. The owner can still walk the fee to the 10% ceiling over many calls.

4. **Per-change cap, relative.** Each call may move a fee by at most a percentage of its current value (for example 25%). A pool whose base fee is 3000 can move by at most 750 in one call. A fee of zero needs a separate absolute step, or the first non-zero value is a special case.

5. **Cap for a small change, timelock for the rest.** A change inside the cap applies in the same transaction. A change outside the cap is queued for the delay in option 2. The event says which path was used.

6. **Two roles.** A fee operator can move fees inside the cap. Only the owner can change the cap, the delay, the oracle, or the staleness thresholds. Changes to the cap and the delay can themselves sit behind the timelock. The owner can remove the operator.

7. **Bounds only, plus an off-chain process.** The contract keeps the current checks (order, 10% ceiling, staleness bounds) and adds no delay and no per-change cap. The owner is a multisig, and the signers follow a written process for how large a fee change they will sign. The chain does not enforce that process.

## What is not decided here

Which option, if any, is added before mainnet. The lengths (the delay, the absolute cap, the relative cap) are part of that decision. This repository does not implement a timelock or a per-change cap.
