// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20}       from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20}      from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20}   from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math}        from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title  Pair - single-pair constant-product AMM (Uniswap V2 lite)
/// @notice Holds two ERC-20s, mints LP shares, charges a 0.3% fee on every
///         swap, and enforces `reserve0 * reserve1 >= k_previous` on every
///         trade (after fee). Shares are themselves an ERC-20 so they can
///         be traded / composed. Not a factory; one contract per pair.
///
///         Design decisions inherited from Uniswap V2:
///           - First LP burns `MINIMUM_LIQUIDITY` shares to address(0) so
///             the LP-share unit can never be completely redeemed. This
///             blocks the "donation attack" where a one-share holder
///             inflates share value to steal the next depositor's funds.
///           - `sync()`/`skim()` are not implemented; the contract reads
///             balances and caches them in `reserve0`/`reserve1` instead.
contract Pair is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MINIMUM_LIQUIDITY = 10 ** 3;
    /// @dev OZ 5.x rejects `_mint(address(0), ...)` with ERC20InvalidReceiver.
    ///      We mint the locked MIN_LIQUIDITY shares to address(1) instead.
    ///      It's a valid receiver (non-zero, not a token precompile) but
    ///      has no private key, so the shares are permanently unredeemable -
    ///      same guarantee as Uniswap V2's `address(0)` burn.
    address internal constant MIN_LIQ_BURN_ADDRESS = address(1);

    IERC20 public immutable token0;
    IERC20 public immutable token1;

    uint112 private reserve0;
    uint112 private reserve1;

    event Mint(address indexed sender, uint256 amount0, uint256 amount1, uint256 liquidity);
    event Burn(address indexed sender, uint256 amount0, uint256 amount1, address indexed to);
    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );
    event Sync(uint112 reserve0, uint112 reserve1);

    error InsufficientLiquidityMinted();
    error InsufficientLiquidityBurned();
    error InsufficientOutputAmount();
    error InsufficientLiquidity();
    error InvalidTo();
    error InsufficientInputAmount();
    error KInvariantViolated();
    error BalanceOverflow();

    constructor(IERC20 token0_, IERC20 token1_) ERC20("SimpleAMM LP", "sAMM-LP") {
        token0 = token0_;
        token1 = token1_;
    }

    function getReserves() public view returns (uint112 r0, uint112 r1) {
        return (reserve0, reserve1);
    }

    function _update(uint256 bal0, uint256 bal1) private {
        if (bal0 > type(uint112).max || bal1 > type(uint112).max) revert BalanceOverflow();
        reserve0 = uint112(bal0);
        reserve1 = uint112(bal1);
        emit Sync(reserve0, reserve1);
    }

    /// @notice Caller has already transferred token0 + token1 into this
    ///         contract; this function mints the LP shares for `to`.
    function mint(address to) external nonReentrant returns (uint256 liquidity) {
        (uint112 r0, uint112 r1) = getReserves();
        uint256 bal0 = token0.balanceOf(address(this));
        uint256 bal1 = token1.balanceOf(address(this));
        uint256 amount0 = bal0 - r0;
        uint256 amount1 = bal1 - r1;

        uint256 supply = totalSupply();
        if (supply == 0) {
            liquidity = Math.sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY;
            _mint(MIN_LIQ_BURN_ADDRESS, MINIMUM_LIQUIDITY);   // locked forever
        } else {
            liquidity = Math.min(
                (amount0 * supply) / r0,
                (amount1 * supply) / r1
            );
        }
        if (liquidity == 0) revert InsufficientLiquidityMinted();
        _mint(to, liquidity);

        _update(bal0, bal1);
        emit Mint(msg.sender, amount0, amount1, liquidity);
    }

    /// @notice Caller has already transferred their LP shares into this
    ///         contract; this function burns them and returns the
    ///         proportional amounts of token0/token1 to `to`.
    function burn(address to) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        uint256 liquidity = balanceOf(address(this));
        uint256 bal0 = token0.balanceOf(address(this));
        uint256 bal1 = token1.balanceOf(address(this));
        uint256 supply = totalSupply();

        amount0 = (liquidity * bal0) / supply;
        amount1 = (liquidity * bal1) / supply;
        if (amount0 == 0 || amount1 == 0) revert InsufficientLiquidityBurned();

        _burn(address(this), liquidity);
        token0.safeTransfer(to, amount0);
        token1.safeTransfer(to, amount1);

        uint256 newBal0 = token0.balanceOf(address(this));
        uint256 newBal1 = token1.balanceOf(address(this));
        _update(newBal0, newBal1);
        emit Burn(msg.sender, amount0, amount1, to);
    }

    /// @notice Constant-product swap with 0.3% fee. Caller has already
    ///         transferred the *input* token in; this function transfers
    ///         the requested output to `to` and verifies the k invariant
    ///         net of the fee on the transferred-in amount.
    function swap(
        uint256 amount0Out,
        uint256 amount1Out,
        address to
    ) external nonReentrant {
        if (amount0Out == 0 && amount1Out == 0) revert InsufficientOutputAmount();
        (uint112 r0, uint112 r1) = getReserves();
        if (amount0Out >= r0 || amount1Out >= r1) revert InsufficientLiquidity();
        if (to == address(token0) || to == address(token1)) revert InvalidTo();

        if (amount0Out > 0) token0.safeTransfer(to, amount0Out);
        if (amount1Out > 0) token1.safeTransfer(to, amount1Out);

        uint256 bal0 = token0.balanceOf(address(this));
        uint256 bal1 = token1.balanceOf(address(this));

        uint256 amount0In = bal0 > (r0 - amount0Out) ? bal0 - (r0 - amount0Out) : 0;
        uint256 amount1In = bal1 > (r1 - amount1Out) ? bal1 - (r1 - amount1Out) : 0;
        if (amount0In == 0 && amount1In == 0) revert InsufficientInputAmount();

        // k-invariant with 0.3% fee: bal*1000 - amountIn*3 keeps the
        // unfeed portion of the input out of the invariant check, so
        // only the fee remains as surplus added to k.
        uint256 bal0Adj = bal0 * 1000 - amount0In * 3;
        uint256 bal1Adj = bal1 * 1000 - amount1In * 3;
        if (bal0Adj * bal1Adj < uint256(r0) * uint256(r1) * 1_000_000) {
            revert KInvariantViolated();
        }

        _update(bal0, bal1);
        emit Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }
}
