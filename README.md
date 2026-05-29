# Damn Vulnerable DeFi: Naive Receiver (Exploit Walkthrough & EVM Mechanics)

This repository contains my solution, technical walkthrough, and deep-dive execution notes for the **Naive Receiver** challenge from the renowned [Damn Vulnerable DeFi](https://damnvulnerabledefi.xyz/challenges/naive-receiver/) wargame.

This challenge is a brilliant show of how two independently secure design patterns (ERC-2771 Meta-Transactions and the Multicall Pattern) can collide to create a critical, protocol-draining vulnerability.

---

## The Heist Background

A secure lending pool containing **1_000 WETH** offers flash loans for free, but charges a flat fee of **1 WETH** per loan.

The pool has a registered user contract, `FlashLoanReceiver`, which was initialized with a balance of **10 WETH**. This contract naively executes flash loans and pays the fee every time it is called.

Furthermore, the pool integrates a `BasicForwarder` contract to support ERC-2771 meta-transactions. This allows users to execute pool actions gaslessly via signed messages.

### The Objective

1. Completely drain the `FlashLoanReceiver` contract of its 10 WETH.
2. Completely drain the `NaiveReceiverPool` contract of all its 1_000 WETH (plus the fees collected).
3. Do all of this in a single atomic transaction.

---

## Target Architecture

The system consists of three main components:

1. **`NaiveReceiverPool.sol`**: An ERC-3156 compliant flash loan lender pool. It implements `multicall` to allow users to batch multiple pool operations in a single transaction, and trusts `BasicForwarder` as its ERC-2771 meta-transaction forwarder.
2. **`FlashLoanReceiver.sol`**: The borrower contract. It implements the standard `onFlashLoan` callback. However, it lacks access control checks, allowing anyone to trigger a flash loan on its behalf.
3. **`BasicForwarder.sol`**: The ERC-2771 trusted forwarder that verifies EIP-712 signatures and forwards calls to target contracts, appending the authenticated user's 20-byte address to the end of the calldata.

---

## The Vulnerabilities Explained

Our heist leverages two separate vulnerabilities that culminate in a single, devastating exploit.

### Vulnerability 1: Unchecked Flash Loan Initiator (Public Drain)

In `FlashLoanReceiver.sol`, the callback `onFlashLoan` pays the 1 WETH fee back to the pool whenever a loan is initiated. However, there is no validation to ensure that the contract owner or an authorized entity initiated the loan. Anyone can call `pool.flashLoan` with `FlashLoanReceiver` as the target receiver.

By executing this 10 times in a loop, we can force the receiver to take loans it did not ask for, draining its entire 10 WETH balance in fees. These fees are transferred to the pool, bringing the pool's balance from 1_000 WETH to 1_010 WETH.

### Vulnerability 2: ERC-2771 Forwarder + Multicall Collision (Critical Asset Drain)

This is the core architectural vulnerability. The pool trusts the `BasicForwarder` to authorize actions on behalf of users via `_msgSender()`:

```solidity
function _msgSender() internal view returns (address) {
    if (msg.sender == trustedForwarder && msg.data.length >= 20) {
        return address(bytes20(msg.data[msg.data.length - 20:]));
    }
    return msg.sender;
}
```

If the pool receives a call from the forwarder, it extracts the last 20 bytes of `msg.data` and treats that as the sender.

However, the pool also implements the `multicall` pattern, which loops over an array of calldata payloads and executes them on `address(this)` using `delegatecall`:

```solidity
for (uint256 i = 0; i < data.length; i++) {
    Address.functionDelegateCall(address(this), data[i]);
}
```

When we package a multicall payload through the forwarder:

1. The forwarder calls `pool.multicall(data)` and appends our player address to the end of the transaction calldata.
2. Inside `multicall`, the pool iterates over our inner calls using `delegatecall`.
3. Because `delegatecall` preserves the caller context, `msg.sender` remains the `trustedForwarder` inside the inner execution frame.
4. However, inside the inner execution frame, the active `msg.data` is replaced by our specific inner payload (e.g., a call to `withdraw(amount, receiver)`).
5. When the pool checks `_msgSender()`, it sees that the caller is the trusted forwarder, so it extracts the last 20 bytes of the active `msg.data` (which is our inner withdrawal payload).
6. By appending the pool's deployer address to the end of our inner withdrawal payload, we trick the pool into thinking the deployer authorized the withdrawal!

---

## Exploit Design & Execution

We execute the full exploit in a single transaction by batching 11 operations inside a signed meta-transaction:

1. **Calls 1 to 10**: We encode 10 separate calls to `pool.flashLoan(receiver, token, 0, "")`. Each call drains 1 WETH from the receiver and adds it to the pool.
2. **Call 11**: We encode a call to `pool.withdraw(1010 WETH, recoveryAddress)` and append the 20-byte address of the pool's deployer to the end of the calldata bytes.
3. **Execution**: We package these 11 payloads into a single `bytes[]` array, construct a `BasicForwarder.Request` targeting the pool's `multicall` function, sign the request using our player's private key, and call `forwarder.execute` in the test runner.

The transaction completes atomically, draining the receiver contract to 0, transferring all 1,010 WETH to the recovery address, and leaving the pool with 0 assets.

---

## Repository Guide

- **PoC**: You can find the PoC inside the Foundry test suite: [NaiveReceiver.t.sol](test/NaiveReceiver.t.sol).
- **Study Note**: For an attempt at first-principle breakdown of call vs. delegatecall, flash loans, hashing/signing mechanics, and Solidity developer syntax gotchas, check out: [Learnings/notes.md](Learnings/notes.md).

---

## How to Run

Ensure you have Foundry installed on your machine. To build and execute the exploit test suite, run:

```bash
# Build the smart contracts
forge build

# Run the Naive Receiver exploit test in verbose mode
forge test --mt test_naiveReceiver -vvvv
```

Defi is still damn vulnerable.
