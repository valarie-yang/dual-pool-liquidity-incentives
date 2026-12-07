# Dual-Pool Liquidity Incentives

A pre-funded, two-pool incentive protocol for ERC-20 liquidity providers and Uniswap V3 position NFT holders.

**Status:** Specification only. Implementation, tests and deployment are pending.

## Product behavior

Two independent 30-day campaigns share a start and end timestamp. Pool 0 accepts one fixed standard LP ERC20; pool 1 accepts NFT positions in one configured V3 pool and identical aligned range. NFT weight is liquidity measured at deposit, not its value or active in-range time. No cross-pool reward allocation.

| Parameter | Value |
|---|---|
| Funding | 25,920 RWD for FT; 12,960 RWD for NFT (example) |
| Emission | 0.01 / 0.005 RWD per second |
| Start | Funding time + 1 hour |
| Duration | 2,592,000 seconds |
| Weight cap | 10³⁰ per pool |
| Index precision | 10³⁶ |
| Admin controls | Campaign funding, resumption, unallocated budget recovery |
| Guardian controls | Pause new staking only |

## Architecture

A single custody contract contains two independent pool ledgers, per-user checkpoints, and an NFT registry. The reward asset is independent of LP. NPM position fees stay attached to the original NFT. Use minimal ABI interfaces in the main source; no validator operation or new AMM.

## Public operations

- **startCampaign(ftBudget,nftBudget):** Admin; one successful funding, positive divisible budgets with sum ≤1,000,000 RWD, exact receipts.
- **stakeFT(amount):** deposit during active unpaused campaign; checkpoint before weight changes.
- **withdrawFT(amount,receiver):** return some or all of caller's recorded LP; independent reward claim.
- **stakeNFT(tokenId):** validate owner, configured position, fixed range and positive L; custody original tokenId.
- **withdrawNFT(tokenId,receiver):** only registered staker; remove recorded L, return original NFT.
- **claim(poolId,receiver):** pay caller's pending rewards for one pool, no effect on deposited principal.
- **pause / unpause:** Guardian stops deposits, Admin resumes. Withdrawals and claims remain available.
- **recoverUnallocated(poolId):** Admin; only after campaign ends and that pool has zero active weight. Reserve all earned unpaid rewards; recover funded−paid−pending−previous recovery.

## Required public interface

~~~solidity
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
~~~

Fixed configuration getters and constructor are specified below.

## Accounting and checks

```text
elapsed = clamp(now, start, end) - lastUpdate
indexIncrease = floor(elapsed * rate * P / totalWeight)
userAccrual = floor(userWeight * indexDelta / P)
```

With zero weight only advance time. Settle using old weight before each change. Each pool tracks funding, paid, crystallized pending and recovered. Direct gifts do not mint positions or rewards. NFT third-party liquidity increases do not change recorded reward weight. Out-of-range NFT positions remain eligible for this protocol's incentive, not guaranteed AMM fees. Validate exact transfer, recipient, position ownership, time, bounds and role; failed calls revert atomically.

The [product design (中文)](产品设计.md) defines user behavior; technical specification and acceptance follow below. ABI declarations will live in the same main source file.

## Testing

- Funding, exact receipts, lifecycle and role boundaries.
- Dynamic FT participation, partial withdrawal and exact reference intervals.
- NFT eligibility, ownership, original token return, actual fork.
- Independent pools, frozen withdrawn entitlement, no redistribution of empty intervals.
- Surplus recovery only after all active positions leave; unpaid rewards remain covered.
- Unit/event/error, fuzz and invariant testing; failed transfer and reentrancy.

## Intended structure

```text
src/DualPoolLiquidityIncentives.sol
test/DualPoolLiquidityIncentives.t.sol
foundry.toml
```

Source and test files are initialized as empty placeholders; no implementation or test results are claimed. Use Solidity ^0.8.28 and pinned OZ v5.1.0. Mock and mainnet fork tests are organized inside one test file; no real funds. References: [Curve Core](https://github.com/curvefi/curve-core), [Uniswap V3 Staker](https://github.com/Uniswap/v3-staker). The protocol has distinct incentive math, not a copy of either system.

## Detailed engineering specification（中文）

### 2. 由函数确定产品架构

| 函数 | 谁调用 | 核心责任 |
|---|---|---|
| startCampaign() | Admin，仅一次 | 实收一次注资，记录两预算/速率、统一时间 |
| stakeFT() | 持有 LP 的用户，活动中未暂停 | 旧权重结算，精确实收，增加 FT 本金与权重 |
| withdrawFT() | 有 FT 本金的用户 | 旧权重结算，减少本金/权重，返还 LP |
| stakeNFT() | 原 NFT owner，活动中未暂停 | 验证 NPM owner、pool、range、L；转入原 NFT，按记录 L 增权 |
| withdrawNFT() | 登记 NFT owner | 结算旧权重，清除登记，原 tokenId 返还 |
| claim() | 有未领取 RWD 的用户 | 计算并支付该池待领，不操作 LP/NFT |
| pause() / unpause() | Guardian / Admin | 停止/恢复两池的新质押，不阻断退出、领取 |
| recoverUnallocated() | Admin | 活动结束且该池活动权重=0 后，仅退回未形成用户负债的预算 |

9 个业务写入口。构造函数：
~~~solidity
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
);
~~~

地址非零，admin≠guardian、lpToken≠rewardToken，资产和协议地址有代码，LP/RWD 18 decimals；NPM.factory 与指定 factory 一致、factory.getPool 有代码，池 token0/token1/fee/tickSpacing 对应，token0<token1、上下界在 TickMath 合法范围内且对齐实际 spacing，lower<upper。测试可部署已知 mock；正式部署记录配置并 fork 核验，不接受 arbitrary user-chosen NPM。用户不能修改 pool 配置。

### 3. 独立资金账本

两个 Pool（索引0/1）分别存 funded、rate、weight、rewardPerWeight、lastUpdate、totalPaid、totalPending、recovered；User(poolId,user) 存 weight、checkpoint、pending。FT user weight = 持仓 LP 数量，NFT user weight = 该人已登记仓位 L 之和。NFT record(tokenId) 存 staker、liquidityAtStake，staker 不为0表示登记。RWD balance 必须覆盖两个池的预算减已付减已回收；LP 实际余额≥FT 总本金；每个登记 NFT ownerOf 必为协议。ERC20/NFT 直接误转不增加个人权重；不可任意 rescue，原 NFT 只返登记用户。无代币重复计费。

每个 pool 以 start 为初始 lastUpdate。有效时间 = max(start,min(now,end))。有权重的区间 reward = elapsed×rate；G += floor(reward×P / poolWeight)，空池仅推进时钟（未分配奖励不会追溯给后来者）。结算个人 pending += floor(userWeight×(G−checkpoint)/P)，totalPending 同增，checkpoint 更新为 G。所有 stake/withdraw/claim 在改变权重/付款前结算对应 pool 与 user；从无参与过的用户使用当前 G 作为初始 checkpoint。P大于每池权重上限，采用 Math.mulDiv；全局与个人分段向下取整，不结转小数。对同一池任意有限测试序列，累计有权重区间理想分配与付+待领差不超过 K+M wei（K 全局指数更新区间数，M 个人结算/最终预览次数）；单独核对欠发与超发。不同池的 rate、检查点、负债独立。

示例：FT A质押100 LP，先独占1,000秒分10 RWD；B在其后质押100 LP，接下来的1,000秒二者各5。A提现后，B独占后来产生的奖励，A 已赚15仍可领取。若 NFT池没有参与者，其同期预算不流入 FT。与 Solidity1 固定报名分母相比，因为允许活动期动态参与，这次才真正需要指数。

recoverUnallocated：仅对应池 t≥end 且 totalWeight=0（所有仓位清算并形成 pending）。available = funded−totalPaid−totalPending−recovered；大于0才允许，先增加 recovered 再向固定 Admin 返还。每池退出者尚未领的 pending 永远保留；后续 claim 减 totalPending 加 totalPaid，不改变可回收额度。不得回收其它池预算、FT本金、NFT、直接误转的 surplus。若有人未退出，回收等待；Guardian 暂停不能阻挡退出。不能通过提前无权重清零变相回收预算。

### 4. FT/NFT 业务规则与安全

- startCampaign：先鉴权、再检查未开始及合法预算；精确 transferFrom 总额，记录各预算；失败全回滚，允许重试。start/end 为统一时间，claim 未注资返回 NotFunded。任何已注资但尚无可领奖励的用户 NoReward。
- stakeFT：amount>0，实收等于 amount，上限校验，使用 caller 作为持有人；禁止未开始/结束/暂停。重复存入与部分退出是必要功能，不能让新增本金获得过去收益。
- stakeNFT：使用 NPM.positions(tokenId) 及 ownerOf；必须由原 owner 调用并已授权协议；ownerOf 不存在的 tokenId 统一映射 InvalidPosition，token0/token1/fee/range 完全匹配，L>0，未登记，NFT池 cap 不超。通过固定 NPM.transferFrom 转入并核验 ownerOf；不为未经登记 NFT 提供通用 ERC721Receiver 或转移入口。安全转账误转将拒绝；强制普通转账误转可能不可恢复。外部增配至已登记 NFT 不改变快照 L，新增流动性和 fees 随原 NFT 返还，即时 claim RWD 与 NFT 手续费区分。
- NFT 激励按同范围的 L×质押时间，不依据是否处于现价区间。出界时仍可获得 RWD，不保证 LP 交易手续费；不将其宣传为 Uniswap 官方 time-in-range 奖励。真实 NPM 的 LP fees 仍附在仓位中，退出后原 owner 自行 collect；协议无取费与自动复投权限。
- withdrawFT/NFT、claim 均允许活动中、结束后和暂停时，检查 receiver 非零且非合约自身；仅本人取回自己的资产，可向指定地址支付，不代用户提款。先做结算/账本变更，再操作外部转账，转账失败原子回滚；NFT 返还采用 safeTransferFrom，接收方必须支持。FT 本金转出精确，RWD 领取精确；分别独立，对方资产转账异常不阻断本资产退出。
- pause/unpause 可以在活动前后使用，重复同状态回滚。仅影响 stake；不能用暂停拒绝正常退出、历史奖励领取和经过限定的余量回收。
- 所有写入口 nonReentrant；SafeERC20 与 exact-transfer 校验；使用本地 NPM/Factory/Pool 最小 ABI，同一主 .sol 文件定义。错误检查依序见下表。零金额操作、无效 poolId/receiver、权限、cap、未登记均有明确错误；底层标准代币/NPM 错误传播。

### 5. 接口、事件与错误约定

### 公共接口签名

完整公共接口见上文 Required public interface。

固定配置另提供公开 getter；未单独建立接口文件。

查询：`campaignStart(),campaignEnd(),paused()`；`poolState(uint8 poolId) returns (uint256 funded,uint256 rate,uint256 activeWeight,uint256 totalPaid,uint256 totalPending,uint256 recovered)`（pending 是已经落账的负债，不含尚未结算的 active entitlement；只有 activeWeight=0 才可据此 recovery）；`weightOf(uint8,address),earned(uint8,address),ftBalanceOf(address)`；`nftStake(uint256) returns(address staker,uint128 weight)`；固定 admin/guardian/lpToken/rewardToken/NPM/factory/pair/fee/range 必须可读。初始未注资时全部活动账本零；已退出又再质押不丢 pending。earned 为当前预览包含未落账奖励，不改状态，invalid poolId 抛 InvalidPool。

**startCampaign**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** Unauthorized, AlreadyFunded, InvalidBudget, ReceiptMismatch

**stakeFT**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** NotFunded, NotStarted, CampaignEnded, StakingPaused, InvalidAmount, WeightCapExceeded, ReceiptMismatch

**stakeNFT**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** NotFunded, NotStarted, CampaignEnded, StakingPaused, AlreadyStaked, InvalidPosition（不存在/非本人/池或区间不符/L=0）, WeightCapExceeded, ReceiptMismatch

**withdrawFT**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** InvalidReceiver, InvalidAmount, InsufficientStake, ReceiptMismatch

**withdrawNFT**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** InvalidReceiver, NotStakeOwner（含不存在）, ReceiptMismatch

**claim**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** InvalidPool, InvalidReceiver, NotFunded, NoReward, ReceiptMismatch

**pause/unpause**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** Unauthorized, AlreadyPaused/NotPaused

**recoverUnallocated**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** Unauthorized, InvalidPool, NotFunded, CampaignNotEnded, ActivePositions, NoSurplus, ReceiptMismatch

**constructor**

- **业务检查顺序（ReentrancyGuard 先执行，外部错误传播）：** InvalidConfiguration


事件（成功各一次，失败无保留日志）：
CampaignStarted(admin indexed,ftBudget,nftBudget,start,end)；FTStaked(user indexed,amount)；FTWithdrawn(user indexed,receiver indexed,amount)；NFTStaked(user indexed,tokenId indexed,liquidity)；NFTWithdrawn(user indexed,tokenId indexed,receiver indexed,liquidityAtStake)；RewardClaimed(user indexed,poolId indexed,receiver indexed,amount)；Paused(guardian indexed)、Unpaused(admin indexed)；UnallocatedRecovered(poolId indexed,recipient indexed,amount)。金额 uint256，poolId uint8，NFT L uint128；时间 uint256。三个 indexed 字段以内。

### 7. 验收（必需）

**T01**

- 构造错误/预算整除、两池注资、误转未计预算、重复、精确实收、时间边界

**T02**

- FT 多人不同时刻加入、加减仓、A/B算例、旧权重先结算、到期前后及暂停/结束退出

**T03**

- NFT 正确/错误池及 tick、L=0、非owner、未授权、重复ID、多个NFT同一user、原ID返还、第三方增配不自动增权

**T04**

- 两池权重与预算不串，NFT退仓不影响FT，claim不调用底层LP/NPM，FT/NFT提现不要求RWD transfer成功

**T05**

- 空池时段、不足wei、同秒、claim顺序、退出后复入、未领历史奖励、结束后不增长

**T06**

- guardian/admin分权、重复暂停/恢复、ceil/floor与cap、失败回滚、recipient安全、重入回调

**T07**

- 在权重不为0时回收拒绝；
- 全退后 reserved pending 仍可领取，回收只等于预算−实付−pending−已回收；
- 无人期及两池独立；
- 重复0回收拒绝

**T08**

- 所有读接口、事件、错误 selector、实际余额；
- fuzz/Handler: poolWeight=Σuser weight；
- FT LP≥totalWeight，NFT登记ownerOf=合约；
- totalPaid+Σearned+recovered≤funded；
- RWD实收覆盖两预算净额。
- 独立参考区间模型验证欠发上界

**F01**

- 固定 fork 区块记录 V3 NPM/factory/pool/token/fee/range；
- 真实持仓创建与 NFT 转入返还、手续费留原仓；
- 合格条件不足则记录拒绝/未执行，不把 mock 当真实


### 8. 文件、实现顺序和成熟度

拟仅建 `src/DualPoolLiquidityIncentives.sol`、`test/DualPoolLiquidityIncentives.t.sol`，NPM ABI、测试替身和 fork test 均同文件组合；foundry.toml 与 OZ v5.1.0 / Solidity ^0.8.28 后续配置。两个合约不是必需（两个逻辑池不是两个独立资金托管合约）。

顺序：FT托管与时间→单用户指数→多人变动与结算→NFT归属和 weight→独立预算/回收→权限与事件→unit/fuzz/invariant/fork。接口/验收先定，源码和测试均为空白占位，业务实现及验证尚未完成，本设计不声明已通过编译、安全审计或部署。
