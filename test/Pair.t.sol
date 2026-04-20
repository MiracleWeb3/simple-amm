// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test}    from "forge-std/Test.sol";
import {ERC20}   from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20}  from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math}    from "@openzeppelin/contracts/utils/math/Math.sol";
import {Pair}    from "../src/Pair.sol";

contract MockERC20 is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}
    function mint(address to, uint256 amt) external { _mint(to, amt); }
}

contract PairTest is Test {
    Pair       pair;
    MockERC20  t0;
    MockERC20  t1;

    address alice = makeAddr("alice");
    address bob   = makeAddr("bob");

    function setUp() public {
        t0 = new MockERC20("Token0", "T0");
        t1 = new MockERC20("Token1", "T1");
        pair = new Pair(IERC20(address(t0)), IERC20(address(t1)));

        // give every actor 1M of each token
        t0.mint(alice, 1_000_000e18);
        t1.mint(alice, 1_000_000e18);
        t0.mint(bob,   1_000_000e18);
        t1.mint(bob,   1_000_000e18);
    }

    function _addLiquidity(address who, uint256 amt0, uint256 amt1) internal returns (uint256 liq) {
        vm.prank(who);
        t0.transfer(address(pair), amt0);
        vm.prank(who);
        t1.transfer(address(pair), amt1);
        vm.prank(who);
        liq = pair.mint(who);
    }

    // ----------------------------------------------------------------
    // mint
    // ----------------------------------------------------------------

    function test_FirstMint_LocksMinimumLiquidity() public {
        // initial: 1000e18 x 1000e18 => sqrt = 1000e18; minus MIN_LIQUIDITY
        uint256 liq = _addLiquidity(alice, 1_000e18, 1_000e18);

        assertEq(liq, 1_000e18 - 1_000);                  // alice's share
        assertEq(pair.balanceOf(alice), 1_000e18 - 1_000);
        assertEq(pair.balanceOf(address(1)), 1_000);      // permanently locked
        assertEq(pair.totalSupply(), 1_000e18);

        (uint112 r0, uint112 r1) = pair.getReserves();
        assertEq(r0, 1_000e18);
        assertEq(r1, 1_000e18);
    }

    function test_SecondMint_ProRata() public {
        _addLiquidity(alice, 1_000e18, 1_000e18);

        // bob adds half as much of each. Bob's shares track total
        // supply exactly, so he gets 500e18. Alice keeps
        // (1000e18 - MINIMUM_LIQUIDITY) shares, so `aliceLiq / 2` is
        // 500 wei short of bob's 500e18 - that 500 wei is bob's
        // proportional stake in the permanently-locked MIN_LIQUIDITY.
        uint256 bobLiq   = _addLiquidity(bob, 500e18, 500e18);
        uint256 aliceLiq = pair.balanceOf(alice);
        assertEq(bobLiq, 500e18);
        assertApproxEqAbs(bobLiq, aliceLiq / 2, pair.MINIMUM_LIQUIDITY());
    }

    function test_Mint_UnbalancedDepositUsesMin() public {
        _addLiquidity(alice, 1_000e18, 1_000e18);
        // bob deposits 200 t0 + 500 t1 - the pool is 1:1 so only 200 of
        // bob's t1 is "valuable"; the formula takes min of the two
        // ratios, so he gets 200 * supply / 1000 = 200/1000 * 1000e18
        uint256 bobLiq = _addLiquidity(bob, 200e18, 500e18);
        assertApproxEqAbs(bobLiq, 200e18, 1);
    }

    // ----------------------------------------------------------------
    // burn
    // ----------------------------------------------------------------

    function test_Burn_ReturnsProportional() public {
        _addLiquidity(alice, 1_000e18, 1_000e18);
        uint256 aliceLiq = pair.balanceOf(alice);

        vm.prank(alice);
        pair.transfer(address(pair), aliceLiq);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = pair.burn(alice);

        // alice cannot redeem the MIN_LIQUIDITY sliver, so she gets
        // back slightly less than her original deposit
        assertGt(a0, 999e18);
        assertLt(a0, 1_000e18);
        assertApproxEqAbs(a0, a1, 1);
    }

    // ----------------------------------------------------------------
    // swap
    // ----------------------------------------------------------------

    function test_Swap_0for1_RespectsKAfterFee() public {
        // pool starts 1000 x 1000; bob wants to buy t1 with t0
        _addLiquidity(alice, 1_000e18, 1_000e18);

        uint256 amountIn = 10e18;
        // amountOut = (amountIn * 997 * r1) / (r0 * 1000 + amountIn * 997)
        uint256 num   = amountIn * 997 * 1_000e18;
        uint256 den   = 1_000e18 * 1000 + amountIn * 997;
        uint256 amountOut = num / den;

        vm.prank(bob);
        t0.transfer(address(pair), amountIn);
        vm.prank(bob);
        pair.swap(0, amountOut, bob);

        // bob's t1 balance grew by amountOut
        assertEq(t1.balanceOf(bob), 1_000_000e18 + amountOut);
    }

    function test_Swap_Taking_Too_Much_Reverts() public {
        _addLiquidity(alice, 1_000e18, 1_000e18);

        uint256 amountIn  = 10e18;
        uint256 num       = amountIn * 997 * 1_000e18;
        uint256 den       = 1_000e18 * 1000 + amountIn * 997;
        uint256 amountOut = num / den;

        vm.prank(bob);
        t0.transfer(address(pair), amountIn);
        // ask for 1 wei more than the formula allows - violates k
        vm.prank(bob);
        vm.expectRevert(Pair.KInvariantViolated.selector);
        pair.swap(0, amountOut + 1, bob);
    }

    function test_Swap_ZeroOut_Reverts() public {
        _addLiquidity(alice, 1_000e18, 1_000e18);
        vm.prank(bob);
        vm.expectRevert(Pair.InsufficientOutputAmount.selector);
        pair.swap(0, 0, bob);
    }

    function test_Swap_To_Token_Address_Reverts() public {
        _addLiquidity(alice, 1_000e18, 1_000e18);
        vm.prank(bob);
        t0.transfer(address(pair), 1e18);
        vm.prank(bob);
        vm.expectRevert(Pair.InvalidTo.selector);
        pair.swap(0, 1, address(t1));
    }

    function test_Swap_Increases_k_By_Fee() public {
        _addLiquidity(alice, 1_000e18, 1_000e18);
        (uint112 r0Pre, uint112 r1Pre) = pair.getReserves();
        uint256 kPre = uint256(r0Pre) * uint256(r1Pre);

        uint256 amountIn  = 100e18;
        uint256 num       = amountIn * 997 * 1_000e18;
        uint256 den       = 1_000e18 * 1000 + amountIn * 997;
        uint256 amountOut = num / den;

        vm.prank(bob);
        t0.transfer(address(pair), amountIn);
        vm.prank(bob);
        pair.swap(0, amountOut, bob);

        (uint112 r0Post, uint112 r1Post) = pair.getReserves();
        uint256 kPost = uint256(r0Post) * uint256(r1Post);

        // k strictly grows by the fee on the in-leg; the test is that
        // k_post > k_pre, since floor-rounding in amountOut + the 0.3%
        // fee both nudge k upwards.
        assertGt(kPost, kPre);
    }
}
