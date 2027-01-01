// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {DualPoolLiquidityIncentives as DLI} from "../src/DualPoolLiquidityIncentives.sol";

contract GuardProbe {
    DLI internal target;
    bool internal bubble;
    uint256 public checks;

    function hook(DLI pool, bool propagate) external {
        target = pool;
        bubble = propagate;
    }

    function _check() internal {
        DLI t = target;
        if (address(t) == address(0)) return;
        if (bubble) t.pause();
        bytes[9] memory inputs = [
            abi.encodeCall(t.startCampaign, (0, 0)),
            abi.encodeCall(t.stakeFT, (0)),
            abi.encodeCall(t.withdrawFT, (0, address(0))),
            abi.encodeCall(t.stakeNFT, (0)),
            abi.encodeCall(t.withdrawNFT, (0, address(0))),
            abi.encodeCall(t.claim, (2, address(0))),
            abi.encodeCall(t.pause, ()),
            abi.encodeCall(t.unpause, ()),
            abi.encodeCall(t.recoverUnallocated, (2))
        ];
        for (uint256 i; i < 9; i++) {
            (bool ok, bytes memory data) = address(t).call(inputs[i]);
            require(
                !ok
                    && keccak256(data)
                        == keccak256(abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector)),
                "guard"
            );
            checks++;
        }
    }
}

contract Token is ERC20, GuardProbe {
    enum Mode {
        Normal,
        Blocked,
        False,
        Empty,
        Short,
        Extra,
        BadRead,
        NoRead,
        Reverse
    }
    Mode public mode;
    error Blocked();

    constructor(address owner) ERC20("Fixture", "T") {
        _mint(owner, 1e32);
    }

    function fault(Mode v) external {
        mode = v;
    }

    function balanceOf(address u) public view override returns (uint256) {
        if (mode == Mode.NoRead) revert Blocked();
        if (mode == Mode.BadRead) {
            assembly { return(0, 1) }
        }
        return super.balanceOf(u);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (mode == Mode.Blocked) revert Blocked();
        if (mode == Mode.Reverse) {
            super._update(to, from, 1);
            return;
        }
        super._update(from, to, amount);
        if (mode == Mode.Short) super._update(to, address(0), 1);
        if (mode == Mode.Extra) super._update(from, address(0), 1);
        _check();
        if (mode == Mode.False) {
            assembly {
                mstore(0, 0)
                return(0, 32)
            }
        }
        if (mode == Mode.Empty) {
            assembly { return(0, 0) }
        }
    }
}

contract Market is ERC721, GuardProbe {
    address public token0;
    address public token1;
    uint24 public fee = 3000;
    int24 public tickSpacing = 60;
    int24 public tick;
    mapping(uint256 => uint128) public liquidity;
    bool public ignore;
    bool public offline;

    constructor(address x, address y) ERC721("Position", "NFT") {
        token0 = x;
        token1 = y;
    }

    function factory() external view returns (address) {
        return address(this);
    }

    function getPool(address, address, uint24) external view returns (address) {
        return address(this);
    }

    function issue(address who, uint256 id, uint128 l) external {
        _mint(who, id);
        liquidity[id] = l;
    }

    function change(uint256 id, uint128 l, int24 t) external {
        liquidity[id] = l;
        tick = t;
    }

    function fail(bool skip, bool unavailable) external {
        ignore = skip;
        offline = unavailable;
    }

    function transferFrom(address from, address to, uint256 id) public override {
        require(!offline);
        if (ignore) return;
        super.transferFrom(from, to, id);
        _check();
    }

    function burn(uint256 id) external {
        require(ownerOf(id) == msg.sender);
        _burn(id);
    }

    function positions(uint256 id) external view returns (uint256[12] memory w) {
        require(!offline);
        w[2] = uint160(token0);
        w[3] = uint160(token1);
        w[4] = fee;
        w[5] = uint256(int256(-120));
        w[6] = 120;
        w[7] = liquidity[id];
    }
}

contract Wallet is IERC721Receiver, GuardProbe {
    address next;

    function route(address n) external {
        next = n;
    }

    function onERC721Received(address, address, uint256 id, bytes calldata) external returns (bytes4) {
        _check();
        if (next == address(1)) Market(msg.sender).burn(id);
        else if (next != address(0)) Market(msg.sender).transferFrom(address(this), next, id);
        return this.onERC721Received.selector;
    }
}

contract Harness is DLI {
    constructor(address a, address g, address lp, address r, address m, address x, address y)
        DLI(a, g, lp, r, m, m, x, y, 3000, -120, 120)
    {}

    function books(uint8 i, address u) external view returns (Pool memory, Account memory) {
        return (pools[i], accounts[i][u]);
    }
}

abstract contract Fixture is Test {
    Token lp;
    Token rw;
    Market m;
    Harness d;
    address admin = makeAddr("admin");
    address guardian = makeAddr("guardian");
    address a = makeAddr("Alice");
    address b = makeAddr("Bob");
    address c = makeAddr("Carol");
    address x;
    address y;
    uint256 constant D = 30 days;
    uint256 constant F = 25920 ether;
    uint256 constant N = 12960 ether;
    uint256 constant R = 0.01 ether;
    uint256 constant CAP = 1e30;
    uint256 start;

    function setUp() public virtual {
        lp = new Token(admin);
        rw = new Token(admin);
        x = address(new Token(admin));
        y = address(new Token(admin));
        if (x > y) (x, y) = (y, x);
        m = new Market(x, y);
        d = new Harness(admin, guardian, address(lp), address(rw), address(m), x, y);
        vm.startPrank(admin);
        rw.approve(address(d), 1e30);
        lp.transfer(a, 2 * CAP);
        lp.transfer(b, 2 * CAP);
        lp.transfer(guardian, 2 * CAP);
        vm.stopPrank();
        for (uint256 i; i < 4; i++) {
            address u = [a, b, admin, guardian][i];
            vm.prank(u);
            lp.approve(address(d), 2 * CAP);
            _issue(u, i + 1, 100);
        }
    }

    function _issue(address u, uint256 id, uint128 l) internal {
        m.issue(u, id, l);
        vm.prank(u);
        m.approve(address(d), id);
    }

    function _fund(uint256 ft, uint256 nft) internal {
        vm.prank(admin);
        d.startCampaign(ft, nft);
        start = d.campaignStart();
    }

    function _open() internal {
        _fund(F, N);
        _time(0);
    }

    function _time(uint256 dt) internal {
        vm.warp(start + dt);
    }

    function _both() internal {
        vm.startPrank(a);
        d.stakeFT(100);
        d.stakeNFT(1);
        vm.stopPrank();
    }

    function _exit() internal {
        vm.startPrank(a);
        d.withdrawFT(100, a);
        d.withdrawNFT(1, a);
        vm.stopPrank();
    }

    function _fail(address u, bytes4 err) internal {
        vm.prank(u);
        vm.expectRevert(err);
    }

    function _pool(uint8 i) internal view returns (DLI.Pool memory p) {
        (p,) = d.books(i, a);
    }

    function _digest() internal view returns (bytes32) {
        (DLI.Pool memory p, DLI.Account memory u) = d.books(0, a);
        (DLI.Pool memory q, DLI.Account memory v) = d.books(1, a);
        bytes32 h = keccak256(abi.encode(p, q, u, v, d.paused(), d.campaignStart(), d.campaignEnd()));
        return keccak256(
            abi.encode(
                h,
                lp.allowance(a, address(d)),
                rw.allowance(admin, address(d)),
                m.ownerOf(1),
                m.getApproved(1),
                lp.balanceOf(a),
                rw.balanceOf(a),
                lp.balanceOf(address(d)),
                rw.balanceOf(address(d))
            )
        );
    }
}

contract DualPoolLiquidityIncentivesTest is Fixture {
    function test_T01_Initial() public view {
        assertEq(d.admin(), admin);
        assertEq(d.guardian(), guardian);
        assertEq(d.lpToken(), address(lp));
        assertEq(d.rewardToken(), address(rw));
        assertEq(d.positionManager(), address(m));
        assertEq(d.factory(), address(m));
        assertEq(d.token0(), x);
        assertEq(d.token1(), y);
        assertEq(d.fee(), 3000);
        assertEq(d.tickLower(), -120);
        assertEq(d.tickUpper(), 120);
        assertFalse(d.paused());
        assertEq(d.campaignStart() + d.campaignEnd(), 0);
        (address owner, uint128 w) = d.nftStake(1);
        assertEq(owner, address(0));
        assertEq(w, 0);
        for (uint8 i; i < 2; i++) {
            (uint256 f, uint256 r, uint256 v, uint256 paid, uint256 pending, uint256 recovered) = d.poolState(i);
            assertEq(f + r + v + paid + pending + recovered + d.weightOf(i, a) + d.earned(i, a), 0);
        }
    }

    function _bad(address[8] memory p, int24 lo, int24 hi) internal {
        vm.expectRevert(DLI.InvalidConfiguration.selector);
        new DLI(p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], 3000, lo, hi);
    }

    function test_T01_Configuration() public {
        address[8] memory p = [admin, guardian, address(lp), address(rw), address(m), address(m), x, y];
        for (uint256 i; i < 8; i++) {
            address old = p[i];
            p[i] = address(0);
            _bad(p, -120, 120);
            if (i >= 2) {
                p[i] = a;
                _bad(p, -120, 120);
            }
            p[i] = old;
        }
        p[0] = guardian;
        _bad(p, -120, 120);
        p[0] = admin;
        p[3] = address(lp);
        _bad(p, -120, 120);
        p[3] = address(rw);
        p[5] = x;
        _bad(p, -120, 120);
        p[5] = address(m);
        p[6] = y;
        p[7] = x;
        _bad(p, -120, 120);
        p[6] = x;
        p[7] = y;
        _bad(p, -121, 120);
        _bad(p, -120, 119);
        _bad(p, 120, 120);
        _bad(p, -887280, 120);
        _bad(p, -120, 887280);
        string[7] memory signatures =
            ["decimals()", "decimals()", "token0()", "token1()", "fee()", "factory()", "tickSpacing()"];
        for (uint256 j; j < 7; j++) {
            address t = j == 0 ? address(lp) : j == 1 ? address(rw) : address(m);
            bytes memory q = abi.encodeWithSignature(signatures[j]);
            vm.mockCall(t, q, abi.encode(0));
            _bad(p, -120, 120);
            vm.mockCall(t, q, hex"12");
            _bad(p, -120, 120);
            vm.mockCallRevert(t, q, hex"01");
            _bad(p, -120, 120);
            vm.clearMockedCalls();
        }
        vm.mockCall(address(m), abi.encodeCall(m.getPool, (x, y, 3000)), abi.encode(a));
        _bad(p, -120, 120);
    }

    function test_T01_Budget() public {
        uint256 largest = 999999999999999999648000;
        uint256[6] memory bad = [uint256(0), D - 1, D + 1, type(uint256).max, 1e24 - D, largest];
        _fail(a, DLI.Unauthorized.selector);
        d.startCampaign(0, 0);
        for (uint256 i; i < bad.length; i++) {
            _fail(admin, DLI.InvalidBudget.selector);
            d.startCampaign(bad[i], D);
            _fail(admin, DLI.InvalidBudget.selector);
            d.startCampaign(D, bad[i]);
        }
        _fail(admin, DLI.InvalidBudget.selector);
        d.startCampaign(D - 1, D + 1);
        assertEq(d.campaignStart(), 0);
        _fund(D, largest - D);
        assertEq(_pool(0).rate, 1);
        assertEq(rw.balanceOf(address(d)), largest);
        _fail(admin, DLI.AlreadyFunded.selector);
        d.startCampaign(0, 0);
    }

    function test_T02_Clock() public {
        _fail(a, DLI.NotFunded.selector);
        d.stakeFT(1);
        _fail(a, DLI.NotFunded.selector);
        d.stakeNFT(1);
        _fail(a, DLI.NotFunded.selector);
        d.claim(0, a);
        _fail(a, DLI.InsufficientStake.selector);
        d.withdrawFT(1, a);
        _fail(a, DLI.NotStakeOwner.selector);
        d.withdrawNFT(1, a);
        _fund(F, N);
        vm.warp(start - 1);
        _fail(a, DLI.NotStarted.selector);
        d.stakeFT(1);
        _fail(a, DLI.NotStarted.selector);
        d.stakeNFT(1);
        _fail(a, DLI.NoReward.selector);
        d.claim(0, a);
        _time(0);
        _both();
        _fail(a, DLI.NoReward.selector);
        d.claim(1, a);
        uint256[5] memory offsets = [uint256(0), 1, D - 1, D, D + 1];
        for (uint256 i; i < 5; i++) {
            _time(offsets[i]);
            bytes32 old = _digest();
            uint256 value = (i >= 3 ? D : offsets[i]) * R;
            assertEq(d.earned(0, a), value);
            assertEq(d.earned(1, a), value / 2);
            assertEq(_digest(), old);
            uint256 snap = vm.snapshotState();
            vm.startPrank(b);
            if (i >= 3) vm.expectRevert(DLI.CampaignEnded.selector);
            d.stakeFT(1);
            if (i >= 3) vm.expectRevert(DLI.CampaignEnded.selector);
            d.stakeNFT(2);
            vm.stopPrank();
            assertTrue(vm.revertToState(snap));
        }
    }

    function test_T02_LastSecond() public {
        _open();
        _time(D - 1);
        _both();
        _time(D + 1);
        _exit();
        vm.startPrank(a);
        d.claim(0, a);
        d.claim(1, a);
        vm.stopPrank();
        assertEq(rw.balanceOf(a), R + R / 2);
    }

    function test_T02_PartialExit() public {
        _open();
        _fail(a, DLI.InvalidAmount.selector);
        d.stakeFT(0);
        vm.prank(a);
        d.stakeFT(100 ether);
        _time(100);
        vm.prank(a);
        d.stakeFT(100 ether);
        vm.prank(b);
        d.stakeFT(200 ether);
        _time(200);
        assertEq(d.earned(0, a), 1.5 ether);
        assertEq(d.earned(0, b), 0.5 ether);
        _fail(a, DLI.InvalidAmount.selector);
        d.withdrawFT(0, c);
        _fail(a, DLI.InsufficientStake.selector);
        d.withdrawFT(200 ether + 1, c);
        vm.prank(a);
        d.withdrawFT(100 ether, c);
        _time(500);
        assertEq(lp.balanceOf(c), 100 ether);
        assertEq(d.ftBalanceOf(a), 100 ether);
        assertEq(d.ftBalanceOf(b), 200 ether);
        assertEq(d.earned(0, a), 2.5 ether);
        assertEq(d.earned(0, b), 2.5 ether);
    }

    function test_T03_Eligibility() public {
        _open();
        _fail(a, DLI.InvalidPosition.selector);
        d.stakeNFT(777);
        vm.prank(a);
        m.approve(b, 1);
        _fail(b, DLI.InvalidPosition.selector);
        d.stakeNFT(1);
        vm.prank(a);
        vm.expectRevert(abi.encodeWithSignature("ERC721InsufficientApproval(address,uint256)", address(d), 1));
        d.stakeNFT(1);
        vm.prank(a);
        m.approve(address(d), 1);
        bytes memory q = abi.encodeCall(m.positions, (1));
        uint256[12] memory w = m.positions(1);
        for (uint256 i; i < 12; i++) {
            if (i == 8 || i == 9) continue;
            uint256 old = w[i];
            w[i] = i < 2 || i > 9 ? type(uint256).max : 0;
            vm.mockCall(address(m), q, abi.encode(w));
            _fail(a, DLI.InvalidPosition.selector);
            d.stakeNFT(1);
            w[i] = old;
        }
        vm.mockCall(address(m), q, hex"00");
        _fail(a, DLI.InvalidPosition.selector);
        d.stakeNFT(1);
        vm.clearMockedCalls();
        vm.mockCallRevert(address(m), abi.encodeWithSignature("ownerOf(uint256)", 1), hex"01");
        _fail(a, DLI.InvalidPosition.selector);
        d.stakeNFT(1);
        vm.clearMockedCalls();
        m.fail(true, false);
        _fail(a, DLI.ReceiptMismatch.selector);
        d.stakeNFT(1);
        m.fail(false, false);
        vm.prank(a);
        d.stakeNFT(1);
        _fail(b, DLI.AlreadyStaked.selector);
        d.stakeNFT(1);
        _fail(b, DLI.NotStakeOwner.selector);
        d.withdrawNFT(1, c);
        vm.prank(b);
        vm.expectRevert(abi.encodeWithSignature("ERC721InvalidReceiver(address)", address(d)));
        m.safeTransferFrom(b, address(d), 2);
        vm.prank(b);
        m.transferFrom(b, address(d), 2);
        _time(100);
        assertEq(d.earned(1, b), 0);
        assertEq(d.weightOf(1, b), 0);
    }

    function test_T03_SnapshotAndRefresh() public {
        _open();
        vm.prank(a);
        d.stakeNFT(1);
        m.change(1, 160, 240);
        _time(100);
        assertEq(m.liquidity(1), 160);
        m.fail(false, true);
        assertEq(d.earned(1, a), R * 50);
        (address user, uint128 value) = d.nftStake(1);
        assertEq(user, a);
        assertEq(value, 100);
        vm.expectRevert();
        m.positions(1);
        m.fail(false, false);
        vm.prank(a);
        d.withdrawNFT(1, c);
        assertEq(d.weightOf(1, a), 0);
        assertEq(d.earned(1, a), R * 50);
        vm.startPrank(c);
        m.approve(address(d), 1);
        d.stakeNFT(1);
        vm.stopPrank();
        assertEq(d.weightOf(1, c), 160);
        assertEq(d.earned(1, c), 0);
    }

    function test_T03_Receiver() public {
        _open();
        _both();
        _time(100);
        Wallet wallet = new Wallet();
        bytes32 old = _digest();
        vm.prank(a);
        vm.expectRevert(abi.encodeWithSignature("ERC721InvalidReceiver(address)", address(lp)));
        d.withdrawNFT(1, address(lp));
        for (uint256 i; i < 2; i++) {
            wallet.route(i == 0 ? address(1) : address(d));
            _fail(a, DLI.ReceiptMismatch.selector);
            d.withdrawNFT(1, address(wallet));
            assertEq(_digest(), old);
        }
        wallet.route(c);
        vm.expectEmit(true, true, true, true, address(d));
        emit DLI.NFTWithdrawn(a, 1, address(wallet), 100);
        vm.prank(a);
        d.withdrawNFT(1, address(wallet));
        assertEq(m.ownerOf(1), c);
        assertEq(_pool(1).activeWeight, 0);
        assertEq(d.earned(1, c), 0);
    }

    function test_T03_ConcurrentPositions() public {
        _issue(a, 5, 300);
        m.change(2, 400, 0);
        _open();
        _both();
        vm.prank(a);
        d.stakeNFT(5);
        vm.prank(b);
        d.stakeNFT(2);
        _time(800);
        vm.prank(a);
        d.withdrawNFT(1, c);
        assertEq(d.earned(1, a), 2 ether);
        assertEq(d.earned(1, c), 0);
        _time(1500);
        assertEq(d.earned(1, a), 3.5 ether);
        assertEq(d.earned(1, b), 4 ether);
        bytes32 h = keccak256(abi.encode(_pool(0)));
        vm.prank(a);
        d.claim(1, c);
        assertEq(keccak256(abi.encode(_pool(0))), h);
        assertEq(d.earned(0, a), 15 ether);
        assertEq(d.ftBalanceOf(a), 100);
        assertEq(rw.balanceOf(c), 3.5 ether);
    }
}

interface INpm {
    struct Mint {
        address token0;
        address token1;
        uint24 fee;
        int24 lower;
        int24 upper;
        uint256 amount0;
        uint256 amount1;
        uint256 min0;
        uint256 min1;
        address to;
        uint256 deadline;
    }

    struct Add {
        uint256 id;
        uint256 amount0;
        uint256 amount1;
        uint256 min0;
        uint256 min1;
        uint256 deadline;
    }

    struct Collect {
        uint256 id;
        address to;
        uint128 max0;
        uint128 max1;
    }
    function mint(Mint calldata params) external payable returns (uint256, uint128, uint256, uint256);
    function increaseLiquidity(Add calldata params) external payable returns (uint128, uint256, uint256);
    function collect(Collect calldata params) external payable returns (uint256, uint256);
    function approve(address spender, uint256 tokenId) external;
    function ownerOf(uint256 id) external view returns (address);
    function positions(uint256 id) external view returns (uint256[12] memory);
}

interface IV3 {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function swap(address recipient, bool zeroForOne, int256 input, uint160 limit, bytes calldata data)
        external
        returns (int256, int256);
    function tickSpacing() external view returns (int24);
}

contract MainnetTest is Test {
    address constant U = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant W = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant MARKET = 0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8;
    address constant FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    INpm constant npm = INpm(0xC36442b4a4522E871399CD717aBDD847Ab11FE88);

    function uniswapV3SwapCallback(int256 u, int256 w, bytes calldata) external {
        require(msg.sender == MARKET);
        if (u > 0) require(IERC20(U).transfer(MARKET, uint256(u)));
        if (w > 0) require(IERC20(W).transfer(MARKET, uint256(w)));
    }

    function test_F01_Mainnet() public {
        string memory url = vm.envOr("MAINNET_RPC_URL", string(""));
        vm.skip(bytes(url).length == 0);
        uint256 local = block.chainid;
        vm.createSelectFork(url, 24000000);
        assertEq(block.chainid, 1);
        emit log_named_uint("Source chain", block.chainid);
        emit log_named_uint("Local chain", local);
        assertEq(IV3(MARKET).tickSpacing(), 60);
        (bool ok, bytes memory data) =
            FACTORY.staticcall(abi.encodeWithSignature("getPool(address,address,uint24)", U, W, uint24(3000)));
        require(ok);
        assertEq(abi.decode(data, (address)), MARKET);
        (, int24 tick,,,,,) = IV3(MARKET).slot0();
        int24 center = tick / 60 * 60;
        Token lp = new Token(address(this));
        Token rw = new Token(address(this));
        DLI d = new DLI(
            address(this),
            address(123),
            address(lp),
            address(rw),
            address(npm),
            FACTORY,
            U,
            W,
            3000,
            center - 1200,
            center + 1200
        );
        rw.approve(address(d), 38880 ether);
        d.startCampaign(25920 ether, 12960 ether);
        vm.warp(d.campaignStart());
        deal(U, address(this), 1_000_000e6);
        deal(W, address(this), 500 ether);
        IERC20(U).approve(address(npm), type(uint256).max);
        IERC20(W).approve(address(npm), type(uint256).max);
        (uint256 id, uint128 stake,,) = npm.mint(
            INpm.Mint(
                U, W, 3000, center - 1200, center + 1200, 100000e6, 40 ether, 1, 1, address(this), block.timestamp
            )
        );
        npm.approve(address(d), id);
        d.stakeNFT(id);
        assertEq(npm.ownerOf(id), address(d));
        IV3(MARKET).swap(address(this), true, 10000e6, 4295128740, "");
        IV3(MARKET).swap(address(this), false, 3 ether, 1461446703485210103287273052203988822378723970341, "");
        (uint128 extra,,) = npm.increaseLiquidity(INpm.Add(id, 10000e6, 4 ether, 1, 1, block.timestamp));
        assertGt(extra, 0);
        assertEq(d.weightOf(1, address(this)), stake);
        address c = makeAddr("receiver");
        d.withdrawNFT(id, c);
        assertEq(npm.ownerOf(id), c);
        assertEq(npm.positions(id)[7], uint256(stake) + extra);
        uint256 beforeU = IERC20(U).balanceOf(c);
        uint256 beforeW = IERC20(W).balanceOf(c);
        vm.prank(c);
        (uint256 u, uint256 w) = npm.collect(INpm.Collect(id, c, type(uint128).max, type(uint128).max));
        assertGt(u, 0);
        assertGt(w, 0);
        assertEq(IERC20(U).balanceOf(c) - beforeU, u);
        assertEq(IERC20(W).balanceOf(c) - beforeW, w);
    }
}

contract SettlementTest is Fixture {
    function test_T04_AssetIndependence() public {
        _open();
        _both();
        _time(100);
        rw.fault(Token.Mode.Blocked);
        _fail(a, Token.Blocked.selector);
        d.claim(0, c);
        assertEq(d.earned(0, a), 1 ether);
        uint256 snap = vm.snapshotState();
        lp.fault(Token.Mode.NoRead);
        vm.prank(a);
        d.withdrawNFT(1, c);
        assertTrue(vm.revertToState(snap));
        m.fail(false, true);
        vm.prank(a);
        d.withdrawFT(100, c);
        m.fail(false, false);
        vm.prank(a);
        d.withdrawNFT(1, c);
        lp.fault(Token.Mode.NoRead);
        m.fail(false, true);
        rw.fault(Token.Mode.Normal);
        vm.prank(a);
        d.claim(0, c);
        vm.prank(a);
        d.claim(1, c);
        assertEq(rw.balanceOf(c), 1.5 ether);
        _fail(a, DLI.NoReward.selector);
        d.claim(0, c);
    }

    function test_T04_RevokeAndRetry() public {
        _open();
        vm.prank(a);
        lp.approve(address(d), 100);
        vm.prank(guardian);
        d.pause();
        _fail(a, DLI.StakingPaused.selector);
        d.stakeFT(100);
        _fail(a, DLI.StakingPaused.selector);
        d.stakeNFT(1);
        assertEq(lp.allowance(a, address(d)), 100);
        assertEq(m.getApproved(1), address(d));
        vm.prank(admin);
        d.unpause();
        vm.startPrank(a);
        lp.approve(address(d), 0);
        m.approve(address(0), 1);
        vm.expectRevert(
            abi.encodeWithSignature("ERC20InsufficientAllowance(address,uint256,uint256)", address(d), 0, 100)
        );
        d.stakeFT(100);
        vm.expectRevert(abi.encodeWithSignature("ERC721InsufficientApproval(address,uint256)", address(d), 1));
        d.stakeNFT(1);
        lp.approve(address(d), 100);
        m.approve(address(d), 1);
        vm.stopPrank();
        _both();
        vm.startPrank(c);
        lp.approve(address(d), 1);
        vm.expectRevert(abi.encodeWithSignature("ERC20InsufficientBalance(address,uint256,uint256)", c, 0, 1));
        d.stakeFT(1);
        vm.stopPrank();
    }

    function _movement(uint256 step) internal {
        if (step == 0) d.startCampaign(F, N);
        if (step == 1) d.stakeFT(100);
        if (step == 2) d.withdrawFT(100, a);
        if (step == 3) d.claim(0, a);
        if (step == 4) d.recoverUnallocated(1);
    }

    function test_T04_TransferMatrix() public {
        vm.startPrank(admin);
        lp.transfer(address(d), 5);
        rw.transfer(address(d), 5);
        rw.transfer(a, 5);
        vm.stopPrank();
        for (uint256 step; step < 5; step++) {
            uint256 base = vm.snapshotState();
            if (step > 0) _open();
            if (step >= 2 && step < 4) {
                _both();
                _time(10);
            }
            if (step == 4) _time(D);
            Token t = step == 1 || step == 2 ? lp : rw;
            address actor = step == 0 || step == 4 ? admin : a;
            for (uint256 j = 1; j <= uint256(Token.Mode.Reverse); j++) {
                uint256 snap = vm.snapshotState();
                bytes32 old = _digest();
                t.fault(Token.Mode(j));
                vm.prank(actor);
                if (j == 1) {
                    vm.expectRevert(Token.Blocked.selector);
                } else if (j == 2) {
                    vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(t)));
                } else if (j != 3) {
                    vm.expectRevert(DLI.ReceiptMismatch.selector);
                }
                _movement(step);
                t.fault(Token.Mode.Normal);
                if (j != 3) {
                    assertEq(_digest(), old);
                    vm.prank(actor);
                    _movement(step);
                }
                assertNotEq(_digest(), old);
                assertTrue(vm.revertToState(snap));
            }
            assertTrue(vm.revertToState(base));
        }
    }

    function test_T05_GapAndReentry() public {
        _open();
        _time(100);
        _both();
        _time(110);
        _exit();
        vm.prank(a);
        m.approve(address(d), 1);
        _time(160);
        _both();
        _time(170);
        for (uint8 i; i < 2; i++) {
            uint256 value = 20 * R / (i + 1);
            assertEq(d.earned(i, a), value);
            vm.prank(a);
            d.claim(i, c);
            assertEq(d.earned(i, a), 0);
            assertEq(d.earned(i, c), 0);
            assertEq(_pool(i).totalPaid, value);
            assertEq(d.weightOf(i, a), 100);
            _fail(a, DLI.NoReward.selector);
            d.claim(i, a);
        }
        assertEq(rw.balanceOf(c), 30 * R);
    }

    function test_T05_Rounding() public {
        _fund(D, D);
        _time(0);
        m.change(1, 3, 0);
        m.change(2, 1, 0);
        vm.startPrank(a);
        d.stakeFT(3);
        d.stakeNFT(1);
        vm.stopPrank();
        _time(1);
        for (uint256 i; i < 3; i++) {
            uint256 snap = vm.snapshotState();
            if (i == 1) {
                vm.startPrank(b);
                d.stakeFT(1);
                d.stakeNFT(2);
                d.withdrawFT(1, b);
                d.withdrawNFT(2, b);
                vm.stopPrank();
            }
            if (i == 2) {
                bytes32 old = _digest();
                _fail(a, DLI.NoReward.selector);
                d.claim(0, c);
                _fail(a, DLI.NoReward.selector);
                d.claim(1, c);
                assertEq(old, _digest());
            }
            _time(3);
            vm.startPrank(a);
            d.withdrawFT(3, a);
            d.withdrawNFT(1, a);
            vm.stopPrank();
            assertEq(rw.balanceOf(a), 0);
            _time(D);
            for (uint8 j; j < 2; j++) {
                uint256 due = i == 1 ? 2 : 3;
                assertEq(d.earned(j, a), due);
                assertEq(d.earned(j, b), 0);
                vm.prank(admin);
                d.recoverUnallocated(j);
                assertEq(_pool(j).recovered, D - due);
            }
            assertTrue(vm.revertToState(snap));
        }
    }

    function test_T06_RolesAndPause() public {
        _fail(admin, DLI.Unauthorized.selector);
        d.pause();
        _fail(guardian, DLI.Unauthorized.selector);
        d.startCampaign(F, N);
        vm.prank(guardian);
        d.pause();
        _fund(F, N);
        assertTrue(d.paused());
        _fail(guardian, DLI.AlreadyPaused.selector);
        d.pause();
        _fail(guardian, DLI.Unauthorized.selector);
        d.unpause();
        _fail(a, DLI.NotStarted.selector);
        d.stakeFT(1);
        _fail(a, DLI.NotStarted.selector);
        d.stakeNFT(1);
        _time(0);
        _fail(a, DLI.StakingPaused.selector);
        d.stakeFT(0);
        _fail(a, DLI.StakingPaused.selector);
        d.stakeNFT(1);
        vm.prank(admin);
        d.unpause();
        _fail(admin, DLI.NotPaused.selector);
        d.unpause();
        _both();
        vm.prank(guardian);
        d.pause();
        _time(10);
        _exit();
        vm.prank(a);
        d.claim(0, c);
        vm.prank(a);
        d.claim(1, c);
        _time(D);
        _fail(a, DLI.CampaignEnded.selector);
        d.stakeFT(0);
        _fail(a, DLI.CampaignEnded.selector);
        d.stakeNFT(1);
        _fail(guardian, DLI.Unauthorized.selector);
        d.recoverUnallocated(1);
        vm.prank(admin);
        d.recoverUnallocated(1);
        vm.prank(admin);
        d.unpause();
        _fail(a, DLI.CampaignEnded.selector);
        d.stakeFT(1);
    }

    function test_T06_Participants() public {
        _open();
        Wallet wallet = new Wallet();
        vm.prank(a);
        lp.transfer(address(wallet), 100);
        _issue(address(wallet), 8, 100);
        vm.prank(address(wallet));
        lp.approve(address(d), 100);
        for (uint256 i; i < 3; i++) {
            address u = [admin, guardian, address(wallet)][i];
            vm.startPrank(u);
            d.stakeFT(100);
            d.stakeNFT(i < 2 ? i + 3 : 8);
            vm.stopPrank();
        }
        _time(30);
        for (uint256 i; i < 2; i++) {
            address to = i == 0 ? address(0) : address(d);
            _fail(a, DLI.InvalidReceiver.selector);
            d.withdrawFT(0, to);
            _fail(a, DLI.InvalidReceiver.selector);
            d.withdrawNFT(3, to);
            _fail(a, DLI.InvalidReceiver.selector);
            d.claim(1, to);
        }
        vm.startPrank(address(wallet));
        d.withdrawFT(100, address(wallet));
        d.withdrawNFT(8, address(wallet));
        d.claim(0, address(wallet));
        vm.stopPrank();
        assertEq(rw.balanceOf(address(wallet)), 10 * R);
    }

    function test_T06_Caps() public {
        _open();
        m.change(1, uint128(CAP - 1), 0);
        m.change(2, 1, 0);
        m.change(3, 1, 0);
        m.change(4, type(uint128).max, 0);
        vm.startPrank(a);
        d.stakeFT(CAP - 1);
        d.stakeNFT(1);
        vm.stopPrank();
        vm.startPrank(b);
        d.stakeFT(1);
        d.stakeNFT(2);
        vm.stopPrank();
        for (uint256 i; i < 2; i++) {
            _fail(a, DLI.WeightCapExceeded.selector);
            d.stakeFT(i == 0 ? 1 : type(uint256).max);
            _fail(i == 0 ? admin : guardian, DLI.WeightCapExceeded.selector);
            d.stakeNFT(i + 3);
        }
        vm.startPrank(b);
        d.withdrawFT(1, b);
        d.withdrawNFT(2, b);
        vm.stopPrank();
        vm.startPrank(admin);
        d.stakeNFT(3);
        d.stakeFT(1);
        vm.stopPrank();
        assertEq(_pool(0).activeWeight, CAP);
        assertEq(_pool(1).activeWeight, CAP);
    }

    function test_T06_SharedGuard() public {
        rw.hook(d, false);
        lp.hook(d, false);
        m.hook(d, false);
        Wallet w = new Wallet();
        w.hook(d, false);
        _open();
        _both();
        _time(1);
        vm.prank(a);
        d.claim(0, a);
        vm.prank(a);
        d.withdrawFT(100, c);
        vm.prank(a);
        d.withdrawNFT(1, address(w));
        _time(D);
        vm.prank(admin);
        d.recoverUnallocated(1);
        assertEq(rw.checks(), 27);
        assertEq(lp.checks(), 18);
        assertEq(m.checks(), 18);
        assertEq(w.checks(), 9);
    }

    function test_T06_PropagatedGuard() public {
        for (uint256 i; i < 7; i++) {
            uint256 snap = vm.snapshotState();
            if (i > 0) _open();
            if (i == 6) _time(D);
            if (i > 2 && i < 6) {
                _both();
                _time(1);
            }
            GuardProbe t = i == 1 || i == 3
                ? GuardProbe(address(lp))
                : i == 2 || i == 4 ? GuardProbe(address(m)) : GuardProbe(address(rw));
            t.hook(d, true);
            bytes32 old = _digest();
            _fail(i == 0 || i == 6 ? admin : a, ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
            if (i == 0) d.startCampaign(F, N);
            if (i == 1) d.stakeFT(100);
            if (i == 2) d.stakeNFT(1);
            if (i == 3) d.withdrawFT(100, a);
            if (i == 4) d.withdrawNFT(1, a);
            if (i == 5) d.claim(0, a);
            if (i == 6) d.recoverUnallocated(1);
            assertEq(_digest(), old);
            assertTrue(vm.revertToState(snap));
        }
    }

    function test_T07_Recovery() public {
        vm.startPrank(admin);
        lp.transfer(address(d), 12);
        rw.transfer(address(d), 17);
        vm.stopPrank();
        assertEq(d.ftBalanceOf(admin), 0);
        assertEq(d.campaignStart(), 0);
        _fail(a, DLI.Unauthorized.selector);
        d.recoverUnallocated(2);
        _fail(admin, DLI.NotFunded.selector);
        d.recoverUnallocated(0);
        _open();
        _time(100);
        vm.prank(a);
        d.stakeFT(100);
        _time(D - 1);
        _fail(admin, DLI.CampaignNotEnded.selector);
        d.recoverUnallocated(0);
        _time(D);
        _fail(admin, DLI.ActivePositions.selector);
        d.recoverUnallocated(0);
        vm.prank(admin);
        d.recoverUnallocated(1);
        vm.prank(a);
        d.withdrawFT(100, a);
        vm.prank(admin);
        d.recoverUnallocated(0);
        assertEq(_pool(0).recovered, 1 ether);
        _fail(admin, DLI.NoSurplus.selector);
        d.recoverUnallocated(0);
        assertEq(d.earned(0, a), F - 1 ether);
        vm.prank(a);
        d.claim(0, a);
        _fail(admin, DLI.NoSurplus.selector);
        d.recoverUnallocated(0);
        assertEq(rw.balanceOf(address(d)), 17);
        assertEq(lp.balanceOf(address(d)), 12);
    }

    function test_T07_FullAndEmpty() public {
        _open();
        uint256 snap = vm.snapshotState();
        _both();
        _time(D);
        _exit();
        for (uint8 i; i < 2; i++) {
            _fail(admin, DLI.NoSurplus.selector);
            d.recoverUnallocated(i);
        }
        assertTrue(vm.revertToState(snap));
        vm.prank(guardian);
        d.pause();
        _time(D);
        vm.startPrank(admin);
        d.recoverUnallocated(0);
        d.recoverUnallocated(1);
        vm.stopPrank();
        assertEq(rw.balanceOf(address(d)), 0);
    }

    function test_T08_InvalidPools() public {
        for (uint256 i; i < 2; i++) {
            uint8 id = i == 0 ? 2 : 255;
            vm.expectRevert(DLI.InvalidPool.selector);
            d.poolState(id);
            vm.expectRevert(DLI.InvalidPool.selector);
            d.weightOf(id, a);
            vm.expectRevert(DLI.InvalidPool.selector);
            d.earned(id, a);
            _fail(a, DLI.InvalidPool.selector);
            d.claim(id, address(0));
            _fail(admin, DLI.InvalidPool.selector);
            d.recoverUnallocated(id);
        }
    }
}

contract AuditTrailTest is Fixture {
    function _log(bytes32 sig, bytes32[] memory topics, bytes memory data) internal {
        Vm.Log[] memory entries = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < entries.length; i++) {
            Vm.Log memory e = entries[i];
            if (e.emitter != address(d)) continue;
            seen++;
            assertEq(e.topics.length, topics.length + 1);
            assertEq(e.topics[0], sig);
            for (uint256 j; j < topics.length; j++) {
                assertEq(e.topics[j + 1], topics[j]);
            }
            assertEq(e.data, data);
        }
        assertEq(seen, 1);
        vm.recordLogs();
    }

    function _addr(address u) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(u)));
    }

    function test_T08_ExactEvents() public {
        bytes32[] memory t = new bytes32[](1);
        t[0] = _addr(admin);
        uint256 expected = block.timestamp + 1 hours;
        vm.recordLogs();
        _fund(F, N);
        assertEq(start, expected);
        assertEq(d.campaignEnd(), expected + D);
        _log(DLI.CampaignStarted.selector, t, abi.encode(F, N, expected, expected + D));
        t[0] = _addr(guardian);
        vm.prank(guardian);
        d.pause();
        _log(DLI.Paused.selector, t, "");
        t[0] = _addr(admin);
        vm.prank(admin);
        d.unpause();
        _log(DLI.Unpaused.selector, t, "");
        _time(0);
        t[0] = _addr(a);
        vm.prank(a);
        d.stakeFT(100);
        _log(DLI.FTStaked.selector, t, abi.encode(100));
        t = new bytes32[](2);
        t[0] = _addr(a);
        t[1] = bytes32(uint256(1));
        vm.prank(a);
        d.stakeNFT(1);
        _log(DLI.NFTStaked.selector, t, abi.encode(100));
        _time(2);
        t[1] = _addr(c);
        vm.prank(a);
        d.withdrawFT(100, c);
        _log(DLI.FTWithdrawn.selector, t, abi.encode(100));
        t = new bytes32[](3);
        t[0] = _addr(a);
        t[1] = bytes32(uint256(1));
        t[2] = _addr(c);
        vm.prank(a);
        d.withdrawNFT(1, c);
        _log(DLI.NFTWithdrawn.selector, t, abi.encode(100));
        vm.prank(a);
        d.claim(1, c);
        _log(DLI.RewardClaimed.selector, t, abi.encode(R));
        _time(D);
        t = new bytes32[](2);
        t[1] = _addr(admin);
        vm.prank(admin);
        d.recoverUnallocated(0);
        _log(DLI.UnallocatedRecovered.selector, t, abi.encode(F - 2 * R));
    }

    function test_T08_LPTrace() public {
        _open();
        uint256 amount = 100 ether;
        vm.prank(a);
        d.stakeFT(amount);
        _time(1000);
        vm.prank(b);
        d.stakeFT(amount);
        assertEq(d.earned(0, a), 10 ether);
        assertEq(d.earned(0, b), 0);
        _time(2000);
        vm.prank(a);
        d.withdrawFT(amount, c);
        assertEq(_pool(0).totalPending, 15 ether);
        assertEq(d.earned(0, b), 5 ether);
        _time(3000);
        vm.prank(b);
        d.withdrawFT(amount, b);
        assertEq(_pool(0).totalPending, 30 ether);
        _time(D);
        vm.startPrank(admin);
        d.recoverUnallocated(0);
        d.recoverUnallocated(1);
        vm.stopPrank();
        assertEq(_pool(0).recovered, 25890 ether);
        assertEq(_pool(1).recovered, N);
        _time(D + 1);
        vm.prank(a);
        d.claim(0, c);
        assertEq(rw.balanceOf(c), 15 ether);
        assertEq(rw.balanceOf(address(d)), 15 ether);
        assertEq(d.earned(0, b), 15 ether);
        _fail(admin, DLI.NoSurplus.selector);
        d.recoverUnallocated(0);
    }

    function testFuzz_T05_Staggered(uint96 first, uint96 second, uint32 t) public {
        uint256 u = bound(first, 1, 1e23);
        uint256 v = bound(second, 1, 1e23);
        uint256 elapsed = bound(t, 1, D - 1);
        _open();
        vm.prank(a);
        d.stakeFT(u);
        _time(elapsed);
        vm.prank(b);
        d.stakeFT(v);
        _time(D);
        uint256 beforeJoin = R * elapsed;
        uint256 shared = F - beforeJoin;
        uint256 pa = d.earned(0, a);
        uint256 pb = d.earned(0, b);
        assertApproxEqAbs(pa, beforeJoin + shared * u / (u + v), 2);
        assertApproxEqAbs(pb, shared * v / (u + v), 1);
        assertLe(pa + pb, F);
        assertLe(F - pa - pb, 4);
    }
}

// A deliberately small model: two users, one NFT per wallet and independent receiver balances.
contract LedgerInvariantTest is Fixture {
    struct User {
        uint256 weight;
        uint256 checkpoint;
        uint256 pending;
        uint256 paid;
    }

    struct Book {
        uint256 index;
        uint256 last;
        uint256 paid;
        uint256 emitted;
        uint256 steps;
        uint256 recovered;
    }
    mapping(uint8 => mapping(address => User)) internal user;
    Book[2] internal book;
    mapping(address => uint256) internal credits;
    mapping(address => uint256) internal walletLP;
    uint256 lpGift;
    uint256 rewardGift;

    function setUp() public override {
        super.setUp();
        _open();
        m.change(2, 37, 0);
        walletLP[a] = 2 * CAP;
        walletLP[b] = 2 * CAP;
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = this.step.selector;
        targetContract(address(this));
        targetSelector(FuzzSelector(address(this), selectors));
    }

    function _total(uint8 i) internal view returns (uint256) {
        return user[i][a].weight + user[i][b].weight;
    }

    function _live(uint8 i) internal view returns (uint256 index, uint256 emitted, uint256 nowOffset) {
        Book memory p = book[i];
        nowOffset = block.timestamp - start;
        if (nowOffset > D) nowOffset = D;
        index = p.index;
        emitted = p.emitted;
        uint256 sum = _total(i);
        if (sum != 0) {
            uint256 delta = (nowOffset - p.last) * (i == 0 ? R : R / 2);
            index += delta * 1e36 / sum;
            emitted += delta;
        }
    }

    function step(uint8 seed, uint8 action, uint32 delay, uint16 size) public {
        uint8 i = seed % 2;
        address who = seed % 4 < 2 ? a : b;
        address to = seed % 8 < 4 ? who : c;
        vm.warp(block.timestamp + uint256(delay) % 100001);
        uint256 n = uint256(size) + 1;
        uint256 id = who == a ? 1 : 2;
        User storage u = user[i][who];
        Book storage p = book[i];
        if (action % 7 == 0) {
            vm.startPrank(admin);
            lp.transfer(address(d), n);
            rw.transfer(address(d), n);
            vm.stopPrank();
            lpGift += n;
            rewardGift += n;
            return;
        }
        (uint256 idx, uint256 emitted, uint256 dt) = _live(i);
        uint256 due = u.pending + u.weight * (idx - u.checkpoint) / 1e36;
        bool claimNow = action % 3 == 0 && due != 0;
        if (!claimNow && u.weight == 0 && dt == D) {
            if (_total(i) == 0 && p.recovered == 0) {
                uint256 spare = (i == 0 ? F : N) - p.paid - user[i][a].pending - user[i][b].pending;
                if (spare != 0) {
                    vm.prank(admin);
                    d.recoverUnallocated(i);
                    p.recovered = spare;
                }
            }
            return;
        }
        p.last = dt;
        p.index = idx;
        p.emitted = emitted;
        p.steps++;
        u.checkpoint = idx;
        u.pending = due;
        if (claimNow) {
            vm.prank(who);
            d.claim(i, to);
            u.pending = 0;
            u.paid += due;
            p.paid += due;
            credits[to] += due;
        } else if (i == 1) {
            if (u.weight == 0) {
                vm.startPrank(who);
                m.approve(address(d), id);
                d.stakeNFT(id);
                vm.stopPrank();
                u.weight = who == a ? 100 : 37;
            } else {
                vm.prank(who);
                d.withdrawNFT(id, who);
                u.weight = 0;
            }
        } else if (u.weight == 0 || (action % 3 == 1 && dt < D)) {
            vm.prank(who);
            d.stakeFT(n);
            u.weight += n;
            walletLP[who] -= n;
        } else {
            uint256 out = dt == D || n > u.weight ? u.weight : n;
            vm.prank(who);
            d.withdrawFT(out, to);
            u.weight -= out;
            walletLP[to] += out;
        }
    }

    function invariant_T08_IndependentBalances() public view {
        uint256 reserve = F + N + rewardGift;
        for (uint8 i; i < 2; i++) {
            Book memory p = book[i];
            DLI.Pool memory actual = _pool(i);
            (uint256 idx, uint256 emissions,) = _live(i);
            uint256 pending;
            uint256 total;
            uint256 paid;
            for (uint256 j; j < 2; j++) {
                address who = j == 0 ? a : b;
                User memory u = user[i][who];
                (, DLI.Account memory acc) = d.books(i, who);
                assertEq(acc.weight, u.weight);
                assertEq(acc.pending, u.pending);
                assertEq(acc.checkpoint, u.checkpoint);
                uint256 due = u.pending + u.weight * (idx - u.checkpoint) / 1e36;
                assertEq(d.earned(i, who), due);
                total += due;
                pending += u.pending;
                paid += u.paid;
                if (i == 1) {
                    (address staker, uint128 w) = d.nftStake(j + 1);
                    assertEq(w, u.weight);
                    assertEq(staker, w == 0 ? address(0) : who);
                    assertEq(m.ownerOf(j + 1), w == 0 ? who : address(d));
                }
            }
            assertEq(actual.activeWeight, _total(i));
            assertEq(actual.totalPending, pending);
            assertEq(actual.index, p.index);
            assertEq(actual.lastUpdate, start + p.last);
            assertEq(actual.totalPaid, paid);
            assertEq(actual.recovered, p.recovered);
            assertLe(paid + total + p.recovered, actual.funded);
            assertLe(paid + total, emissions);
            assertLe(emissions - paid - total, 2 * p.steps + 3);
            reserve -= paid + p.recovered;
        }
        assertEq(lp.balanceOf(address(d)), lpGift + _total(0));
        assertEq(rw.balanceOf(address(d)), reserve);
        for (uint256 k; k < 3; k++) {
            address who = [a, b, c][k];
            assertEq(rw.balanceOf(who), credits[who]);
            assertEq(lp.balanceOf(who), walletLP[who]);
        }
    }
}

contract ActivityTest is Fixture {
    struct Stats {
        uint256 weight;
        uint256 last;
        uint256 secondsActive;
        uint256 participants;
        mapping(address => bool) seen;
    }
    Stats internal stats;

    function _replay(uint256 dt) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        stats.secondsActive += stats.weight == 0 ? 0 : dt - stats.last;
        stats.last = dt;
        for (uint256 k; k < logs.length; k++) {
            Vm.Log memory e = logs[k];
            if (e.emitter != address(d)) continue;
            if (e.topics[0] == DLI.FTStaked.selector) {
                address who = address(uint160(uint256(e.topics[1])));
                if (!stats.seen[who]) {
                    stats.seen[who] = true;
                    stats.participants++;
                }
                stats.weight += abi.decode(e.data, (uint256));
            } else if (e.topics[0] == DLI.FTWithdrawn.selector) {
                stats.weight -= abi.decode(e.data, (uint256));
            }
        }
        assertEq(stats.weight, _pool(0).activeWeight);
    }

    function test_T08_ActivityReplay() public {
        _open();
        vm.recordLogs();
        vm.prank(a);
        d.stakeFT(100 ether);
        _replay(0);
        _time(1000);
        vm.prank(b);
        d.stakeFT(100 ether);
        _replay(1000);
        _time(2000);
        vm.prank(a);
        d.withdrawFT(100 ether, c);
        _replay(2000);
        _time(3000);
        vm.prank(b);
        d.withdrawFT(100 ether, c);
        _replay(3000);
        _time(D);
        _replay(D);
        assertEq(stats.secondsActive, 3000);
        assertEq(stats.participants, 2);
        assertFalse(stats.seen[c]);
    }

    function test_T08_SameSecondAndReadOnlyTail() public {
        _open();
        vm.recordLogs();
        vm.prank(a);
        d.stakeFT(3);
        _replay(0);
        _time(1);
        vm.startPrank(b);
        d.stakeFT(1);
        d.withdrawFT(1, b);
        vm.stopPrank();
        vm.prank(a);
        d.stakeFT(1);
        _replay(1);
        _time(3);
        _replay(3);
        assertEq(stats.participants, 2);
        assertEq(stats.secondsActive, 3);
    }

    function test_T01_MalformedFactoryAndRoleSelf() public {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(DLI.InvalidConfiguration.selector);
        new Harness(predicted, guardian, address(lp), address(rw), address(m), x, y);
        predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(DLI.InvalidConfiguration.selector);
        new Harness(admin, predicted, address(lp), address(rw), address(m), x, y);
        vm.mockCall(address(m), abi.encodeCall(m.getPool, (x, y, 3000)), abi.encode(type(uint256).max));
        vm.expectRevert(DLI.InvalidConfiguration.selector);
        new Harness(admin, guardian, address(lp), address(rw), address(m), x, y);
    }
}
