// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IMarketFactory {
    function getPool(address, address, uint24) external view returns (address);
}

/// @notice One pre-funded campaign. FT principal and V3 registration liquidity earn independently.
contract DualPoolLiquidityIncentives is ReentrancyGuard {
    using SafeERC20 for IERC20;
    uint256 internal constant DURATION = 30 days;
    uint256 internal constant BUDGET_CAP = 1e24;
    uint256 internal constant WEIGHT_CAP = 1e30;
    uint256 internal constant PRECISION = 1e36;

    address public immutable admin;
    address public immutable guardian;
    address public immutable lpToken;
    address public immutable rewardToken;
    address public immutable positionManager;
    address public immutable factory;
    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    int24 public immutable tickLower;
    int24 public immutable tickUpper;

    uint256 public campaignStart;
    uint256 public campaignEnd;
    bool public paused;

    struct Pool {
        uint256 funded;
        uint256 rate;
        uint256 activeWeight;
        uint256 totalPaid;
        uint256 totalPending;
        uint256 recovered;
        uint256 index;
        uint256 lastUpdate;
    }

    struct Account {
        uint256 weight;
        uint256 checkpoint;
        uint256 pending;
    }

    struct Stake {
        address staker;
        uint128 weight;
    }
    Pool[2] internal pools;
    mapping(uint8 => mapping(address => Account)) internal accounts;
    mapping(uint256 => Stake) public nftStake;

    event CampaignStarted(address indexed admin, uint256 ftBudget, uint256 nftBudget, uint256 start, uint256 end);
    event FTStaked(address indexed user, uint256 amount);
    event FTWithdrawn(address indexed user, address indexed receiver, uint256 amount);
    event NFTStaked(address indexed user, uint256 indexed tokenId, uint128 liquidity);
    event NFTWithdrawn(
        address indexed user, uint256 indexed tokenId, address indexed receiver, uint128 liquidityAtStake
    );
    event RewardClaimed(address indexed user, uint8 indexed poolId, address indexed receiver, uint256 amount);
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

    constructor(
        address admin_,
        address guardian_,
        address lp_,
        address reward_,
        address npm_,
        address factory_,
        address token0_,
        address token1_,
        uint24 fee_,
        int24 lower_,
        int24 upper_
    ) {
        if (
            admin_ == address(0) || guardian_ == address(0) || admin_ == guardian_ || admin_ == address(this)
                || guardian_ == address(this)
        ) revert InvalidConfiguration();
        if (
            lp_ == address(0) || reward_ == address(0) || npm_ == address(0) || factory_ == address(0)
                || token0_ == address(0) || token1_ == address(0) || lp_ == reward_ || token0_ >= token1_
                || token0_.code.length == 0 || token1_.code.length == 0
        ) {
            revert InvalidConfiguration();
        }
        admin = admin_;
        guardian = guardian_;
        lpToken = lp_;
        rewardToken = reward_;
        positionManager = npm_;
        factory = factory_;
        token0 = token0_;
        token1 = token1_;
        fee = fee_;
        tickLower = lower_;
        tickUpper = upper_;
        _validateMarket();
    }

    function _validateMarket() private view {
        if (
            _config(lpToken, abi.encodeWithSignature("decimals()")) != 18
                || _config(rewardToken, abi.encodeWithSignature("decimals()")) != 18
        ) revert InvalidConfiguration();
        bytes memory getFactory = abi.encodeWithSignature("factory()");
        if (_config(positionManager, getFactory) != uint160(factory)) revert InvalidConfiguration();
        uint256 poolWord = _config(factory, abi.encodeCall(IMarketFactory.getPool, (token0, token1, fee)));
        if (poolWord > type(uint160).max) revert InvalidConfiguration();
        address market = address(uint160(poolWord));
        if (
            _config(market, getFactory) != uint160(factory)
                || _config(market, abi.encodeWithSignature("token0()")) != uint160(token0)
                || _config(market, abi.encodeWithSignature("token1()")) != uint160(token1)
                || _config(market, abi.encodeWithSignature("fee()")) != fee
        ) revert InvalidConfiguration();
        uint256 spacing = _config(market, abi.encodeWithSignature("tickSpacing()"));
        if (
            spacing == 0 || spacing > uint24(type(int24).max) || tickLower >= tickUpper || tickLower < -887272
                || tickUpper > 887272
        ) {
            revert InvalidConfiguration();
        }
        int24 step = int24(uint24(spacing));
        if (tickLower % step != 0 || tickUpper % step != 0) revert InvalidConfiguration();
    }

    function _config(address target, bytes memory query) private view returns (uint256) {
        if (target.code.length == 0) revert InvalidConfiguration();
        (bool ok, bytes memory data) = target.staticcall(query);
        if (!ok || data.length != 32) revert InvalidConfiguration();
        return abi.decode(data, (uint256));
    }

    /// @notice Fund both pools in a single transfer. Budgets use raw RWD.
    function startCampaign(uint256 ftBudget, uint256 nftBudget) external nonReentrant {
        if (msg.sender != admin) revert Unauthorized();
        if (campaignStart != 0) revert AlreadyFunded();
        if (
            ftBudget == 0 || nftBudget == 0 || ftBudget > BUDGET_CAP || nftBudget > BUDGET_CAP - ftBudget
                || ftBudget % DURATION != 0 || nftBudget % DURATION != 0
        ) revert InvalidBudget();
        _move(rewardToken, admin, address(this), ftBudget + nftBudget);
        campaignStart = block.timestamp + 1 hours;
        campaignEnd = campaignStart + DURATION;
        for (uint8 i; i < 2; ++i) {
            Pool storage p = pools[i];
            p.funded = i == 0 ? ftBudget : nftBudget;
            p.rate = p.funded / DURATION;
            p.lastUpdate = campaignStart;
        }
        emit CampaignStarted(admin, ftBudget, nftBudget, campaignStart, campaignEnd);
    }

    function pause() external nonReentrant {
        if (msg.sender != guardian) revert Unauthorized();
        if (paused) revert AlreadyPaused();
        paused = true;
        emit Paused(msg.sender);
    }

    function unpause() external nonReentrant {
        if (msg.sender != admin) revert Unauthorized();
        if (!paused) revert NotPaused();
        paused = false;
        emit Unpaused(msg.sender);
    }

    function _admit() private view {
        if (campaignStart == 0) revert NotFunded();
        if (block.timestamp < campaignStart) revert NotStarted();
        if (block.timestamp >= campaignEnd) revert CampaignEnded();
        if (paused) revert StakingPaused();
    }

    function stakeFT(uint256 amount) external nonReentrant {
        _admit();
        if (amount == 0) revert InvalidAmount();
        _increase(0, amount);
        _move(lpToken, msg.sender, address(this), amount);
        emit FTStaked(msg.sender, amount);
    }

    function withdrawFT(uint256 amount, address receiver) external nonReentrant {
        _receiver(receiver);
        if (amount == 0) revert InvalidAmount();
        if (amount > accounts[0][msg.sender].weight) revert InsufficientStake();
        _decrease(0, amount);
        _move(lpToken, address(this), receiver, amount);
        emit FTWithdrawn(msg.sender, receiver, amount);
    }

    /// @notice Register the current liquidity once. Later increases follow the NFT without changing rewards.
    function stakeNFT(uint256 tokenId) external nonReentrant {
        _admit();
        if (nftStake[tokenId].staker != address(0)) revert AlreadyStaked();
        if (_owner(tokenId) != msg.sender) revert InvalidPosition();
        uint128 liquidity = _liquidity(tokenId);
        _increase(1, liquidity);
        nftStake[tokenId] = Stake(msg.sender, liquidity);
        IERC721(positionManager).transferFrom(msg.sender, address(this), tokenId);
        if (_owner(tokenId) != address(this)) revert ReceiptMismatch();
        emit NFTStaked(msg.sender, tokenId, liquidity);
    }

    function withdrawNFT(uint256 tokenId, address receiver) external nonReentrant {
        _receiver(receiver);
        Stake memory s = nftStake[tokenId];
        if (s.staker != msg.sender) revert NotStakeOwner();
        delete nftStake[tokenId];
        _decrease(1, s.weight);
        IERC721(positionManager).safeTransferFrom(address(this), receiver, tokenId);
        // A receiver may forward the NFT in its acceptance hook.
        address holder = _owner(tokenId);
        if (holder == address(0) || holder == address(this)) revert ReceiptMismatch();
        emit NFTWithdrawn(msg.sender, tokenId, receiver, s.weight);
    }

    function _owner(uint256 id) private view returns (address) {
        (bool ok, bytes memory data) = positionManager.staticcall(abi.encodeCall(IERC721.ownerOf, (id)));
        if (!ok || data.length != 32) return address(0);
        uint256 value = abi.decode(data, (uint256));
        return value > type(uint160).max ? address(0) : address(uint160(value));
    }

    function _liquidity(uint256 id) private view returns (uint128) {
        (bool ok, bytes memory data) = positionManager.staticcall(abi.encodeWithSignature("positions(uint256)", id));
        if (!ok || data.length != 384) revert InvalidPosition();
        // Validate all twelve static ABI words, including padding, before narrowing.
        uint256[12] memory w = abi.decode(data, (uint256[12]));
        if (
            w[0] > type(uint96).max || w[1] > type(uint160).max || w[2] != uint160(token0) || w[3] != uint160(token1)
                || w[4] != fee || int256(w[5]) != tickLower || int256(w[6]) != tickUpper || w[7] == 0
                || w[7] > type(uint128).max || w[10] > type(uint128).max || w[11] > type(uint128).max
        ) revert InvalidPosition();
        return uint128(w[7]);
    }

    function claim(uint8 poolId, address receiver) external nonReentrant {
        Pool storage p = _pool(poolId);
        _receiver(receiver);
        if (campaignStart == 0) revert NotFunded();
        Account storage a = _settle(poolId);
        uint256 amount = a.pending;
        if (amount == 0) revert NoReward();
        a.pending = 0;
        p.totalPending -= amount;
        p.totalPaid += amount;
        _move(rewardToken, address(this), receiver, amount);
        emit RewardClaimed(msg.sender, poolId, receiver, amount);
    }

    /// @notice All weights must be settled before any surplus leaves this pool.
    function recoverUnallocated(uint8 poolId) external nonReentrant {
        if (msg.sender != admin) revert Unauthorized();
        Pool storage p = _pool(poolId);
        if (campaignStart == 0) revert NotFunded();
        if (block.timestamp < campaignEnd) revert CampaignNotEnded();
        if (p.activeWeight != 0) revert ActivePositions();
        uint256 surplus = p.funded - p.totalPaid - p.totalPending - p.recovered;
        if (surplus == 0) revert NoSurplus();
        p.recovered += surplus;
        _move(rewardToken, address(this), admin, surplus);
        emit UnallocatedRecovered(poolId, admin, surplus);
    }

    function _increase(uint8 id, uint256 amount) private {
        if (amount > WEIGHT_CAP - pools[id].activeWeight) revert WeightCapExceeded();
        Account storage a = _settle(id);
        a.weight += amount;
        pools[id].activeWeight += amount;
    }

    function _decrease(uint8 id, uint256 amount) private {
        Account storage a = _settle(id);
        a.weight -= amount;
        pools[id].activeWeight -= amount;
    }

    function _preview(Pool storage p) private view returns (uint256 t, uint256 index) {
        t = Math.max(campaignStart, Math.min(block.timestamp, campaignEnd));
        index = p.index;
        if (p.activeWeight != 0) index += Math.mulDiv((t - p.lastUpdate) * p.rate, PRECISION, p.activeWeight);
    }

    function _settle(uint8 id) private returns (Account storage a) {
        Pool storage p = pools[id];
        a = accounts[id][msg.sender];
        // Advance even when empty so the next entrant never receives idle emissions.
        (p.lastUpdate, p.index) = _preview(p);
        uint256 delta = Math.mulDiv(a.weight, p.index - a.checkpoint, PRECISION);
        a.checkpoint = p.index;
        a.pending += delta;
        p.totalPending += delta;
    }

    function _pool(uint8 id) private view returns (Pool storage p) {
        if (id > 1) revert InvalidPool();
        return pools[id];
    }

    function poolState(uint8 poolId)
        external
        view
        returns (
            uint256 funded,
            uint256 rate,
            uint256 activeWeight,
            uint256 totalPaid,
            uint256 totalPending,
            uint256 recovered
        )
    {
        Pool storage p = _pool(poolId);
        return (p.funded, p.rate, p.activeWeight, p.totalPaid, p.totalPending, p.recovered);
    }

    function earned(uint8 poolId, address user) external view returns (uint256) {
        (, uint256 index) = _preview(_pool(poolId));
        Account storage a = accounts[poolId][user];
        return a.pending + Math.mulDiv(a.weight, index - a.checkpoint, PRECISION);
    }

    function weightOf(uint8 poolId, address user) public view returns (uint256) {
        if (poolId > 1) revert InvalidPool();
        return accounts[poolId][user].weight;
    }

    function ftBalanceOf(address user) external view returns (uint256) {
        return accounts[0][user].weight;
    }

    function _receiver(address to) private view {
        if (to == address(0) || to == address(this)) revert InvalidReceiver();
    }

    function _balance(address token, address who) private view returns (uint256) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeCall(IERC20.balanceOf, (who)));
        if (!ok || data.length != 32) revert ReceiptMismatch();
        return abi.decode(data, (uint256));
    }

    function _move(address token, address from, address to, uint256 amount) private {
        uint256 debit = _balance(token, from);
        uint256 credit = _balance(token, to);
        if (from == address(this)) IERC20(token).safeTransfer(to, amount);
        else IERC20(token).safeTransferFrom(msg.sender, to, amount);
        uint256 left = _balance(token, from);
        uint256 received = _balance(token, to);
        if (left > debit || received < credit || debit - left != amount || received - credit != amount) {
            revert ReceiptMismatch();
        }
    }
}
