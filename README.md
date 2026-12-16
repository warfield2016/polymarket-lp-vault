# Polymarket LP Vault

[![CI](https://github.com/warfield2016/polymarket-lp-vault/actions/workflows/ci.yml/badge.svg)](https://github.com/warfield2016/polymarket-lp-vault/actions/workflows/ci.yml)

A Solidity vault where people pool USDC and an operator trades part of it on Polymarket. It limits how much the operator can take, and charges a fee only on profit that has really come back.

**A prototype. Unaudited, never deployed, and not affiliated with Polymarket. Don't use it with real money.**

## The problem

Polymarket trades happen off-chain, so the contract can't see what the operator's positions are worth. It has to rely on the operator's word without letting that word unlock money.

The contract keeps two separate numbers:

| | What it is | What it controls |
|---|---|---|
| `operatorPrincipal` | A fact: USDC taken minus USDC returned | The funding limit and what counts as profit |
| `operatorValue` | A claim: what the operator says it holds | Only the share price |

```mermaid
flowchart LR
  D[Depositors] -- USDC --> V[Vault]
  V -- shares --> D
  V -- up to the limit --> O[Operator]
  O -- funds and profit --> V
  O -. reported value .-> V
  D -- "queue, wait, claim" --> V
```

## Bugs I found in my first version

Each one now has a [regression test](test/Vault.t.sol).

| Bug | Effect |
|---|---|
| The funding limit counted the operator's own report | A false report let the operator take all the cash despite a 30% limit |
| Positions were added on top of the cash that bought them | Moving money looked like profit and created a fee |
| Fees were charged on reported gains | Depositors could pay a fee on profit that never existed |
| Queued withdrawals kept their old price after a loss | The first to leave was paid in full and the rest took the whole loss |
| A pause became permanent after 14 days | Deposits could never reopen |
| Deposits reopened after an emergency exit | New money could enter an abandoned vault |

## Rules

- **Withdrawals** wait 24 hours by default, so the operator can close positions. They pay the lower of the price when queued and the price when claimed, and can't be paused.
- **Deposits** stop when the operator's last report is more than 4 hours old.
- **Silent operator:** after 7 days anyone can close the vault. Money held by the operator counts as zero and depositors share the remaining cash.
- **ERC-4626:** instant `withdraw` and `redeem` are off, and the `max` functions say so.

## Tests

29 tests with [Foundry](https://getfoundry.sh). Three of them make thousands of random calls, with an operator that loses money and reports false values. After each run the operator disappears, and every depositor must still be able to withdraw.

```bash
git clone --recurse-submodules https://github.com/warfield2016/polymarket-lp-vault
cd polymarket-lp-vault
forge test
```

## Known limits

- **A dishonest operator can still lose or keep what it took.** The limit is 30% by default and can't go above 50%.
- **The share price trusts the report.** An operator who is also a depositor could overstate it and withdraw too much. Fixing that needs on-chain prices for the positions.
- **The owner is trusted** to choose the operator and settings. It should be a multisig.
