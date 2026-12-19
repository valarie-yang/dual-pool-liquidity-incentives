# Dual-Pool Liquidity Incentives

| Version | Date | Changes |
|---|---|---|
| V1.1 | 2026-12-20 | Specify dynamic rewards, NFT custody, recovery and verification |
| V1 | 2026-12-07 | Initial specification |
| Draft | 2026-12-06 | Define campaign scope and funding |

## 1. Overview

Dual-Pool Liquidity Incentives (DLI) funds concurrent rewards for ERC-20 LP holders and Uniswap V3 position owners. A single contract holds the assets. Independent pool ledgers let providers participate, withdraw and claim on different schedules.

**Status** · [Product specification](产品设计.md). Implementation, tests and deployment are pending.

## 2. Deployment and campaign parameters

The implementation takes these constructor arguments in order.

```text
constructor(
    address admin,
    address guardian,
    address lpToken,
    address rewardToken,
    address positionManager,
    address factory,
    address token0,
    address token1,
    uint24 fee,
    int24 tickLower,
    int24 tickUpper
)
```

Require nonzero addresses, distinct fixed roles outside DLI, distinct LP and RWD, code on every asset and protocol address, and 18 decimals for LP and RWD. Use a standard fixed-supply RWD. Require exact transfers and non-rebasing balances. Verify that the position manager (NPM) reports this factory, that token0 < token1 and that the factory returns a deployed pool with matching factory, tokens and fee. Require ordered ticks within [−887272, 887272], aligned to the pool’s positive tick spacing. Reject failed or malformed configuration reads. Verify deployment provenance separately.

Deploy the selected LP first. To integrate Asterion, use its pool share token as the immutable LP and register the resulting DLI address in client configuration. Verify both asset getters on the intended chain before enabling approvals.

| Setting | Rule |
|---|---|
| FT pool 0 | Weight equals LP principal in raw units |
| NFT pool 1 | Weight equals summed liquidity recorded at admission |
| Weight cap | 10³⁰ per pool, equality allowed |
| Campaign | Start one hour after funding, end 2,592,000 seconds later |
| Funding | Positive raw budgets divisible by 2,592,000, sum ≤ 10²⁴ raw RWD |
| Example | 25,920 and 12,960 RWD yield 0.01 and 0.005 RWD/s respectively |

## 3. Functional requirements

- **Funding.** Admin transfers both budgets together once. Record the exact receipt, individual rates and common timestamps. Failed funding can be retried. Direct transfers never count towards funding or registered stakes.
- **Admission.** Accept deposits from start inclusive until end exclusive while unpaused. Guardian pauses both pools and Admin resumes them at any stage. Pausing preserves timestamps and accrual. Withdrawals, claims and eligible recovery remain open.
- **FT.** Pull positive LP amounts from the caller. Repeated deposits increase weight. Withdraw any positive amount up to the caller’s recorded balance. Only the withdrawn amount stops earning.
- **NFT.** Require an unregistered ID owned by the caller. Check NPM position tokens, fee, exact bounds and positive liquidity. Record the caller and snapshot liquidity. Pull the approved NFT with NPM transferFrom and verify custody with ownerOf. Only the registered staker may withdraw that ID. Clear its record, subtract the snapshot and use safeTransferFrom to the selected receiver. Receipt by a contract requires ERC-721 acceptance. DLI does not accept unsolicited safe transfers.
- **NFT economics.** Each ID earns by snapshot liquidity over time, including time outside the range. The staker retains economic rights while DLI holds the NFT. Third-party additions leave the snapshot unchanged. Added liquidity and uncollected fees follow the original ID on withdrawal. A later stake samples fresh liquidity.
- **Claim.** Pay the caller’s entire available RWD for one pool. Preserve principal and other pool balances. Withdrawals do not transfer rewards. Existing pending amounts survive re-entry and campaign expiry.
- **Transfers.** Reject the zero address and DLI as receivers. The caller may receive funds. Apply one shared reentrancy guard across all writes. Update ledgers before outgoing transfers. Use SafeERC20, verifying exact sender debit and recipient credit. A failure rolls back the entire operation. Keep LP and NFT exits independent of reward-token calls and claims independent of LP and NFT calls. Forced gifts can be stranded.

## 4. Reward accounting

Maintain separate state per pool and per (pool, account). Initialize the stored time at campaign start and index at zero. Before every stake, withdrawal or claim, update the affected pool and settle the caller using the **old** weights.

```text
P = 10^36
t = max(start, min(now, end))
emission = (t - lastUpdate) * rate
if activeWeight > 0:
    index += floor(emission * P / activeWeight)
lastUpdate = t
delta = floor(userWeight * (index - checkpoint) / P)
pending += delta
totalPending += delta
checkpoint = index
```

Use full-precision mulDiv for scaled products. Discard fractional remainders at each division. Empty intervals advance time without allocating rewards. A new user with zero weight advances the checkpoint before gaining weight. On claim, clear personal pending, subtract the payout from totalPending and add it to totalPaid.

Before funding, timestamps and pool ledgers are zero. Admission may already be paused. Unknown pool IDs revert. Unregistered NFT records return zero fields. **earned** simulates both updates without writing. **poolState.totalPending** includes only settled, unpaid amounts. While weight remains, it can understate all user claims.

At or after campaign end, only Admin may recover a pool with zero weight. At that point all entitlements have settled. Increment recovered by `funded - totalPaid - totalPending - recovered` and send exactly that positive amount to Admin. Future claims reduce pending and increase paid equally. An outstanding position delays recovery for its pool alone.

## 5. Required public interface

```solidity
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IDualPoolLiquidityIncentives {
    function startCampaign(uint256 ftBudget, uint256 nftBudget) external;
    function stakeFT(uint256 amount) external;
    function withdrawFT(uint256 amount, address receiver) external;
    function stakeNFT(uint256 tokenId) external;
    function withdrawNFT(uint256 tokenId, address receiver) external;
    function claim(uint8 poolId, address receiver) external;
    function pause() external;
    function unpause() external;
    function recoverUnallocated(uint8 poolId) external;

    function poolState(uint8 poolId) external view returns (
        uint256 funded, uint256 rate, uint256 activeWeight,
        uint256 totalPaid, uint256 totalPending, uint256 recovered
    );
    function weightOf(uint8 poolId, address user)
        external view returns (uint256);
    function earned(uint8 poolId, address user)
        external view returns (uint256);
    function ftBalanceOf(address user) external view returns (uint256);
    function nftStake(uint256 tokenId)
        external view returns (address staker, uint128 weight);
    function campaignStart() external view returns (uint256);
    function campaignEnd() external view returns (uint256);
    function paused() external view returns (bool);
    function admin() external view returns (address);
    function guardian() external view returns (address);
    function lpToken() external view returns (address);
    function rewardToken() external view returns (address);
    function positionManager() external view returns (address);
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function tickLower() external view returns (int24);
    function tickUpper() external view returns (int24);

    event CampaignStarted(address indexed admin, uint256 ftBudget, uint256 nftBudget,
        uint256 start, uint256 end);
    event FTStaked(address indexed user, uint256 amount);
    event FTWithdrawn(address indexed user, address indexed receiver, uint256 amount);
    event NFTStaked(address indexed user, uint256 indexed tokenId, uint128 liquidity);
    event NFTWithdrawn(address indexed user, uint256 indexed tokenId,
        address indexed receiver, uint128 liquidityAtStake);
    event RewardClaimed(address indexed user, uint8 indexed poolId,
        address indexed receiver, uint256 amount);
    event Paused(address indexed guardian);
    event Unpaused(address indexed admin);
    event UnallocatedRecovered(uint8 indexed poolId, address indexed recipient, uint256 amount);

    error InvalidConfiguration();
    error Unauthorized();
    error AlreadyFunded();
    error InvalidBudget();
    error ReceiptMismatch();
    error NotFunded();
    error NotStarted();
    error CampaignEnded();
    error StakingPaused();
    error InvalidAmount();
    error WeightCapExceeded();
    error AlreadyStaked();
    error InvalidPosition();
    error InvalidReceiver();
    error InsufficientStake();
    error NotStakeOwner();
    error InvalidPool();
    error NoReward();
    error AlreadyPaused();
    error NotPaused();
    error CampaignNotEnded();
    error ActivePositions();
    error NoSurplus();
}
```

## 6. Events and failures

Emit one matching DLI event per successful write. Record the actual recipient and snapshot weight on NFT withdrawal. Failures leave no logs or state changes. The shared guard raises `ReentrancyGuardReentrantCall()` before business validation. Within each operation, apply checks in listed order.

- Constructor — InvalidConfiguration.
- startCampaign — Unauthorized, AlreadyFunded, InvalidBudget, ReceiptMismatch.
- Both stakes — NotFunded, NotStarted, CampaignEnded, StakingPaused, then the relevant checks below.
- stakeFT — InvalidAmount, WeightCapExceeded, ReceiptMismatch.
- stakeNFT — AlreadyStaked, InvalidPosition, WeightCapExceeded, ReceiptMismatch.
- withdrawFT — InvalidReceiver, InvalidAmount, InsufficientStake, ReceiptMismatch.
- withdrawNFT — InvalidReceiver, NotStakeOwner, ReceiptMismatch.
- claim — InvalidPool, InvalidReceiver, NotFunded, NoReward, ReceiptMismatch.
- pause and unpause — Unauthorized, then AlreadyPaused or NotPaused respectively.
- recoverUnallocated — Unauthorized, InvalidPool, NotFunded, CampaignNotEnded, ActivePositions, NoSurplus, ReceiptMismatch.

Map missing IDs, failed admission reads, non-owner callers and eligibility mismatches to InvalidPosition. Missing registrations on withdrawal give NotStakeOwner. Propagate transfer and approval errors. ReceiptMismatch covers inexact ERC-20 movement or unsuccessful custody verification after an apparently successful transfer. After a safe NFT return, require a successful ownerOf read with a nonzero owner other than DLI. Forwarding is allowed. A burn or return to DLI during receipt fails this check. Reconcile transfer logs off-chain.

## 7. Acceptance criteria

| ID | Required evidence |
|---|---|
| T01 | Test all configuration checks, zero and non-divisible budgets, largest valid total (999999999999999999648000 raw), nominal cap (not divisible) and next multiple (1000000000000000002240000 raw), retry, repeated funding and prefunded gifts. |
| T02 | Check one second before, at and after both boundaries. Exercise repeated deposits, partial exits and exact account balances. |
| T03 | Reject wrong pool, range, zero liquidity, non-owner, missing authorization and duplicate ID. Verify multiple IDs, third-party additions, safe return and retry after rejection. |
| T04 | Exercise independent failures of RWD, LP and NPM. Prove that blocked payouts preserve claims and allow principal exits. |
| T05 | Test empty intervals, rounding, same-second writes, full exit, re-entry and claim after expiry. |
| T06 | Check roles, pause cycles, invalid receivers, exact weight cap and cap plus one. Attempt nested writes during transfers and check atomic rollback. |
| T07 | Test active-position recovery rejection, unpaid reserves, idle budgets, one-pool recovery, later claims and repeated recovery. |
| T08 | Assert every getter, event field, error selector and accounting invariant. Run randomized multi-user sequences and preserve failing seeds. |
| F01 | Pin Ethereum chain ID 1 and a block. Record NPM, factory, tokens, pool, fee and ticks. Mint a real position on the fork, stake it, accrue fees, add liquidity externally, return the ID and collect fees as recipient. |

**Reference trace.** At the example FT rate, A stakes 100 LP at start. B adds 100 LP after 1,000 seconds. A exits after another 1,000 seconds. At second 3,000, A and B each have 15 RWD available before claims. After B exits, with no further stakes or payouts, recovery at expiry returns 25,890 RWD and leaves 30 RWD reserved. An empty NFT pool returns 12,960 RWD separately.

**Independent model.** Sum exact rational rewards per interval from balance history. For each pool let K count index updates and M count individual settlements including final previews. Compare emissions during positive-weight intervals with paid plus summed earned. The shortfall must be between zero and K + M raw units because each index division loses less than activeWeight / P and each user division loses less than one raw unit.

**State invariants.** For each pool, activeWeight equals summed user weights, totalPending equals summed stored pending, and paid plus summed earned plus recovered never exceeds funding. LP balance covers FT principal. Each registered ID belongs to DLI and contributes exactly its recorded weight. RWD balance covers combined funding less all payouts and recoveries.

## 8. Delivery and operations

Target Solidity 0.8.28, OpenZeppelin Contracts 5.1.0 and Foundry. Keep the main implementation and minimal market interfaces in `src/DualPoolLiquidityIncentives.sol`. Organize tests in `test/DualPoolLiquidityIncentives.t.sol`. Pin toolchain and dependencies, include configuration and record the tested commit.

Run unit, fuzz and invariant suites with `forge test`. Run F01 against an archive RPC with a pinned block. Publish commands, counts, gas reports, deployment bindings and an execution trace. A mock run cannot satisfy F01.

Monitor custody coverage, unresolved withdrawals, paused duration and reward balances. On reconciliation failure, the Guardian pauses admission. Reconcile confirmed logs against on-chain state and test exits before Admin resumes.

Protocol references include [Uniswap V3 Staker](https://github.com/Uniswap/v3-staker) for NFT custody and [Curve](https://github.com/curvefi/curve-core) for LP incentives.
