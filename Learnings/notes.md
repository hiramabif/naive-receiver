# EVM Mechanics & Vuln Patterns: Naive Receiver Study Notes

I am writing these notes down while the concepts are fresh in my head. Hacking Naive Receiver was a massive eye-opener for how ERC-2771 meta-transactions can collide catastrophically with the Multicall pattern. I need to make sure I completely internalize these EVM execution concepts, Solidity syntax quirks, and audit patterns so I can recognize them instantly in future hacks and code audits.

---

## 1. Flash Loans: The Atomicity Cheat Code

To understand why flash loans are even possible, I have to start with the absolute core rule of the Ethereum Virtual Machine (EVM): **Transaction Atomicity**.

In the physical world, if I lend someone money, there is always a counterparty risk that they will run away. In the EVM, transactions are all-or-nothing. A transaction can execute a hundred complex steps, interact with dozens of protocols, and move millions of dollars, but if it reverts on the very last step, the EVM rolls back state transitions entirely. It behaves as if the transaction never happened. The initiator still pays for the gas consumed up to the revert, but not a single wei of token balance actually shifts.

Because of this transaction atomicity, smart contracts can offer collateral-free loans of arbitrary size. The lender pool knows with absolute mathematical certainty that if the borrower does not return the principal plus the fee by the end of the transaction execution, the entire transaction will fail and revert. There is zero default risk for the lender.

### The Three Actors in a Flash Loan

A standard flash loan (specifically following the ERC-3156 standard) involves three distinct roles:

1. **The Lender (The Pool)**: This is the vault that holds the funds. It implements the `IERC3156FlashLender` interface. It exposes the `flashLoan` function, transfers the tokens to the borrower, calls the borrower's callback function, and then clawbacks the loan amount plus the fee.
2. **The Borrower (The Receiver)**: This is the smart contract that receives the funds, executes some logic (like arbitrage or liquidation), and approves the pool to take the funds back. It implements the `IERC3156FlashBorrower` interface, exposing the `onFlashLoan` callback.
3. **The Initiator**: This is the external wallet (EOA) or bot that kicks off the whole sequence by calling `flashLoan` on the pool. The initiator does not necessarily receive the borrowed funds; they simply pay the gas to start the process.

### The Execution Flow

Here is the precise sequence of events that occurs in a single block of execution:

1. The Initiator calls `pool.flashLoan(receiver, token, amount, data)`.
2. The Pool verifies it has enough tokens and transfers the `amount` directly to the `receiver` contract.
3. The Pool updates its internal accounting by temporarily deducting the loan amount.
4. The Pool calls `receiver.onFlashLoan(msg.sender, token, amount, fee, data)`.
5. Inside `onFlashLoan`, the receiver executes its custom logic using the borrowed tokens.
6. Before the callback returns, the receiver must call `token.approve(pool, amount + fee)`. This is critical because the receiver is giving the pool permission to pull the money back.
7. Control returns to the Pool. The Pool calls `token.transferFrom(receiver, address(this), amount + fee)` to retrieve the principal and fee.
8. If the transfer fails (for instance, because the receiver did not make enough profit to cover the fee), the transaction reverts, and the loan never existed.

---

## 2. EVM Execution Contexts: Call vs. Delegatecall

When writing or auditing smart contracts, I must constantly visualize how the EVM shifts its focus, storage, and message sender between contracts.

### The Kitchen Analogy

The best way I have found to visualize this is by thinking of contracts as restaurants and kitchens (yes, like ai):

- **`call` (Visiting another kitchen)**: When Contract A calls Contract B, it is like me leaving my kitchen to visit a neighboring restaurant. The chef in Contract B cooks using their own stove, their own ingredients (storage), and their own budget (balance). When they want to know who ordered, they see me (Contract A) standing in their kitchen. In Solidity, `msg.sender` inside Contract B is Contract A.
- **`delegatecall` (Hiring a guest chef)**: When Contract A delegatecalls Contract B, it is like me hiring a guest chef to come cook in my kitchen. The guest chef uses my stove, my ingredients (storage), and my budget (balance). They must follow my kitchen's layout exactly. Crucially, if a customer asks the guest chef who ordered, the chef looks at the original customer who walked into my restaurant. In Solidity, `msg.sender` and `msg.value` remain exactly what they were when the transaction started.

This preservation of context is what makes upgradeable contracts and proxy patterns possible. However, it is also a double-edged sword. If I delegatecall a contract that has malicious code, that guest chef can completely rewrite my storage variables or steal my assets.

---

## 3. The Multicall Pattern

Normally, if a user wants to perform multiple actions in a row, they have to sign multiple separate transactions. This requires waiting for multiple blocks, introduces latency, and incurs high gas overhead due to base transaction fees.

The `Multicall` pattern solves this by introducing a helper function that accepts a list of payloads: `multicall(bytes[] calldata data)`.

Inside the `multicall` function, the contract loops through the array and executes each call on itself using `delegatecall`:

```solidity
for (uint256 i = 0; i < data.length; i++) {
    Address.functionDelegateCall(address(this), data[i]);
}
```

Because it uses `delegatecall`, the contract is executing its own functions on itself, but doing so in a loop inside a single transaction. This allows us to pack multiple actions (like 10 flash loans and a withdrawal) into one atomic bundle.

---

## 4. Meta-Transactions and ERC-2771

### The Gasless User Experience

In modern web applications, we want to onboard users without forcing them to buy ether first. Meta-transactions allow a user to sign a message showing their intent, and a funded third-party contract (the Forwarder) submits the transaction to the blockchain, paying the gas.

### The Identity Dilemma and the 20-Byte Append

When the target contract receives a forwarded transaction, `msg.sender` is the Forwarder. If the target contract simply looked at `msg.sender`, it would assume the Forwarder was the user.

To solve this, the ERC-2771 standard dictates that the trusted Forwarder must append the user's real 20-byte address to the very end of the transaction calldata.

Inside the target contract, we use a custom `_msgSender()` function to extract the real user:

```solidity
function _msgSender() internal view returns (address) {
    if (msg.sender == trustedForwarder && msg.data.length >= 20) {
        return address(bytes20(msg.data[msg.data.length - 20:]));
    }
    return msg.sender;
}
```

When this function runs, it checks if the direct caller is the trusted Forwarder. If it is, it slices the last 20 bytes off the end of the data stream, converts them into an address, and returns that as the authenticated user.

---

## 5. The Architecture Collision: How the Exploit Works

Here is the exact breakdown of the elegant and devastating collision that I exploited. When ERC-2771 and Multicall are used together without proper safeguards, a massive security hole is created.

### Step-by-Step Exploit Mechanics

1. **The Attack Vector**: I created a signed Forwarder request where the target was the Pool and the action was `multicall`.
2. **The Outer Transaction**: The Forwarder verified my signature and called `multicall` on the Pool. The Pool's direct `msg.sender` became the `trustedForwarder`.
3. **The Inner Transactions**: Inside `multicall`, the Pool looped and executed my inner calls using `delegatecall`.
4. **The Context Shift**:
   - Inside the delegated call to `withdraw`, `msg.sender` remained the `trustedForwarder` (because `delegatecall` preserves the caller).
   - The `msg.data` was replaced by my inner withdrawal calldata payload.
5. **The Spoof**: The `withdraw` function queried `_msgSender()`. Because the caller was still the trusted forwarder, `_msgSender()` grabbed the last 20 bytes of the active `msg.data` (which was my inner withdrawal call).
6. **The Drain**: Since I manually appended the Deployer's address to the end of my withdrawal call, the Pool extracted the Deployer's address, believed the Deployer had authorized the transaction, and sent all 1010 WETH to my recovery address.

This is a beautiful example of how separate, secure architectural patterns can combine to produce a critical vulnerability. The trusted forwarder checks `msg.sender` to determine if it should look at the end of `msg.data`. But since the multicall executes inner calls via `delegatecall`, the direct caller remains the trusted forwarder, while the active `msg.data` changes to the inner call's payload. This allows an attacker to spoof the sender of any inner call simply by appending a target address to the end of the inner payload.

---

## 6. The Mental Model: How to Break Down Complex Solidity Interactions

When I was trying to figure out how to call the forwarder, my brain initially got tangled in all the moving parts: signatures, structs, digests, ABI encodings, and nested calldata. I realized that to write complex Solidity code without getting overwhelmed, I need a strict, repeatable mental pipeline.

Here is the 5-step framework I will use from now on to break down any complex interaction or exploit contract from first principles:

### Step 1: Work Backwards from the Target (The End Goal)

I should always start at the very end of the execution chain and work my way back to the beginning.

- **Target**: I want to call `forwarder.execute(req, signature)`.
- **Requirement for the Target**: I need the exact `BasicForwarder.Request` struct (`req`) and a cryptographic `signature` of that request.

### Step 2: Trace the Dependencies of the Requirement

Now I look at what it takes to construct the parameters I identified in Step 1.

- **To get `signature`**: I must sign a 32-byte hash digest using `vm.sign(playerPk, digest)`.
- **To get the `digest`**: I need to compute the EIP-712 typed data hash using `_hashTypedDataV4(structHash)`.
- **To get the `structHash`**: I need `keccak256(abi.encode(TYPE_HASH, req.from, req.to, ...))`.
- **To get the `req` struct itself**: I need `from`, `to`, `value`, `gas`, `nonce`, `deadline`, and the payload `data`.

### Step 3: Deconstruct and Encode the Payloads

Now I look at the most nested component: the raw calldata `data` inside the request struct. This is where the actual logic lives.

- **The `data` component**: In this hack, the `to` contract is the Pool, and the payload is a call to `pool.multicall(bytes[])`.
- **The inner payloads**: The `multicall` needs an array of encoded calls.
  - Calls 1 to 10: `pool.flashLoan(...)` payloads.
  - Call 11: `pool.withdraw(...)` payload, with the 20-byte deployer address appended.
- **How to encode them**: Use `abi.encodeWithSelector` or `abi.encodeCall`.

### Step 4: Assemble the Pipeline in Forward Order

Once the dependencies are mapped backwards, writing the code becomes a simple, mechanical process of executing them forwards. I don't have to guess or keep everything in active memory:

1. **Encode individual actions** (flash loans, withdrawal call with appended address).
2. **Batch actions** into the `multicall` calldata array.
3. **Instantiate the struct** (`BasicForwarder.Request`) with the batch calldata, target pool address, current nonce, gas limits, and deadline.
4. **Compute the digest** matching the forwarder's EIP-712 domain separator.
5. **Sign the digest** using the private key.
6. **Submit to the target** by calling `forwarder.execute`.

### Step 5: Sanity Check the State Transitions

Before compiling, I ask:

- Are the balances dynamic or statically hardcoded? (Checking for the static balance encoding trap).
- Is the nonce correct?
- Are the `tx.origin` and `msg.sender` values correctly set in my environment?

Following this backwards-to-forwards pipeline turns a highly intimidating cryptographic meta-transaction exploit into a series of trivial, manageable coding steps. It is the single most powerful tool in my development and hacking arsenal.

---

## 7. Solidity & Foundry Gotchas (Note to Self)

I ran into several syntax and framework details that I need to remember:

### Why is player passed twice in `vm.startPrank(player, player)`?

When writing tests, I must distinguish between `msg.sender` (the immediate caller of a function) and `tx.origin` (the original externally owned account that initiated the transaction).

- `vm.startPrank(sender)` sets only `msg.sender` to the sender address.
- `vm.startPrank(sender, origin)` sets `msg.sender` to the first argument and `tx.origin` to the second.
  By passing `player` twice, I ensure both identity checks are aligned to my player wallet, preventing access control blocks that look at `tx.origin`.

### What does `startHoax` do?

`startHoax` is a convenient shortcut in Foundry. It performs a `vm.deal` to give the impersonated address gas money, and immediately starts a `vm.startPrank` on that address. It is a fantastic way to quickly simulate active accounts in tests.

### Why write `BasicForwarder.Request` instead of `forwarder.Request`?

In Solidity, when a struct is declared inside a contract, that struct's definition is namespace-bound to the contract type definition (`BasicForwarder`), not to the specific deployed address variable (`forwarder`). I must always use the contract type when declaring variables of that struct.

### Why does `abi.encodeCall` need a tuple?

`abi.encodeCall` was introduced to provide compile-time type checking. It takes exactly two parameters: the function pointer and a tuple of arguments. To pass arguments, I must wrap them in an inner set of parentheses:

- **Incorrect**: `abi.encodeCall(pool.withdraw, amount, recovery)`
- **Correct**: `abi.encodeCall(pool.withdraw, (amount, recovery))`

### The Static Balance Encoding Trap

One of the most profound realizations I had was understanding why my withdrawal amount was off by 10 WETH.

When I wrote `weth.balanceOf(address(pool))` inside my test function to construct a calldata payload, that balance was evaluated **statically at the moment the transaction was constructed**. It did not dynamically read the balance in the future when the transaction executed. Because the 10 flash loans took 1 WETH fee each, the pool's balance grew by 10 WETH during the multicall. Statically encoding the balance missed this extra 10 WETH, resulting in a partial drain.

Always map out expected states manually, or calculate them dynamically during transaction execution rather than construction!

---

## 8. Audit Red Flags & Pattern Recognition

When I review and audit smart contracts in the future, I will watch out for these red flags:

- **Presence of both Multicall and ERC-2771**: If a contract supports meta-transactions and also has a multicall or delegatecall loop, check if the custom `_msgSender()` can be fooled by inner payloads.
- **Unnamed or Unvalidated Initiators in Flash Loans**: Ensure that callback functions validate the initiator parameter to prevent unauthorized actors from triggering actions on behalf of the contract.
- **Unchecked Calldata Targets**: Any contract that accepts a bytes payload and performs a low-level call without restricting the target or validating the initiator is a high-risk asset drain vector.
