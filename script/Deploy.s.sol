// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {Script, console2} from "forge-std/Script.sol";
import {Verifier} from "../src/Verifier.sol";
import {IRegistryMirror} from "../src/interfaces/IRegistryMirror.sol";
import {DeployConstants} from "./libs/DeployConstants.sol";
import {MirrorState} from "./libs/MirrorState.sol";

error Create2AddressMismatch();

contract Deploy is Script {
    string private _addresses;

    /// @dev Human-readable folder names under `deployments/`; unknown chains use `chain-<id>`.
    function _deploymentChainFolder(uint256 chainId) private pure returns (string memory) {
        if (chainId == 1) return "ethereum";
        if (chainId == 11155111) return "sepolia";
        if (chainId == 31337) return "anvil";
        if (chainId == 43113) return "avalanche-fuji";
        if (chainId == 43114) return "avalanche";
        if (chainId == 421614) return "arbitrum-sepolia";
        if (chainId == 42161) return "arbitrum-one";
        if (chainId == 97) return "bsc-testnet";
        if (chainId == 56) return "bsc";
        if (chainId == 51) return "xdc-apothem";
        if (chainId == 84532) return "base-sepolia";
        if (chainId == 8453) return "base";
        if (chainId == 137) return "polygon";
        if (chainId == 80002) return "polygon-amoy";
        return string.concat("chain-", vm.toString(chainId));
    }

    /// @dev Writes under `deployments/<chain-name>/addresses.json`.
    function _initAddressesFile() private {
        string memory chainDir = string.concat("./deployments/", _deploymentChainFolder(block.chainid));
        vm.createDir(chainDir, true);
        _addresses = string.concat(chainDir, "/addresses.json");
        vm.writeJson('{"addresses":{}}', _addresses);
    }

    function _salt() private view returns (bytes32) {
        if (vm.envExists("DEPLOY_SALT")) {
            return vm.envBytes32("DEPLOY_SALT");
        }
        return DeployConstants.VERIFIER_SALT;
    }

    /// @notice Deploys the verifier as a mirror of the state in `MIRROR_STATE` (default
    ///         `mirror-state.json`), written by `scripts/mirror-state.mjs`.
    function run() external returns (Verifier verifier) {
        string memory state = vm.readFile(vm.envOr("MIRROR_STATE", string("mirror-state.json")));
        (
            IRegistryMirror.MirrorConfig memory config,
            IRegistryMirror.InitialRegistry memory registry,
            bytes[] memory entries
        ) = MirrorState.read(state);
        // Checked on a local copy first, so a state file that is not Solana's is never deployed.
        MirrorState.requireSolanaRoots(state, new Verifier(config, registry, entries));
        _initAddressesFile();

        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);
        bytes32 salt = _salt();

        // Foundry routes `new Contract{salt:}` through Arachnid's deterministic deployment proxy.
        bytes32 initCodeHash = hashInitCode(type(Verifier).creationCode, abi.encode(config, registry, entries));
        address predicted = vm.computeCreate2Address(salt, initCodeHash, CREATE2_FACTORY);

        console2.log("Deployer:", deployer);
        console2.log("Registry version:", uint256(registry.version));
        console2.log("Provider log entries:", entries.length);
        console2.log("Salt:", vm.toString(salt));
        console2.log("Init code hash:", vm.toString(initCodeHash));
        console2.log("Predicted Verifier:", predicted);

        if (predicted.code.length == 0) {
            vm.startBroadcast(deployerPrivateKey);
            verifier = new Verifier{salt: salt}(config, registry, entries);
            vm.stopBroadcast();
            if (address(verifier) != predicted) revert Create2AddressMismatch();
            console2.log("Deployed Verifier:", predicted);
        } else {
            console2.log("Verifier already deployed at predicted address");
            verifier = Verifier(predicted);
        }

        string memory deploymentMeta = "deployment";
        vm.writeJson(vm.serializeString(deploymentMeta, "method", "CREATE2"), _addresses, ".deployment");
        vm.writeJson(vm.serializeBytes32(deploymentMeta, "salt", salt), _addresses, ".deployment");
        vm.writeJson(vm.serializeBytes32(deploymentMeta, "initCodeHash", initCodeHash), _addresses, ".deployment");
        vm.writeJson(vm.serializeAddress(deploymentMeta, "deployer", deployer), _addresses, ".deployment");
        vm.writeJson(vm.serializeAddress(deploymentMeta, "create2Factory", CREATE2_FACTORY), _addresses, ".deployment");
        vm.writeJson(vm.serializeAddress(deploymentMeta, "predictedAddress", predicted), _addresses, ".deployment");
        vm.writeJson(vm.serializeUint(deploymentMeta, "chainId", block.chainid), _addresses, ".deployment");

        vm.writeJson(vm.serializeAddress("", type(Verifier).name, predicted), _addresses, ".addresses");
    }
}
