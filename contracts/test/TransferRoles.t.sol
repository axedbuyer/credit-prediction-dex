// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {TransferRoles} from "../script/TransferRoles.s.sol";
import {MarketRegistry} from "../src/MarketRegistry.sol";
import {InsuranceFund} from "../src/InsuranceFund.sol";
import {CreditMarket} from "../src/CreditMarket.sol";
import {CLOBSettlement} from "../src/CLOBSettlement.sol";
import {OracleRouter} from "../src/OracleRouter.sol";
import {MockUSDC} from "./invariant/Handler.sol";
import {MarketSetBuilder} from "./helpers/MarketSetBuilder.sol";

// Minimal Safe stand-in: the ISafe views the script reads, plus exec() so tests can act
// AS the Safe (each exec bumps the nonce like a real Safe transaction).
contract MockSafe {
    address[] internal _owners;
    uint256 public getThreshold;
    uint256 public nonce;

    constructor(address[] memory owners_, uint256 threshold_) {
        _owners = owners_;
        getThreshold = threshold_;
    }

    function getOwners() external view returns (address[] memory) {
        return _owners;
    }

    function isOwner(address a) external view returns (bool) {
        for (uint256 i = 0; i < _owners.length; i++) if (_owners[i] == a) return true;
        return false;
    }

    function exec(address to, bytes calldata data) external returns (bytes memory) {
        nonce++;
        (bool ok, bytes memory ret) = to.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return ret;
    }
}

// The harness IS the deployer: it builds the world (so it holds every admin role, like the
// deployer EOA on Sepolia) and runs the script's phases directly, without broadcast.
contract TransferRolesHarness is TransferRoles {
    MarketRegistry public registry;
    InsuranceFund public fund;
    MarketSetBuilder.MarketSet internal a;
    MarketSetBuilder.MarketSet internal b;

    function buildWorld(address keeper, address settler, address markUpdater, address opener, address team) external {
        MockUSDC usdc = new MockUSDC();
        fund = new InsuranceFund(address(this), address(usdc));
        registry = new MarketRegistry(address(this), address(usdc), address(fund));
        a = MarketSetBuilder.build(address(usdc), fund, "YES-A", "NO-A", 0.2e18);
        b = MarketSetBuilder.build(address(usdc), fund, "YES-B", "NO-B", 0.05e18);
        _finish(a, "aaa", keeper, settler, markUpdater, opener, team);
        _finish(b, "bbb", keeper, settler, markUpdater, opener, team);
    }

    function _finish(
        MarketSetBuilder.MarketSet memory s,
        string memory slug,
        address keeper,
        address settler,
        address markUpdater,
        address opener,
        address team
    ) internal {
        // same grants as MarketScriptBase: deployer is pauser + attester
        s.market.grantRole(s.market.KEEPER_ROLE(), keeper);
        s.market.grantRole(s.market.MARK_ROLE(), markUpdater);
        s.market.grantRole(s.market.PAUSER_ROLE(), address(this));
        s.router.grantRole(s.router.ORACLE_ROLE(), address(this));
        s.router.grantRole(s.router.MOTION_ROLE(), opener);
        s.clob.grantRole(s.clob.OPERATOR_ROLE(), settler);
        s.clob.setFeeConfig(50, team, address(fund), 5_000);
        registry.register(
            slug,
            slug,
            MarketRegistry.EntityType.Corporate,
            MarketRegistry.MarketContracts({
                creditMarket: address(s.market),
                yesToken: address(s.yes),
                noToken: address(s.no),
                clobSettlement: address(s.clob),
                oracleRouter: address(s.router),
                liquidationEngine: address(s.engine)
            }),
            1
        );
    }

    // A market listed AFTER the ceremony: the deployer deploys + wires the set (it is admin
    // of the new contracts), the Safe does the two steps that need shared-contract admin —
    // InsuranceFund LIQUIDATOR_ROLE for the engine and registry.register — then the
    // ceremony is re-run for the new set only.
    function buildLateMarket(address keeper, address settler, address markUpdater, address opener, address team)
        external
        returns (MarketSetBuilder.MarketSet memory s, bytes memory fundGrant, bytes memory registerCall)
    {
        // MarketSetBuilder grants the engine fund LIQUIDATOR_ROLE itself, which needs fund
        // admin — the harness lost it, so build by hand without that one grant.
        s = MarketSetBuilder.buildWithoutFund(address(fund.usdc()), fund, "YES-C", "NO-C", 0.1e18);
        s.market.grantRole(s.market.KEEPER_ROLE(), keeper);
        s.market.grantRole(s.market.MARK_ROLE(), markUpdater);
        s.market.grantRole(s.market.PAUSER_ROLE(), address(this));
        s.router.grantRole(s.router.ORACLE_ROLE(), address(this));
        s.router.grantRole(s.router.MOTION_ROLE(), opener);
        s.clob.grantRole(s.clob.OPERATOR_ROLE(), settler);
        s.clob.setFeeConfig(50, team, address(fund), 5_000);
        fundGrant = abi.encodeCall(IAccessControl.grantRole, (keccak256("LIQUIDATOR_ROLE"), address(s.engine)));
        registerCall = abi.encodeCall(
            MarketRegistry.register,
            (
                "ccc",
                "ccc",
                MarketRegistry.EntityType.Corporate,
                MarketRegistry.MarketContracts({
                    creditMarket: address(s.market),
                    yesToken: address(s.yes),
                    noToken: address(s.no),
                    clobSettlement: address(s.clob),
                    oracleRouter: address(s.router),
                    liquidationEngine: address(s.engine)
                }),
                1
            )
        );
    }

    function _sender() internal view override returns (address) {
        return address(this);
    }

    function marketA() external view returns (MarketSetBuilder.MarketSet memory) {
        return a;
    }

    function grant(address safe, uint256 minThreshold, address newTeam) external {
        _preflightGrant(registry, safe, address(this), minThreshold);
        _grantAll(registry, safe, newTeam);
        _assertGranted(registry, safe, address(this));
    }

    function renounce(address safe, uint256 minThreshold) external {
        _preflightRenounce(registry, safe, address(this), minThreshold);
        _renounceAll(registry);
        _assertFinal(registry, safe, address(this));
    }

    function wiring(address keeper, address settler, address markUpdater, address opener) external view {
        _assertWiringAndOps(registry, OpsWallets(keeper, settler, markUpdater, opener));
    }

    function targetCount() external view returns (uint256) {
        return _targets(registry).length;
    }
}

contract TransferRolesTest is Test {
    TransferRolesHarness h;
    MockSafe safe;
    address keeper = makeAddr("keeper");
    address settler = makeAddr("settler");
    address markUpdater = makeAddr("markUpdater");
    address opener = makeAddr("opener");
    address team = makeAddr("team");

    function setUp() public {
        h = new TransferRolesHarness();
        h.buildWorld(keeper, settler, markUpdater, opener, team);
        safe = _safe(2, 3);
    }

    function _safe(uint256 threshold, uint256 n) internal returns (MockSafe) {
        address[] memory owners = new address[](n);
        for (uint256 i = 0; i < n; i++) owners[i] = makeAddr(string.concat("owner", vm.toString(i)));
        return new MockSafe(owners, threshold);
    }

    function test_targets_cover_seven_per_market_plus_two_shared() public view {
        assertEq(h.targetCount(), 2 * 7 + 2);
    }

    function test_full_ceremony_safe_can_act_deployer_cannot() public {
        h.grant(address(safe), 2, address(0));
        // Safe test transaction (nonce 0 → 1) — required before renounce
        MarketSetBuilder.MarketSet memory a = h.marketA();
        safe.exec(address(a.market), abi.encodeCall(CreditMarket.setDepositCap, (50_000e6)));
        h.renounce(address(safe), 2);

        // Safe exercises each moved role
        safe.exec(address(a.market), abi.encodeCall(CreditMarket.pause, ()));
        safe.exec(address(a.market), abi.encodeCall(CreditMarket.unpause, ()));
        safe.exec(address(a.market), abi.encodeCall(CreditMarket.adminSetMark, (0.25e18)));
        safe.exec(address(a.router), abi.encodeCall(OracleRouter.openMotion, ()));
        safe.exec(address(a.router), abi.encodeCall(OracleRouter.setMotionPending, (false)));
        safe.exec(address(a.clob), abi.encodeCall(CLOBSettlement.setFeeConfig, (40, team, address(h.fund()), 5_000)));
        safe.exec(address(h.registry()), abi.encodeCall(MarketRegistry.setActiveBySlug, ("bbb", false)));
        safe.exec(address(a.market), abi.encodeCall(IAccessControl.grantRole, (keccak256("KEEPER_ROLE"), makeAddr("k2"))));
        safe.exec(address(h.fund()), abi.encodeCall(InsuranceFund.initiateWithdrawal, (0, team)));

        // the deployer can do none of it any more
        MarketRegistry registry = h.registry();
        vm.startPrank(address(h));
        vm.expectRevert();
        a.market.pause();
        vm.expectRevert();
        a.market.adminSetMark(0.3e18);
        vm.expectRevert();
        a.router.setMotionPending(true);
        vm.expectRevert();
        registry.setActiveBySlug("aaa", false);
        vm.stopPrank();

        // hot wallets and wiring untouched
        h.wiring(keeper, settler, markUpdater, opener);
    }

    function test_market_listed_after_the_ceremony() public {
        h.grant(address(safe), 2, address(0));
        safe.exec(makeAddr("nobody"), "");
        h.renounce(address(safe), 2);

        (MarketSetBuilder.MarketSet memory c, bytes memory fundGrant, bytes memory registerCall) =
            h.buildLateMarket(keeper, settler, markUpdater, opener, team);
        safe.exec(address(h.fund()), fundGrant);
        safe.exec(address(h.registry()), registerCall);
        assertEq(h.targetCount(), 3 * 7 + 2);

        h.grant(address(safe), 2, address(0)); // only the new set's 7 pairs are handed over
        h.renounce(address(safe), 2);
        assertTrue(c.market.hasRole(0x00, address(safe)));
        assertFalse(c.market.hasRole(0x00, address(h)));
        assertFalse(c.router.hasRole(keccak256("ORACLE_ROLE"), address(h)));
        h.wiring(keeper, settler, markUpdater, opener);
    }

    function test_grant_is_idempotent() public {
        h.grant(address(safe), 2, address(0));
        h.grant(address(safe), 2, address(0));
    }

    function test_grant_can_repoint_team_wallet_keeping_rate_and_split() public {
        h.grant(address(safe), 2, address(safe));
        CLOBSettlement clob = h.marketA().clob;
        assertEq(clob.teamWallet(), address(safe));
        assertEq(clob.feeBps(), 50);
        assertEq(clob.insuranceShareBps(), 5_000);
        assertEq(clob.insuranceFund(), address(h.fund()));
    }

    function test_renounce_refuses_before_any_safe_transaction() public {
        h.grant(address(safe), 2, address(0));
        vm.expectRevert(bytes("Safe has never executed a transaction: run the Safe test transaction first"));
        h.renounce(address(safe), 2);
    }

    function test_renounce_refuses_when_safe_lacks_a_role() public {
        safe.exec(makeAddr("nobody"), ""); // nonce 1, but no roles granted
        vm.expectRevert(bytes("preflight: Safe lacks aaa CreditMarket PAUSER_ROLE"));
        h.renounce(address(safe), 2);
    }

    function test_grant_refuses_weak_or_fake_safes() public {
        MockSafe weak = _safe(1, 3);
        MockSafe broken = _safe(3, 2);
        vm.expectRevert(bytes("Safe threshold below MIN_SAFE_THRESHOLD"));
        h.grant(address(weak), 2, address(0));

        vm.expectRevert(bytes("SAFE_ADDRESS has no code (not a deployed Safe)"));
        h.grant(makeAddr("eoa"), 2, address(0));

        vm.expectRevert(bytes("Safe has fewer owners than its threshold"));
        h.grant(address(broken), 2, address(0));

        address[] memory owners = new address[](3);
        owners[0] = address(h);
        owners[1] = makeAddr("x");
        owners[2] = makeAddr("y");
        MockSafe withDeployer = new MockSafe(owners, 2);
        vm.expectRevert(bytes("the deployer key must not be a Safe owner"));
        h.grant(address(withDeployer), 2, address(0));
    }
}
