// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {MarketRegistry} from "../src/MarketRegistry.sol";
import {CLOBSettlement} from "../src/CLOBSettlement.sol";

interface ISafe {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
    function isOwner(address owner) external view returns (bool);
    function nonce() external view returns (uint256);
}

// Safe role ceremony (docs/safe-role-ceremony.md; production-plan requirement 2).
// Moves every privileged role the deployer EOA holds on the LIVE contract set to a Safe,
// then (separately) has the deployer renounce them. Operational roles on hot wallets
// (keeper KEEPER_ROLE, settler OPERATOR_ROLE, mark updater MARK_ROLE, on-call opener
// MOTION_ROLE) and contract-to-contract wiring are never touched.
//
// Roles moved — per market in the registry (active or not):
//   YESToken, NOToken, CreditMarket, CLOBSettlement, OracleRouter: DEFAULT_ADMIN_ROLE
//   CreditMarket: PAUSER_ROLE         OracleRouter: ORACLE_ROLE (close motion, confirm)
// Shared: MarketRegistry DEFAULT_ADMIN_ROLE, InsuranceFund DEFAULT_ADMIN_ROLE.
// (LiquidationEngine has no roles.)
//
// PHASE=grant     — Safe gets every role; deployer keeps its own (reversible). Optional
//                   NEW_TEAM_WALLET repoints each CLOB's fee teamWallet (rate/split kept).
// PHASE=renounce  — deployer renounces every role. PERMANENT. Refuses unless the Safe
//                   already holds every role, its threshold is still ≥ MIN_SAFE_THRESHOLD,
//                   it has executed ≥ 1 transaction (nonce ≥ 1 — proves the signers can act),
//                   and CONFIRM_RENOUNCE=yes.
// PHASE=verify    — read-only role matrix; EXPECT=granted|final turns it into assertions.
//
// Env: PHASE, MARKET_REGISTRY_ADDRESS, SAFE_ADDRESS (required); DEPLOYER_PRIVATE_KEY
//   (grant/renounce; verify takes it or DEPLOYER_ADDRESS); MIN_SAFE_THRESHOLD (default 2);
//   NEW_TEAM_WALLET; CONFIRM_RENOUNCE; EXPECT; optional ops wallets asserted untouched:
//   KEEPER_ADDRESS, OPERATOR_ADDRESS, MARK_UPDATER_ADDRESS, MOTION_OPENER_ADDRESS.
// Dry run (simulation against live state): forge script script/TransferRoles.s.sol --rpc-url base_sepolia
// Broadcast (OWNER): add --broadcast
contract TransferRoles is Script {
    bytes32 internal constant ADMIN = 0x00; // DEFAULT_ADMIN_ROLE
    bytes32 internal constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 internal constant ORACLE_ROLE = keccak256("ORACLE_ROLE");
    bytes32 internal constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 internal constant MARK_ROLE = keccak256("MARK_ROLE");
    bytes32 internal constant CLOB_ROLE = keccak256("CLOB_ROLE");
    bytes32 internal constant LIQUIDATOR_ROLE = keccak256("LIQUIDATOR_ROLE");
    bytes32 internal constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 internal constant MOTION_ROLE = keccak256("MOTION_ROLE");

    // One (contract, role) pair the Safe must take over. Admin roles come last per
    // contract so a renounce run drops the narrow roles before the admin.
    struct Target {
        address target;
        bytes32 role;
        string label;
    }

    struct OpsWallets {
        address keeper;
        address operator;
        address markUpdater;
        address motionOpener;
    }

    function run() external {
        string memory phase = vm.envString("PHASE");
        MarketRegistry registry = MarketRegistry(vm.envAddress("MARKET_REGISTRY_ADDRESS"));
        address safe = vm.envAddress("SAFE_ADDRESS");
        uint256 minThreshold = vm.envOr("MIN_SAFE_THRESHOLD", uint256(2));
        OpsWallets memory ops = OpsWallets({
            keeper: vm.envOr("KEEPER_ADDRESS", address(0)),
            operator: vm.envOr("OPERATOR_ADDRESS", address(0)),
            markUpdater: vm.envOr("MARK_UPDATER_ADDRESS", address(0)),
            motionOpener: vm.envOr("MOTION_OPENER_ADDRESS", address(0))
        });
        bytes32 p = keccak256(bytes(phase));

        if (p == keccak256("verify")) {
            uint256 k = vm.envOr("DEPLOYER_PRIVATE_KEY", uint256(0));
            address deployer = k != 0 ? vm.addr(k) : vm.envAddress("DEPLOYER_ADDRESS");
            string memory expect = vm.envOr("EXPECT", string(""));
            _report(registry, safe, deployer);
            if (keccak256(bytes(expect)) == keccak256("granted")) _assertGranted(registry, safe, deployer);
            else if (keccak256(bytes(expect)) == keccak256("final")) _assertFinal(registry, safe, deployer);
            else require(bytes(expect).length == 0, "EXPECT must be granted|final");
            _assertWiringAndOps(registry, ops);
            return;
        }

        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(key);
        if (p == keccak256("grant")) {
            address newTeamWallet = vm.envOr("NEW_TEAM_WALLET", address(0));
            _preflightGrant(registry, safe, deployer, minThreshold);
            vm.startBroadcast(key);
            _grantAll(registry, safe, newTeamWallet);
            vm.stopBroadcast();
            _assertGranted(registry, safe, deployer);
            if (newTeamWallet != address(0)) _assertTeamWallet(registry, newTeamWallet);
        } else if (p == keccak256("renounce")) {
            require(
                keccak256(bytes(vm.envOr("CONFIRM_RENOUNCE", string("")))) == keccak256("yes"),
                "renounce is permanent: set CONFIRM_RENOUNCE=yes"
            );
            _preflightRenounce(registry, safe, deployer, minThreshold);
            vm.startBroadcast(key);
            _renounceAll(registry);
            vm.stopBroadcast();
            _assertFinal(registry, safe, deployer);
        } else {
            revert("PHASE must be grant|renounce|verify");
        }
        _assertWiringAndOps(registry, ops);
        console.log("=== TransferRoles", phase, "assertions passed ===");
    }

    // ─── target list ──────────────────────────────────────────────────────────

    function _targets(MarketRegistry registry) internal view returns (Target[] memory t) {
        MarketRegistry.Market[] memory ms = registry.allMarkets();
        t = new Target[](ms.length * 7 + 2);
        uint256 n;
        for (uint256 i = 0; i < ms.length; i++) {
            string memory s = ms[i].slug;
            t[n++] = Target(ms[i].creditMarket, PAUSER_ROLE, string.concat(s, " CreditMarket PAUSER_ROLE"));
            t[n++] = Target(ms[i].oracleRouter, ORACLE_ROLE, string.concat(s, " OracleRouter ORACLE_ROLE"));
            t[n++] = Target(ms[i].yesToken, ADMIN, string.concat(s, " YESToken admin"));
            t[n++] = Target(ms[i].noToken, ADMIN, string.concat(s, " NOToken admin"));
            t[n++] = Target(ms[i].clobSettlement, ADMIN, string.concat(s, " CLOBSettlement admin"));
            t[n++] = Target(ms[i].oracleRouter, ADMIN, string.concat(s, " OracleRouter admin"));
            t[n++] = Target(ms[i].creditMarket, ADMIN, string.concat(s, " CreditMarket admin"));
        }
        t[n++] = Target(registry.insuranceFund(), ADMIN, "InsuranceFund admin");
        t[n++] = Target(address(registry), ADMIN, "MarketRegistry admin");
    }

    // ─── phases (no broadcast inside — run() wraps them; tests call them directly) ──

    function _checkSafe(address safe, address deployer, uint256 minThreshold) internal view {
        require(safe != address(0) && safe != deployer, "SAFE_ADDRESS is zero or the deployer");
        require(safe.code.length > 0, "SAFE_ADDRESS has no code (not a deployed Safe)");
        uint256 threshold = ISafe(safe).getThreshold();
        address[] memory owners = ISafe(safe).getOwners();
        require(threshold >= minThreshold, "Safe threshold below MIN_SAFE_THRESHOLD");
        require(owners.length >= threshold, "Safe has fewer owners than its threshold");
        require(!ISafe(safe).isOwner(deployer), "the deployer key must not be a Safe owner");
        console.log("Safe     :", safe);
        console.log("Threshold:", threshold, "of", owners.length);
        for (uint256 i = 0; i < owners.length; i++) console.log("  owner  :", owners[i]);
    }

    function _preflightGrant(MarketRegistry registry, address safe, address deployer, uint256 minThreshold)
        internal
        view
    {
        _checkSafe(safe, deployer, minThreshold);
        Target[] memory t = _targets(registry);
        uint256 todo;
        for (uint256 i = 0; i < t.length; i++) {
            // Pairs the Safe already holds are skipped (re-runs, and a market listed after the
            // ceremony: only the new set still needs the hand-over). Granting needs that
            // contract's admin role (none of these contracts sets a custom role admin).
            if (IAccessControl(t[i].target).hasRole(t[i].role, safe)) continue;
            require(IAccessControl(t[i].target).hasRole(ADMIN, deployer), string.concat("preflight: deployer is not admin of ", t[i].label));
            todo++;
        }
        console.log("Deployer :", deployer);
        console.log("Pairs to hand over:", todo, "of", t.length);
    }

    function _grantAll(MarketRegistry registry, address safe, address newTeamWallet) internal {
        Target[] memory t = _targets(registry);
        for (uint256 i = 0; i < t.length; i++) {
            if (IAccessControl(t[i].target).hasRole(t[i].role, safe)) {
                console.log("already held:", t[i].label);
                continue;
            }
            IAccessControl(t[i].target).grantRole(t[i].role, safe);
            console.log("granted     :", t[i].label);
        }
        if (newTeamWallet == address(0)) return;
        MarketRegistry.Market[] memory ms = registry.allMarkets();
        for (uint256 i = 0; i < ms.length; i++) {
            CLOBSettlement clob = CLOBSettlement(ms[i].clobSettlement);
            if (clob.teamWallet() == newTeamWallet) continue;
            clob.setFeeConfig(clob.feeBps(), newTeamWallet, clob.insuranceFund(), clob.insuranceShareBps());
            console.log("teamWallet  :", ms[i].slug, newTeamWallet);
        }
    }

    function _preflightRenounce(MarketRegistry registry, address safe, address deployer, uint256 minThreshold)
        internal
        view
    {
        _checkSafe(safe, deployer, minThreshold);
        require(ISafe(safe).nonce() >= 1, "Safe has never executed a transaction: run the Safe test transaction first");
        Target[] memory t = _targets(registry);
        for (uint256 i = 0; i < t.length; i++) {
            require(IAccessControl(t[i].target).hasRole(t[i].role, safe), string.concat("preflight: Safe lacks ", t[i].label));
        }
    }

    function _renounceAll(MarketRegistry registry) internal {
        Target[] memory t = _targets(registry);
        address self = _sender();
        for (uint256 i = 0; i < t.length; i++) {
            if (!IAccessControl(t[i].target).hasRole(t[i].role, self)) continue;
            IAccessControl(t[i].target).renounceRole(t[i].role, self);
            console.log("renounced   :", t[i].label);
        }
    }

    // The account the renounce calls are made from: the broadcaster in a script, the
    // contract itself in tests (no broadcast).
    function _sender() internal view virtual returns (address) {
        return vm.addr(vm.envUint("DEPLOYER_PRIVATE_KEY"));
    }

    // ─── assertions + report ──────────────────────────────────────────────────

    // After grant every pair is held by the Safe. (The deployer keeps whatever it held: all
    // of it on a first run; only a newly listed set's roles after an earlier ceremony.)
    function _assertGranted(MarketRegistry registry, address safe, address) internal view {
        Target[] memory t = _targets(registry);
        for (uint256 i = 0; i < t.length; i++) {
            require(IAccessControl(t[i].target).hasRole(t[i].role, safe), string.concat("assert: Safe lacks ", t[i].label));
        }
    }

    function _assertFinal(MarketRegistry registry, address safe, address deployer) internal view {
        Target[] memory t = _targets(registry);
        for (uint256 i = 0; i < t.length; i++) {
            require(IAccessControl(t[i].target).hasRole(t[i].role, safe), string.concat("assert: Safe lacks ", t[i].label));
            require(!IAccessControl(t[i].target).hasRole(t[i].role, deployer), string.concat("assert: deployer still holds ", t[i].label));
        }
    }

    function _assertTeamWallet(MarketRegistry registry, address w) internal view {
        MarketRegistry.Market[] memory ms = registry.allMarkets();
        for (uint256 i = 0; i < ms.length; i++) {
            require(CLOBSettlement(ms[i].clobSettlement).teamWallet() == w, "assert: teamWallet not repointed");
        }
    }

    // Contract-to-contract wiring must be intact, and the hot wallets keep exactly their
    // operational role (checked for each ops wallet passed in the env).
    function _assertWiringAndOps(MarketRegistry registry, OpsWallets memory ops) internal view {
        MarketRegistry.Market[] memory ms = registry.allMarkets();
        IAccessControl fund = IAccessControl(registry.insuranceFund());
        for (uint256 i = 0; i < ms.length; i++) {
            IAccessControl cm = IAccessControl(ms[i].creditMarket);
            require(cm.hasRole(ORACLE_ROLE, ms[i].oracleRouter), "wiring: router lost CreditMarket ORACLE_ROLE");
            require(cm.hasRole(CLOB_ROLE, ms[i].clobSettlement), "wiring: CLOB lost CreditMarket CLOB_ROLE");
            require(cm.hasRole(LIQUIDATOR_ROLE, ms[i].liquidationEngine), "wiring: engine lost CreditMarket LIQUIDATOR_ROLE");
            if (ms[i].active) {
                require(fund.hasRole(LIQUIDATOR_ROLE, ms[i].liquidationEngine), "wiring: engine lost InsuranceFund LIQUIDATOR_ROLE");
            }
            if (ops.keeper != address(0)) require(cm.hasRole(KEEPER_ROLE, ops.keeper), "ops: keeper lost KEEPER_ROLE");
            if (ops.markUpdater != address(0)) require(cm.hasRole(MARK_ROLE, ops.markUpdater), "ops: mark updater lost MARK_ROLE");
            if (ops.operator != address(0)) {
                require(IAccessControl(ms[i].clobSettlement).hasRole(OPERATOR_ROLE, ops.operator), "ops: settler lost OPERATOR_ROLE");
            }
            if (ops.motionOpener != address(0)) {
                require(IAccessControl(ms[i].oracleRouter).hasRole(MOTION_ROLE, ops.motionOpener), "ops: opener lost MOTION_ROLE");
            }
        }
    }

    function _report(MarketRegistry registry, address safe, address deployer) internal view {
        Target[] memory t = _targets(registry);
        console.log("Safe    :", safe);
        console.log("Deployer:", deployer);
        console.log("role                                  | Safe | deployer");
        for (uint256 i = 0; i < t.length; i++) {
            bool s = IAccessControl(t[i].target).hasRole(t[i].role, safe);
            bool d = IAccessControl(t[i].target).hasRole(t[i].role, deployer);
            console.log(string.concat(t[i].label, " | ", s ? "yes" : "no", " | ", d ? "yes" : "no"));
        }
    }
}
