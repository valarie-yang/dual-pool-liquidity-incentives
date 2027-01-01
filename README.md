# Dual-Pool Liquidity Incentives

| Version | Date | Changes |
|---|---|---|
| V1.5 | 2027-01-01 | Record implementation, test results and mainnet fork reproduction steps. |
| V1.4 | 2026-12-27 | Align permissions, reward attribution, reconciliation and acceptance cases. |
| V1.3 | 2026-12-26 | Specify eligibility, custody, settlement, recovery and deterministic acceptance cases. |
| V1.2 | 2026-12-20 | Add settlement examples, receiver checks and cross-pool reconciliation |
| V1.1 | 2026-12-20 | Specify dynamic rewards, NFT custody, recovery and verification |
| V1 | 2026-12-07 | Initial specification |
| Draft | 2026-12-06 | Define campaign scope and funding |

## 1. Overview

Dual-Pool Liquidity Incentives (DLI) funds concurrent rewards for ERC-20 LP holders and Uniswap V3 position owners. A single contract holds the assets. Independent pool ledgers let providers participate, withdraw and claim on different schedules.

**Status** · [Product specification](产品设计.md). Implemented and tested locally and on a mainnet fork. No independent audit or production deployment.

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

Require nonzero addresses, distinct fixed roles outside DLI, distinct LP and RWD, code on every asset and protocol address, and 18 decimals for LP and RWD. Use a standard fixed-supply RWD. Require exact transfers and non-rebasing balances. Verify that the position manager (NPM) reports this factory, that token0 < token1 and that the factory returns a deployed pool with matching factory, tokens and fee. Require ordered ticks within [−887272, 887272], aligned to the pool’s positive tick spacing. Reject failed or malformed configuration reads. Verify deployment provenance, fixed supply policy and asset behavior off-chain. LP supply may vary. The LP and NFT markets may use different underlying assets. Pool 0 is called FT in the ABI. Admin and Guardian may also participate under ordinary user rules.

Check each budget before addition. Reject either value above the cap or the first above the cap minus the second. Compare incoming weight with remaining capacity before addition. Capacity is per pool and measured in raw weight units. For FT the limit is 10¹² whole LP. For NFT compare raw liquidity without applying token decimals. Use one explicit pause flag and the indexed events in §5. Initialize it to false and preserve it on funding. Only admission observes this flag.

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

Admin alone funds, resumes and initiates recovery. Guardian alone pauses. Both roles remain fixed for the entire deployment. A recovery call pays only Admin. Neither role can change campaign dates or rates, force a withdrawal or redirect a user’s claim.

- **Funding.** Admin transfers both budgets together once. Record the exact receipt, individual rates and common timestamps. Failed funding can be retried. Direct transfers never count towards funding or registered stakes.
- **Admission.** Accept deposits from start inclusive until end exclusive while unpaused. Guardian pauses both pools and Admin resumes them at any stage. Pausing preserves timestamps and accrual. Withdrawals, claims and eligible recovery remain open.
- **FT.** Pull positive LP amounts from the caller. Repeated deposits increase weight. Withdraw any positive amount up to the caller’s recorded balance. Only the withdrawn amount stops earning.
- **NFT.** Require an unregistered ID owned by the caller. Check NPM position tokens, fee, exact bounds and positive liquidity. Record the caller and snapshot liquidity. Pull the approved NFT with NPM transferFrom and verify custody with ownerOf. Only the registered staker may withdraw that ID. Clear its record, subtract the snapshot and use safeTransferFrom to the selected receiver. Receipt by a contract requires ERC-721 acceptance. DLI does not accept unsolicited safe transfers.
- **NFT economics.** Each ID earns by snapshot liquidity over time, including time outside the range. The staker retains economic rights while DLI holds the NFT. Third-party additions leave the snapshot unchanged. Added liquidity and uncollected fees follow the original ID on withdrawal. A later stake samples fresh liquidity.
- **Claim.** Pay the caller’s entire available RWD for one pool. Preserve principal and other pool balances. Withdrawals do not transfer rewards. Existing pending amounts survive re-entry and campaign expiry.
- **Transfers.** Reject the zero address and DLI as receivers. The caller may receive funds. Apply one shared reentrancy guard across all nine DLI writes. Update ledgers before outgoing transfers. Use SafeERC20, verifying exact sender debit and recipient credit. A failure rolls back the entire operation. Keep LP and NFT exits independent of reward-token calls and claims independent of LP and NFT calls. Forced gifts can be stranded.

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

Before funding, timestamps and pool ledgers are zero. Admission may already be paused. Pool views reject unknown IDs with InvalidPool. For valid IDs, earned returns zero before funding and until the first second of accrual. With a valid pool and receiver, a claim before funding gives NotFunded. Once funded, an account with no available reward gets NoReward, including the waiting period, the exact start and any time after final payment. Unregistered NFT records return zero fields. **earned** simulates both updates without writing. **poolState.totalPending** includes only settled, unpaid amounts. While weight remains, it can understate aggregate claimable rewards. Sample all views at the same block.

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

Emit one matching DLI event per successful write. Record the requested receiver and snapshot weight on NFT withdrawal. Off-chain history tracks any subsequent forwarding separately. Failures leave no logs or state changes. The shared guard raises `ReentrancyGuardReentrantCall()` before business validation. Within each operation, apply checks in listed order.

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

Use OpenZeppelin Contracts 5.1.0 SafeERC20. Bubble underlying reverts with data. A false return raises SafeERC20FailedOperation(token). Empty successful returns from deployed tokens require the same delta checks. Failed or malformed balance reads give ReceiptMismatch. Check directions before subtracting balances. A sender increase or a receiver decrease also gives ReceiptMismatch. Constructor read failures give InvalidConfiguration.

Map missing IDs, failed admission reads, non-owner callers and eligibility mismatches to InvalidPosition. Missing registrations on withdrawal give NotStakeOwner. Propagate transfer and approval errors. ReceiptMismatch covers inexact ERC-20 movement or unsuccessful custody verification after an apparently successful transfer. After a safe NFT return, require a successful ownerOf read with a nonzero owner other than DLI. Forwarding is allowed. A burn or return to DLI during receipt fails this check. Reconcile transfer logs off-chain. Read current liquidity from NPM at the same block for the withdrawal preview, separately from nftStake. Display unavailable on a failed live read. A live position read is never required for computing the registered weight or accrued RWD.

## 7. Acceptance criteria

Use fresh deployments unless a sequence is specified. Let D = 2,592,000 seconds. Time offsets use the campaign start as zero. In budgets, D raw RWD means 2,592,000 smallest token units. Each bullet starts from its own fixture. Unless specified otherwise, use an 18-decimal LP and RWD, §2 example budgets, distinct funded users and sufficient approvals. NFT liquidity always uses raw integers. Vary one condition at a time. For failures assert the first applicable §6 selector and exact arguments where specified, then verify unchanged balances, finite allowances, NFT ownership and approvals, registration, weights, checkpoints, pending, paid, recovery, timestamps, pause flag and committed logs. Fix the failing condition and retry while eligible. Inspect private fields with a test harness. Explicitly test the combined failures below.

### T01 · Configuration and funding

- Exercise every §2 constructor predicate independently, including reversed tokens, negative misaligned ticks, malformed reads and a mismatched factory. Expect InvalidConfiguration. Accept aligned negative ticks. Verify all bindings, zero records, zero dates and unpaused state.
- In each budget slot test 0, D−1, D+1 and maximum uint256 with D in the other slot. Reject (D−1, D+1) despite its divisible sum. Expect InvalidBudget. Accept (D,D) at one raw unit/s each.
- With one slot D, set the other to each total below minus D. Accept 999999999999999999648000 (the largest divisible total). Reject 10²⁴ for non-divisibility. Reject 1000000000000000002240000, the next divisible total, for exceeding the cap. Both failures give InvalidBudget. Supply enough RWD and allowance in the fixture to isolate the budget validation. Check unauthorized zero funding, successful funding, then repeated zero funding against Unauthorized and AlreadyFunded in order.
- Pre-send LP and RWD. Check no stake or campaign results. Require exact combined RWD debit and credit, unchanged gifts and both dates relative to the funding block.

### T02 · Clock and LP

- Before funding both stakes and a valid claim fail with NotFunded. A valid withdrawal without a record fails with InsufficientStake or NotStakeOwner by asset. One second before start, both stakes fail with NotStarted and claim with NoReward.
- At start admit one user in each pool with weight 100 raw. At offsets 0, 1, D−1, D and D+1 expect each earned amount to equal its rate times the smaller of offset and D. Read without writing. Try additional eligible stakes on separate snapshots at all five times. Only the final two fail with CampaignEnded. In a fresh run per pool a sole entrant with 100 raw weight at D−1 earns exactly one second. Verify withdrawal and claim after expiry.
- A stakes 100 LP at 0, adds 100 at 100, B stakes 200 at 100. A withdraws 100 at 200. Before A’s withdrawal at 200 expect 1.5 and 0.5 RWD respectively. At 500 expect A and B to have 2.5 RWD each and weights 100 and 200 LP. Check wallet deltas. Zero stake and zero withdrawal give InvalidAmount. Withdrawing one raw unit above balance gives InsufficientStake.

### T03 · NFT custody

- Reject wrong tokens, fee, either tick, zero liquidity, unknown ID, malformed position, failed ownership read and approved non-owner with InvalidPosition. Duplicate registration by a non-owner gives AlreadyStaked. Test missing approval separately with the NPM error. Direct safe delivery fails. Plain delivery creates no record or claim.
- Stake liquidity 100. Increase it externally to 160, move price outside the range and verify unchanged weight and continuing accrual. Withdrawing by another caller gives NotStakeOwner. A bad receiver takes priority with InvalidReceiver. Return to C, remove exactly 100 weight, preserve the old user's earned amount and have C stake the same ID at 160 with zero historical reward.
- Test acceptance, rejection, forwarding, return to DLI and simulated burn on receipt under §6. On forwarding from receiver C to E require the withdrawal event to name C, the final owner to be E and the recorded weight to be removed exactly once. Retry rejected returns to a valid wallet. In the 100 → 160 case verify both displayed values, then make the live position read fail and assert the recorded 100 remains visible before exit.

### T04 · Asset independence

For ERC-20 transfers use separate fixtures for revert, false return, empty successful return with exact movement, successful return without exact debit or credit, and unreadable balances. Require success only for the exact empty-return case among those variants. Check §6 including ReceiptMismatch for both directions, funding, claims and recovery. A blocked claim leaves earned intact through both principal exits. Restore RWD and pay exactly once. Disable LP and NPM reads and transfers while claiming. Disable each principal asset separately and exit the other. Check allowance and balance errors independently. For each asset approve only the required amount or individual ID, with no operator-wide grant. Attempt a stake during the pause and expect StakingPaused. Verify the pre-stake allowance or NFT approval is intact. Resume admission. Revoke the asset approval, prove the next eligible stake fails for missing approval, then approve again and stake successfully.

### T05 · Settlement

- Leave both pools empty for 100 seconds. A joins alone with 100 raw weight per pool, exits 10 seconds later, waits 50 seconds, then returns alone at the same weights for 10 seconds. Expect 20 seconds of rewards per pool. At second 170 claim pool 0 to C. Check A’s FT earned is zero, A’s NFT earned still covers 20 seconds and C receives the exact FT reward without gaining any claim entitlement. Check unchanged principal in both pools and NoReward on a second same-time FT claim. Repeat for NFT and verify both pool totals separately.
- In each pool independently use budget D raw RWD for one raw unit/s. A stakes three raw weight units for three seconds. Immediately after exit expect three raw units pending with zero RWD transferred. Repeat with B joining and exiting at second one in the same timestamp with one unit. At second three A exits. Expect two raw units pending for A and zero for B. At expiry recover D−2, including one raw unit lost to rounding. Compare with D−3 in the uninterrupted case. In another fresh run with A alone, a claim at second one gives NoReward because the two floors yield zero. Its rollback must preserve the three-unit outcome.

### T06 · Roles and limits

- Exercise every restricted call as an outsider. Cross-check Admin cannot pause and Guardian cannot resume, fund or recover. Start each check with the required business conditions satisfied and expect Unauthorized. Pause before funding, fund, check paused, reject both stakes before start with NotStarted and at start with StakingPaused. Repeat pause for AlreadyPaused. Resume during the campaign, immediately repeat unpause for NotPaused and admit both assets. Pause again and verify accrual, exits and claims. At end while still paused, check CampaignEnded on both stakes and recover an eligible surplus. Resume after expiry and confirm admission stays closed.
- Exercise both roles and a contract wallet as ordinary users. Test zero and self receivers on each payout. At exactly 10³⁰ per pool admit the last unit, then reject one more and an oversized input with WeightCapExceeded. Free one unit and reuse it. For pool 1 make the final unit a separate NFT and withdraw that whole ID.
- During each transfer callback try each of the nine writes. Expect ReentrancyGuardReentrantCall before role or parameter errors. Verify one successful outer update when caught and full rollback when propagated.

### T07 · Recovery

Check Unauthorized before InvalidPool, then NotFunded on a valid empty pool before funding. Fund both pools with §2 example budgets. Have A enter pool 0 alone with 100 raw units at second 100. At D−1 expect CampaignNotEnded, at D with the stake expect ActivePositions. Recover the other empty pool in full. Exit the remaining position, reserve (D−100) × 0.01 RWD for A, pay exactly 1 RWD to Admin and test NoSurplus after recovery and after later claims. Include full allocation with zero surplus on the first attempt and a fully paused campaign with two empty pools. Gifts stay untouched.

### T08 · Observability and reconciliation

Assert every §5 getter and exact event emitter, signature, indexed fields, data and count. Check pool IDs 2 and 255 on every pool-specific call for InvalidPool with otherwise valid inputs. Test all §6 selectors and precedence. Compare repeated same-block reads and event-derived statistics against the traces below. Run multi-user stateful fuzzing with gifts, partial exits, re-entry and receiver changes. Save failing seeds and operation sequences.

### F01 · Integration

Fork Ethereum mainnet at block 24,000,000. Record source chain 1 separately from the local chain ID. Verify canonical NPM, factory and USDC/WETH 3000 pool bindings and spacing 60. Choose aligned bounds around the current tick. Deploy local LP and RWD fixtures. Mint a real position, approve, stake, accrue positive fees through in-range trading, add liquidity externally and check snapshot weight. Return to C, verify ownership and increased liquidity, then collect positive fees as C without decreasing liquidity. Check both asset deltas against collection outputs.

### Reference traces and invariants

**T05 · LP settlement.** Use the example budgets. Times are seconds from campaign start. A and B each stake 100 LP once. Query both users after the action at each timestamp. Amounts below are in RWD.

| Second | Action | A earned | B earned | Stored pending |
|---:|---|---:|---:|---:|
| 0 | A stakes | 0 | 0 | 0 |
| 1,000 | B stakes | 10 | 0 | 0 |
| 2,000 | A exits | 15 | 5 | 15 |
| 3,000 | B exits | 15 | 15 | 30 |
| 2,592,000 | Admin recovers 25,890 | 15 | 15 | 30 |
| 2,592,001 | A claims | 0 | 15 | 15 |

The NFT pool stays empty in this trace. Recover 12,960 RWD separately. After both recoveries and A's claim, the contract holds precisely B's 15 RWD if there were no gifts. Reject a second FT recovery with NoSurplus.

**T03 · Concurrent positions.** In a fresh campaign, A also stakes 100 LP and two eligible NFTs of liquidity 100 and 300 at start. B stakes an eligible NFT of liquidity 400 at start. At second 800, A withdraws the smaller NFT to C. Check that A retains 2 RWD in pool 1 and C has no claim. At second 1,500, A and B can claim 3.5 and 4 RWD respectively in pool 1. A's pool 0 reward is 15 RWD. Claim pool 1 for A and verify the entire pool 0 ledger and A's LP balance remain unchanged at that timestamp.

**Activity metrics.** Use FTStaked and FTWithdrawn for pool 0, NFTStaked and NFTWithdrawn for pool 1. Treat the requested receiver separately from the staker. Replay confirmed DLI logs in block, transaction and log order per pool. Use block timestamps, include the tail from the last weight change to min(query time, end) during or after the campaign, and count distinct staking callers. Read totalPending from poolState at the same block. Sum elapsed seconds with positive weight divided by elapsed campaign seconds capped at D. Display no ratio until elapsed time is positive. In the T05 LP settlement trace at expiry expect 2 addresses and 3,000/D for LP and 0 addresses and 0 for NFT. In the T05 split-interval run expect two participants despite B contributing zero elapsed seconds. Re-entry by the same address does not add a participant. Report paid, settled pending and recovered separately. Enable recovery only for Admin when funded, ended, empty and the surplus is positive.

**Per-user oracle.** Replay successful actions from inputs and elapsed time in a separate integer ledger. Apply both floors in §4, with no checkpoint advance for previews or reverted calls. At each step compare every user's stored pending, weight, checkpoint, earned and cumulative payouts per pool. Attribute payouts to the claimant and check the actual receiver separately. A test that exchanges two different users’ payouts must fail even if totals match.

**Independent model.** Sum exact rational rewards per interval from balance history. For each pool let K count index updates including the simulated update at the observation timestamp and M count individual settlements including final previews. Compare emissions during positive-weight intervals with paid plus summed earned. The shortfall must be between zero and K + M raw units because each index division loses less than activeWeight / P and each user division loses less than one raw unit.

**State invariants.** For each pool, activeWeight equals summed user weights, totalPending equals summed stored pending, and paid plus summed earned plus recovered never exceeds funding. Under exact-transfer fixtures, LP balance equals FT principal plus cumulative direct LP gifts. Track gifts independently from fixture actions. Each registered ID belongs to DLI and contributes exactly its recorded weight. RWD balance equals cumulative direct RWD gifts plus combined funding less all payouts and recoveries. For each asset check wallet deltas against individual actions as well as the contract balance. Include gifts before funding, during the campaign and after recovery.

## 8. Delivery and operations

[Tested source](https://github.com/valarie-yang/dual-pool-liquidity-incentives/commit/27f3f4591eed4f1bdba892e5d5494a203359362c) · Forge 1.8.6, Solidity 0.8.28, OpenZeppelin Contracts 5.1.0 and forge-std 1.9.7.

Install dependencies with Node.js and npm. Set `MAINNET_RPC_URL` to an Ethereum archive endpoint in the shell for the full run. Without it, F01 skips. Offline runs require a cached Solidity compiler.

```sh
npm ci --ignore-scripts
forge fmt --check
forge test --no-storage-caching --fuzz-seed 0x42
forge test --offline --no-match-test test_F01 --gas-report --fuzz-seed 0x42
forge test --offline --match-test test_T08_LPTrace -vvvv
```

**Verification.** Six suites, 31 tests passed, 0 failed, 0 skipped with F01 enabled. This includes 256 staggered deposit cases and 64 invariant runs of 64 calls each. Without an RPC, 30 passed and F01 skipped. Section 7 remains the acceptance specification.

**Fork bindings.** F01 uses Ethereum block 24,000,000 with local LP and RWD fixtures. The test mints a USDC/WETH position, increases liquidity, executes swaps in both directions and checks that the NFT recipient can collect both assets after withdrawal.

| Binding | Address |
|---|---|
| V3 factory | `0x1F98431c8aD98523631AE4a59f267346ea31F984` |
| Position manager | `0xC36442b4a4522E871399CD717aBDD847Ab11FE88` |
| USDC/WETH 0.30% | `0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8` |
| USDC | `0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48` |
| WETH | `0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2` |

**LP trace.** Starting budgets are 25,920 and 12,960 RWD. Alice and Bob each stake 100 LP at different times and withdraw all principal. Recovery returns 25,890 and 12,960 RWD. Alice directs 15 RWD to Carol. The remaining 15 RWD backs Bob’s claim.

**Local gas report.** These results include reverting paths and exclude F01. They describe the test workload only.

| Call | Median gas | Max gas | Calls |
|---|---:|---:|---:|
| startCampaign | 258390 | 295463 | 322 |
| stakeFT | 142232 | 179745 | 1349 |
| withdrawFT | 117835 | 186247 | 591 |
| stakeNFT | 203945 | 238647 | 632 |
| withdrawNFT | 147808 | 265015 | 521 |
| claim | 117696 | 223169 | 1137 |
| recoverUnallocated | 92003 | 111988 | 43 |

Monitor custody coverage, unresolved withdrawals, paused duration and reward balances. On reconciliation failure, the Guardian pauses admission. Reconcile confirmed logs against on-chain state and test exits before Admin resumes.

### Design references

DLI uses a separate pre-funded rate per pool, raw stake weights with no voting boost, and a fixed-range admission rule with continuous credit while staked. Compare pool allocation, working balances and in-range reward accounting respectively in [MasterChef](https://github.com/sushiswap/masterchef/blob/master/contracts/MasterChef.sol), [Curve LiquidityGaugeV5](https://github.com/curvefi/curve-dao-contracts/blob/master/contracts/gauges/LiquidityGaugeV5.vy) and [Uniswap V3 Staker](https://github.com/Uniswap/v3-staker/blob/main/contracts/UniswapV3Staker.sol).
