# DeltaNeutral

**Automated Delta-Hedging Smart Contract**

| | |
|---|---|
| **Platform** | Stacks |
| **Language** | Clarity 2+ |
| **Collateral** | STX (micro-STX) |

---

## Overview

DeltaNeutral is a Clarity smart contract deployed on the Stacks blockchain that automates delta-hedging for STX positions. It allows users to open market-neutral positions by maintaining balanced long and short exposures, and automatically rebalances those positions when price drift causes the net delta to exceed a configurable threshold.

Delta-neutral strategies are used in derivatives and DeFi to eliminate directional price risk. This contract handles the bookkeeping and rebalancing logic on-chain, with hooks for a keeper bot to trigger rebalances and for an external oracle to supply price data.

---

## Architecture

### Roles

**Owner** — the deploying principal.
- Pauses/unpauses the protocol
- Assigns the keeper
- Adjusts the hedge threshold

**Keeper** — a designated bot or EOA authorized to trigger rebalances on behalf of position owners. Defaults to the contract owner; reassignable via `set-keeper`.

**Position Owner** — any principal that has opened a position by depositing collateral. Can adjust or close their own position at any time.

### Core Concepts

#### Delta Calculation

Net delta is expressed in basis points (bp) relative to deposited collateral:

```
delta-bp = |long-size - short-size| / collateral * 10,000
```

A perfectly neutral position has `delta-bp = 0`. A 5% drift equals 500 bp.

#### Rebalancing

When `delta-bp` exceeds `hedge-threshold`, the keeper calls `rebalance`. The contract restores neutrality by setting both legs to exactly half the collateral:

```
new-long  = collateral / 2
new-short = collateral / 2
```

Each rebalance is logged on-chain with the old sizes, new sizes, price, and block height.

#### Collateral

STX is transferred into the contract at position open and returned in full on close. The contract holds `collateral = long-size + short-size` at all times. Manual adjustments via `adjust-position` cannot exceed the deposited collateral.

---

## Data Structures

### `positions` map

Keyed by `principal`.

| Field | Type | Description |
|---|---|---|
| `collateral` | `uint` | Total deposited STX (micro-STX); sum of long + short at open |
| `long-size` | `uint` | Current notional long exposure (micro-STX) |
| `short-size` | `uint` | Current notional short exposure (micro-STX) |
| `last-price` | `uint` | Oracle price at the most recent rebalance (8-decimal fixed-point) |
| `entry-block` | `uint` | `stacks-block-height` at position open |
| `is-active` | `bool` | `false` once the position has been closed |

### `rebalance-log` map

Keyed by `{ owner, idx }`. Each entry records one rebalance event: `block-height`, `old-long`, `old-short`, `new-long`, `new-short`, and the oracle price at the time.

### Protocol Data Vars

| Variable | Type | Description |
|---|---|---|
| `protocol-paused` | `bool` | Halts all public functions when `true` |
| `total-collateral` | `uint` | Running sum of all deposited collateral (micro-STX) |
| `total-positions` | `uint` | Count of currently active positions |
| `hedge-threshold` | `uint` | Drift tolerance in bp; default `500` (5%) |
| `keeper` | `principal` | Address authorized to call `rebalance` |

---

## Public Functions

| Function | Caller | Parameters | Description |
|---|---|---|---|
| `open-position` | Any principal | `long-size`, `short-size`, `price` | Opens a new delta-neutral position and transfers collateral into the contract |
| `rebalance` | Owner / Keeper | `owner`, `current-price` | Rebalances a position back to 50/50 when drift exceeds the threshold |
| `adjust-position` | Position owner | `new-long`, `new-short`, `price` | Manually adjusts long/short sizes; total must not exceed deposited collateral |
| `close-position` | Position owner | — | Closes the active position and returns collateral to the owner |
| `set-paused` | Owner | `paused` (bool) | Pauses or unpauses the protocol |
| `set-keeper` | Owner | `new-keeper` (principal) | Assigns a new keeper address |
| `set-hedge-threshold` | Owner | `bp` (uint, 50–2000) | Updates the rebalance drift threshold in basis points |

---

## Read-Only Functions

| Function | Parameters | Returns |
|---|---|---|
| `get-position` | `owner` | Full position record or `none` |
| `get-protocol-paused` | — | Whether the protocol is currently paused |
| `get-total-collateral` | — | Aggregate collateral held by the contract (micro-STX) |
| `get-hedge-threshold` | — | Current rebalance threshold in basis points |
| `get-keeper` | — | Current keeper principal |
| `compute-delta` | `owner` | Net delta direction and magnitude in basis points |
| `needs-rebalance` | `owner` | `true` if delta drift exceeds the threshold |
| `get-rebalance-log` | `owner`, `idx` | Single rebalance log entry by index |
| `get-rebalance-count` | `owner` | Total number of rebalances for a position |
| `get-protocol-info` | — | Protocol-wide summary: owner, keeper, paused, totals, threshold |

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| `u100` | `ERR-NOT-OWNER` | Caller is not the contract owner |
| `u101` | `ERR-NOT-AUTHORIZED` | Caller is not the keeper or owner |
| `u102` | `ERR-POSITION-EXISTS` | A position already exists for this principal |
| `u103` | `ERR-NO-POSITION` | No active position found for this principal |
| `u104` | `ERR-INSUFFICIENT-FUNDS` | Collateral balance too low |
| `u105` | `ERR-HEDGE-NOT-NEEDED` | Delta drift is within threshold; rebalance skipped |
| `u106` | `ERR-PAUSED` | Protocol is paused |
| `u107` | `ERR-INVALID-PARAM` | A parameter failed validation |

---

## Configuration

### Hedge Threshold

Controls how much delta drift is tolerated before a rebalance is required. Must be between `50` bp (0.5%) and `2000` bp (20%).

```clarity
(set-hedge-threshold u500)   ;; 5% drift — default
(set-hedge-threshold u200)   ;; tighter: 2% drift
(set-hedge-threshold u1000)  ;; looser: 10% drift
```

### Keeper

Assign a dedicated bot address for automated hedging:

```clarity
(set-keeper 'SP2J6ZY48GV1EZ5V2V5RB9MP66SW86PYKKQVX8X0)
```

---

## Usage

### Opening a Position

Deposit collateral by specifying long and short notional sizes. The sum is transferred from the caller's balance into the contract:

```clarity
(contract-call? .delta-neutral open-position
  u1000000      ;; long-size:  1 STX
  u1000000      ;; short-size: 1 STX
  u5000000000)  ;; oracle price (8-decimal fixed-point)
```

### Triggering a Rebalance

The keeper polls `needs-rebalance` off-chain and submits the current oracle price when a rebalance is required:

```clarity
(contract-call? .delta-neutral rebalance
  'SP3FBR2AGK5H9QBDH3EEN6DF8EK8JY7RX8QJ5SVTE
  u5200000000)  ;; updated price
```

### Manually Adjusting Exposure

A position owner can shift their long/short split without touching the collateral balance, as long as the sum stays within bounds:

```clarity
(contract-call? .delta-neutral adjust-position
  u1200000      ;; new-long
  u800000       ;; new-short
  u5200000000)  ;; current price
```

### Closing a Position

Returns all collateral to the caller and marks the position inactive:

```clarity
(contract-call? .delta-neutral close-position)
```

---

## Deployment Notes

- Requires **Clarity 2 or later** — uses `stacks-block-height`.
- **Oracle prices are caller-supplied.** A production deployment should integrate a trusted on-chain oracle or require price signatures to prevent manipulation.
- The `rebalance` function settles positions to 50/50 in accounting only. Integration with a DEX or options protocol is required for actual market execution.
- The contract holds STX directly. Audit collateral handling thoroughly before mainnet deployment.
- Pausing blocks all public state-changing calls, **including `close-position`**. Use the pause mechanism carefully to avoid locking user funds.