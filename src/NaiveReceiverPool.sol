// SPDX-License-Identifier: MIT
// Damn Vulnerable DeFi v4 (https://damnvulnerabledefi.xyz)
pragma solidity >= 0.8.25;

import {IERC3156FlashLender} from "@openzeppelin/contracts/interfaces/IERC3156FlashLender.sol"; // interface for the FlashloanLender
import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol"; // interface for the FlashloanBorrower
import {FlashLoanReceiver} from "./FlashLoanReceiver.sol"; // this is what we are going to use to flashloan. It's a flashloan receiver
import {Multicall} from "./Multicall.sol"; // this is the multicall contract, allowing us to batch function calls.
import {WETH} from "solmate/tokens/WETH.sol"; // weth token contract

contract NaiveReceiverPool is Multicall, IERC3156FlashLender {
    uint256 private constant FIXED_FEE = 1e18; // not the cheapest flash loan . c: definitely not the cheapest 1ether for fee?
    bytes32 private constant CALLBACK_SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");

    WETH public immutable weth;
    address public immutable trustedForwarder; // q: what is the forwarder?
    address public immutable feeReceiver; // this is the fee receiver address, i.e the address that can withdraw the fees from this contract.

    mapping(address => uint256) public deposits; // q: why are we tracking the address and deposits? oh! it's a pool.
    uint256 public totalDeposits; // q: how is this different from deposits? oh! it's tracking the total deposits in the pool.

    error RepayFailed();
    error UnsupportedCurrency();
    error CallbackFailed();

    /**
     * note: it appears the _trustedForwarder and _feeReceiver are initialised/set at deployment. i should check the deployment to see what they are.
     */
    constructor(address _trustedForwarder, address payable _weth, address _feeReceiver) payable {
        weth = WETH(_weth);
        trustedForwarder = _trustedForwarder;
        feeReceiver = _feeReceiver;
        _deposit(msg.value); // looks like this is the one-time deposit of weth into the pool. wild.
    }

    /**
     * note:this is what a user uses to check what its max flashloan is for the specific token input. now it only shows the supported token (weth) so if we tried to put another token, it would return 0
     */
    function maxFlashLoan(address token) external view returns (uint256) {
        if (token == address(weth)) return weth.balanceOf(address(this));
        return 0;
    }
    /**
     * note: this returns the fee for the flashloan. but something weird happens: it takes a uint256 param but doesn't use it. why?
     */

    function flashFee(address token, uint256) external view returns (uint256) {
        if (token != address(weth)) revert UnsupportedCurrency();
        return FIXED_FEE;
    }

    /**
     * note: it's a cool thing anyone can call this. there's no initiator check. so here's what we'll do: we use our attacker contract to call this function passing the FlashLoanReceiver.sol as the receiver. Do it 10 times so we can steal the fees -- or is there a way to do it once?
     * @param receiver is the contract that gets the loan amount from this contract. it has to be of type IERC3156FlashBorrower to conform to the flashloan borrower interface.
     * @param token is the token that gets the loan amount from this contract. it has to be of type address.
     * @param amount is the amount that gets the loan amount from this contract. it has to be of type uint256.
     * @param data this is basically us telling our receiver contract what to do with the money, we can pass empty bytes if we don't want to do anything with the money. It has to be of type bytes.
     * @return bool this is simply returning true if the flashloan was successful.
     * note: we do not have access controls on this function and do not validate if receiver == msg.sender. anyone can call this function on any receiver of their choice so long as it integrates with this contract.
     */
    function flashLoan(IERC3156FlashBorrower receiver, address token, uint256 amount, bytes calldata data)
        external
        returns (bool)
    {
        if (token != address(weth)) revert UnsupportedCurrency(); // the token has to be the supported flashloan token, weth.

        // Transfer WETH and handle control to receiver
        weth.transfer(address(receiver), amount); // transfers loan amount to receiver
        totalDeposits -= amount; // deducts loan amount from total deposit

        if (receiver.onFlashLoan(msg.sender, address(weth), amount, FIXED_FEE, data) != CALLBACK_SUCCESS) {
            revert CallbackFailed();
        } // this checks if whether when we call the onFlashLoan function in our flash loan receiver, it succeeds. this is the core of flashloans. if the loan cannot be repaid back, the transaction will fail.

        uint256 amountWithFee = amount + FIXED_FEE; // now we are getting the amount our receiver owes us. that is, our loan amount + the fees.
        weth.transferFrom(address(receiver), address(this), amountWithFee); // debt is due, we now collect our money
        totalDeposits += amountWithFee; // our total deposits increases by our amount + fees

        deposits[feeReceiver] += FIXED_FEE; // now we store the fees in our fee receiver deposit slot in this contract.

        return true;
    }

    /**
     * note: this is cool. someone can withdraw from this pool. let's find out who.
     */
    function withdraw(uint256 amount, address payable receiver) external {
        // Reduce deposits
        deposits[_msgSender()] -= amount; // this deducts the deposit from the _msgSender(). note: _msgSender() is a custom function, hmm.. let's check it out.
        totalDeposits -= amount;

        // Transfer ETH to designated receiver
        weth.transfer(receiver, amount);
    }

    function deposit() external payable {
        _deposit(msg.value);
    }

    function _deposit(uint256 amount) private {
        weth.deposit{value: amount}();

        deposits[_msgSender()] += amount;
        totalDeposits += amount;
    }

    // note: this is a custom msg sender. if the caller is the trustedForwarder, it will return the extracted 20bytes address at the end of msg.data. interesting. we can manipulate those 20 bytes.
    // the logic to us being constrained to passing our trasaction through the trustedforwarder is this: if we do that, we get to pass data and that's where the msg.sender is picked from. if we send it directly, our address is msg.sender and we cannot pass the ``deposits[_msgSender()] -= amount;`` because we will be constrained to the amount our address deposited.
    // we are trying to game the withdraw function into thinking the caller owns the pool.

    function _msgSender() internal view override returns (address) {
        if (msg.sender == trustedForwarder && msg.data.length >= 20) {
            return address(bytes20(msg.data[msg.data.length - 20:]));
        } else {
            return super._msgSender();
        }
    }
}
