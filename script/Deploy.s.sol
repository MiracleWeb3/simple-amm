// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {Pair}   from "../src/Pair.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract Deploy is Script {
    function run() external returns (Pair p) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address t0 = vm.envAddress("TOKEN0");
        address t1 = vm.envAddress("TOKEN1");

        vm.startBroadcast(pk);
        p = new Pair(IERC20(t0), IERC20(t1));
        vm.stopBroadcast();
    }
}
