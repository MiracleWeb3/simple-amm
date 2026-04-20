# SimpleAMM

A minimal, well-tested constant-product AMM pair — Uniswap V2 lite.
Holds two ERC-20s, mints LP shares, charges a 0.3% swap fee, and
enforces the `x * y >= k` invariant on every trade.

This repo is a study of the *invariants*, not a drop-in replacement for
Uniswap V2. It keeps only the pair contract; factory, flash-swaps,
TWAP price oracles, and fee-on-transfer handling are intentionally
out of scope so reviewers can focus on the swap math and safety checks.

## What's actually interesting in `src/Pair.sol`

### 1. First-mint minimum-liquidity lock

```solidity
if (supply == 0) {
    liquidity = Math.sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY;
    _mint(address(0), MINIMUM_LIQUIDITY);
}
```

The very first LP permanently burns `10**3` shares to `address(0)`.
Without this, a holder of exactly 1 share could donate tokens directly
to the contract, inflate the share-to-asset ratio, and then steal the
next depositor's funds via rounding — the same donation / inflation
class of attack documented and tested in the
[staking-vault](https://github.com/MiracleWeb3/staking-vault) repo.
Locking `MINIMUM_LIQUIDITY` makes that attack uneconomical: the
attacker would need to donate *at least* 1000× the victim's deposit
before the inflated share is worth their trouble.

### 2. The k-invariant check is done *after* the output transfer

```solidity
if (amount0Out > 0) token0.safeTransfer(to, amount0Out);
if (amount1Out > 0) token1.safeTransfer(to, amount1Out);

uint256 bal0 = token0.balanceOf(address(this));
uint256 bal1 = token1.balanceOf(address(this));
// ...
if (bal0Adj * bal1Adj < uint256(r0) * uint256(r1) * 1_000_000) revert ...
```

The contract sends output first, then reads balances, then validates
the invariant. This is the Uniswap V2 pattern that enables flash
swaps: a borrower can receive the output tokens, do something with
them in a fallback call, and only the end state has to satisfy the
invariant. (We don't implement the fallback callback here — but the
order of operations leaves the door open.)

The adjusted-balance trick (`bal * 1000 - amountIn * 3`) subtracts
the 0.3% fee from the *input* side when checking the invariant, which
is what enforces the fee.

### 3. `nonReentrant` on mint / burn / swap

Cheap defense against a malicious ERC-20 callback (e.g., an ERC-777
that calls back into `swap` from its own `transfer` hook). Same
pattern as in the staking vault — the moment you trust an
arbitrary ERC-20, you need this guard.

### 4. Reserves cached in `uint112` slots

Reserves fit in `uint112` each, so `reserve0 + reserve1 + blockTimestampLast`
used to pack into one 256-bit slot (V2's famous optimization). We
don't use the timestamp slot here, but keeping the 112-bit width
documents that the design is compatible and flags the ceiling
(`BalanceOverflow`) if someone tries to deposit more.

## Stack

- Solidity `^0.8.24`
- OpenZeppelin 5.x — `ERC20`, `SafeERC20`, `ReentrancyGuard`, `Math.sqrt`
- Foundry

## Install

```bash
curl -L https://foundry.paradigm.xyz | bash
foundryup
git submodule update --init --recursive
```

## Test

```bash
forge test -vv
```

Expected: `9 passed; 0 failed`.

The test suite drives:

- first-mint MIN_LIQUIDITY lock
- pro-rata second mint
- unbalanced deposit takes the `min` of the two ratios
- burn returns proportional amounts (and can never drain the lock)
- happy-path swap using the `(amountIn * 997) / (reserveIn * 1000 + amountIn * 997)` formula
- asking for 1 wei more than the formula allows reverts with `KInvariantViolated`
- zero-output swap reverts
- `to = token0 | token1` reverts
- k strictly grows after a swap (fee accumulates into the pool)

## Deploy

```bash
cp .env.example .env
# fill PRIVATE_KEY, SEPOLIA_RPC_URL, ETHERSCAN_API_KEY, TOKEN0, TOKEN1
source .env

forge script script/Deploy.s.sol --rpc-url sepolia --broadcast --verify
```

The deployed pair is empty; add initial liquidity by transferring
`token0` and `token1` into the pair address, then calling `mint(yourAddress)`.

## Explicitly not in scope

- **Factory / router.** Each deploy is one pair. No swap routing
  across multiple pairs.
- **Flash swaps.** The order of operations supports them, but no
  callback hook is wired in.
- **Fee-on-transfer tokens.** `amount0In / amount1In` is computed from
  `balanceOf` after-the-fact, so a token that silently takes a cut on
  transfer will miscount; the correct handling is a separate design.
- **TWAP oracle.** `blockTimestampLast` and price accumulators are
  omitted.
- **Protocol fee (the mint-to-feeTo path in V2).** All fees stay in
  the pool and grow LP shares.
