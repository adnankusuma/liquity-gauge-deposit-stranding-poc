// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// Execution-depth fork harness for Liquity V2-gov (deployment B,
// 0x807DEf5E7d057DF05C796F4bc75C3Fe82Bd6EeE1), skill-hunt topic 41.
// Contracts under test: live deployed Governance + UserProxy clones
// (mainnet fork), plus stock BribeInitiative / CurveV2GaugeRewards /
// UniV4MerklRewards compiled from the public V2-gov source into this
// harness and registered as initiatives on the fork. Staging uses
// storage-slot balance writes (deal) and vm.warp; BOLD "interest
// arrival" is simulated by transfers into Governance and disclosed
// wherever numbers depend on it. InitiativeStatus: NONEXISTENT 0,
// WARM_UP 1, SKIP 2, CLAIMABLE 3, CLAIMED 4, UNREGISTERABLE 5,
// DISABLED 6.

import {Test} from "forge-std/Test.sol";
import {BribeInitiative} from "../src/BribeInitiative.sol";
import {CurveV2GaugeRewards} from "../src/CurveV2GaugeRewards.sol";
import {UniV4MerklRewards} from "../src/UniV4MerklRewards.sol";
import {IGovernance} from "../src/interfaces/IGovernance.sol";
import {DoubleLinkedList} from "../src/utils/DoubleLinkedList.sol";
import {IBribeInitiative} from "../src/interfaces/IBribeInitiative.sol";

interface IERC20x {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function allowance(address, address) external view returns (uint256);
    function nonces(address) external view returns (uint256);
    function domainSeparator() external view returns (bytes32);
    function permit(address, address, uint256, uint256, uint8, bytes32, bytes32) external;
}

interface IGov {
    function epoch() external view returns (uint256);
    function epochStart() external view returns (uint256);
    function secondsWithinEpoch() external view returns (uint256);
    function EPOCH_START() external view returns (uint256);
    function EPOCH_DURATION() external view returns (uint256);
    function EPOCH_VOTING_CUTOFF() external view returns (uint256);
    function MIN_ACCRUAL() external view returns (uint256);
    function MIN_CLAIM() external view returns (uint256);
    function boldAccrued() external view returns (uint256);
    function lqty() external view returns (address);
    function bold() external view returns (address);
    function deriveUserProxyAddress(address) external view returns (address);
    function votesSnapshot() external view returns (uint256, uint256);
    function globalState() external view returns (uint256, uint256);
    // UserState: (unallocatedLQTY, unallocatedOffset, allocatedLQTY, allocatedOffset)
    function userStates(address) external view returns (uint256, uint256, uint256, uint256);
    // InitiativeState: (voteLQTY, voteOffset, vetoLQTY, vetoOffset, lastEpochClaim)
    function initiativeStates(address) external view returns (uint256, uint256, uint256, uint256, uint256);
    // Allocation: (voteLQTY, voteOffset, vetoLQTY, vetoOffset, atEpoch)
    function lqtyAllocatedByUserToInitiative(address, address)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256);
    // InitiativeVoteSnapshot: (votes, forEpoch, lastCountedEpoch, vetos)
    function votesForInitiativeSnapshot(address) external view returns (uint256, uint256, uint256, uint256);
    function registeredInitiatives(address) external view returns (uint256);
    function lqtyToVotes(uint256, uint256, uint256) external pure returns (uint256);
    function calculateVotingThreshold() external returns (uint256);
    function getInitiativeState(address) external returns (uint8, uint256, uint256);
    function depositLQTY(uint256) external;
    function depositLQTYViaPermit(uint256, PermitParams calldata, bool, address) external;
    function withdrawLQTY(uint256) external;
    function withdrawLQTY(uint256, bool, address) external;
    function claimFromStakingV1(address) external returns (uint256, uint256);
    function allocateLQTY(address[] calldata, address[] calldata, int256[] calldata, int256[] calldata) external;
    function resetAllocations(address[] calldata, bool) external;
    function registerInitiative(address) external;
    function unregisterInitiative(address) external;
    function claimForInitiative(address) external returns (uint256);
    function multiDelegateCall(bytes[] calldata) external returns (bytes[] memory);
}

struct PermitParams {
    address owner;
    address spender;
    uint256 value;
    uint256 deadline;
    uint8 v;
    bytes32 r;
    bytes32 s;
}

interface IProxy {
    function unstake(uint256, bool, address)
        external
        returns (uint256, uint256, uint256, uint256, uint256, uint256);
}

/// @notice Configurable initiative mock for hook-execution cells.
contract MockInitiative {
    IGov public gov;
    uint256 public mode; // 0 normal, 1 revert alloc hook, 2 reenter, 3 gas burn, 4 stale-read record
    uint256 public allocHookCalls;
    uint256 public claimHookCalls;
    uint256 public lastClaimAmount;
    uint256 public reenterClaim;
    uint256 public reenterAllocate;
    uint256 public reenterWithdraw;
    uint256 public reenterThreshold;
    uint256 public reenterSnapshot;
    uint256 public staleAllocatedLQTY;
    uint256 public staleAllocVoteLQTY;
    address public otherInitiative;

    constructor(address _gov) {
        gov = IGov(_gov);
    }

    function setMode(uint256 m) external {
        mode = m;
    }

    function setOther(address o) external {
        otherInitiative = o;
    }

    function onRegisterInitiative(uint256) external {}

    function onUnregisterInitiative(uint256) external {}

    function onAfterAllocateLQTY(
        uint256,
        address _user,
        IGovernance.UserState calldata,
        IGovernance.Allocation calldata,
        IGovernance.InitiativeState calldata
    ) external {
        allocHookCalls++;
        if (mode == 1) revert("mock: alloc hook revert");
        if (mode == 3) {
            uint256 x;
            for (uint256 i = 0; i < 20000; i++) {
                x += i * i;
            }
            if (x == 12345) revert("unreachable");
        }
        if (mode == 4) {
            (,, uint256 allocatedLQTY,) = gov.userStates(_user);
            staleAllocatedLQTY = allocatedLQTY;
            (uint256 v,,,,) = gov.lqtyAllocatedByUserToInitiative(_user, address(this));
            staleAllocVoteLQTY = v;
        }
        if (mode == 2) _reenter();
    }

    function onClaimForInitiative(uint256, uint256 _bold) external {
        claimHookCalls++;
        lastClaimAmount = _bold;
        if (mode == 2) _reenter();
    }

    function _reenter() internal {
        (bool ok1,) = address(gov).call(abi.encodeCall(IGov.claimForInitiative, (otherInitiative)));
        reenterClaim = ok1 ? 1 : 2;
        address[] memory empty = new address[](0);
        int256[] memory emptyI = new int256[](0);
        (bool ok2,) = address(gov).call(abi.encodeCall(IGov.allocateLQTY, (empty, empty, emptyI, emptyI)));
        reenterAllocate = ok2 ? 1 : 2;
        (bool ok3,) = address(gov).call(abi.encodeWithSignature("withdrawLQTY(uint256)", 1));
        reenterWithdraw = ok3 ? 1 : 2;
        (bool ok4,) = address(gov).call(abi.encodeCall(IGov.calculateVotingThreshold, ()));
        reenterThreshold = ok4 ? 1 : 2;
        (bool ok5,) =
            address(gov).call(abi.encodeWithSignature("snapshotVotesForInitiative(address)", address(this)));
        reenterSnapshot = ok5 ? 1 : 2;
    }

    receive() external payable {}
}

/// @notice BribeInitiative subclass whose allocation hook can be made to fail.
/// The stock hook is external (not super-callable), so the non-failing
/// path re-implements the two list writes against the inherited storage.
contract RevertingBribe is BribeInitiative {
    using DoubleLinkedList for DoubleLinkedList.List;

    bool public failHook;

    constructor(address g, address b, address t) BribeInitiative(g, b, t) {}

    function setFail(bool f) external {
        failHook = f;
    }

    function onAfterAllocateLQTY(
        uint256 e,
        address u,
        IGovernance.UserState calldata,
        IGovernance.Allocation calldata al,
        IGovernance.InitiativeState calldata is_
    ) external override {
        if (failHook) revert("reverting-bribe: hook failure");
        require(msg.sender == address(governance), "BribeInitiative: invalid-sender");
        uint256 mostRecentUserEpoch = lqtyAllocationByUserAtEpoch[u].getHead();
        uint256 mostRecentTotalEpoch = totalLQTYAllocationByEpoch.getHead();
        if (mostRecentTotalEpoch != e) {
            totalLQTYAllocationByEpoch.insert(e, is_.voteLQTY, is_.voteOffset, 0);
        } else {
            totalLQTYAllocationByEpoch.items[e].lqty = is_.voteLQTY;
            totalLQTYAllocationByEpoch.items[e].offset = is_.voteOffset;
        }
        emit ModifyTotalLQTYAllocation(e, is_.voteLQTY, is_.voteOffset);
        if (mostRecentUserEpoch != e) {
            lqtyAllocationByUserAtEpoch[u].insert(e, al.voteLQTY, al.voteOffset, 0);
        } else {
            lqtyAllocationByUserAtEpoch[u].items[e].lqty = al.voteLQTY;
            lqtyAllocationByUserAtEpoch[u].items[e].offset = al.voteOffset;
        }
        emit ModifyLQTYAllocation(u, e, al.voteLQTY, al.voteOffset);
    }
}

contract MockGauge {
    bool public reject;
    uint256 public deposited;

    function setReject(bool r) external {
        reject = r;
    }

    function deposit_reward_token(address token, uint256 amount, uint256) external {
        if (reject) revert("gauge: rejected");
        IERC20x(token).transferFrom(msg.sender, address(this), amount);
        deposited += amount;
    }

    function deposit_reward_token(address token, uint256 amount) external {
        if (reject) revert("gauge: rejected");
        IERC20x(token).transferFrom(msg.sender, address(this), amount);
        deposited += amount;
    }
}

contract EthRejecter {
    receive() external payable {
        revert("no eth");
    }
}

contract ExecPassTest is Test {
    IGov gov = IGov(0x807DEf5E7d057DF05C796F4bc75C3Fe82Bd6EeE1);
    IERC20x lqty;
    IERC20x bold;
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA401);
    address funder = address(0xF00D);

    function setUp() public {
        lqty = IERC20x(gov.lqty());
        bold = IERC20x(gov.bold());
        require(gov.secondsWithinEpoch() < gov.EPOCH_VOTING_CUTOFF(), "fork must start pre-cutoff");
        _fund(alice, 90_000_000 ether, 50_000 ether);
        _fund(bob, 90_000_000 ether, 50_000 ether);
        _fund(carol, 20_000_000 ether, 50_000 ether);
        _fund(funder, 0, 1_000_000 ether);
    }

    // ---------- helpers ----------

    function _dealERC20(address token, address to, uint256 amount) internal {
        for (uint256 slot = 0; slot < 40; slot++) {
            bytes32 loc = keccak256(abi.encode(to, slot));
            bytes32 prev = vm.load(token, loc);
            vm.store(token, loc, bytes32(amount));
            if (IERC20x(token).balanceOf(to) == amount) return;
            vm.store(token, loc, prev);
        }
        revert("deal slot not found");
    }

    function _fund(address user, uint256 lqtyAmt, uint256 boldAmt) internal {
        if (lqtyAmt > 0) _dealERC20(address(lqty), user, lqtyAmt);
        if (boldAmt > 0) _dealERC20(address(bold), user, boldAmt);
    }

    function _deposit(address user, uint256 amt) internal {
        vm.startPrank(user);
        lqty.approve(gov.deriveUserProxyAddress(user), amt);
        gov.depositLQTY(amt);
        vm.stopPrank();
    }

    /// @dev Deposit now, warp into next epoch (+3600s) so the stake has
    /// positive age at that epoch's start (registration threshold reads
    /// votes at epochStart).
    function _depositAndAge(address user, uint256 amt) internal {
        _deposit(user, amt);
        vm.warp(gov.epochStart() + gov.EPOCH_DURATION() + 3600);
    }

    function _warpNextEpoch() internal {
        vm.warp(gov.epochStart() + gov.EPOCH_DURATION() + 3600);
    }

    function _register(address registrant, address initiative) internal {
        vm.startPrank(registrant);
        bold.approve(address(gov), 100 ether);
        gov.registerInitiative(initiative);
        vm.stopPrank();
    }

    function _allocate(
        address user,
        address[] memory reset,
        address[] memory inits,
        int256[] memory votes,
        int256[] memory vetos
    ) internal {
        vm.prank(user);
        gov.allocateLQTY(reset, inits, votes, vetos);
    }

    function _arr1(address a) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }

    function _arr1i(int256 a) internal pure returns (int256[] memory r) {
        r = new int256[](1);
        r[0] = a;
    }

    function _emptyA() internal pure returns (address[] memory) {
        return new address[](0);
    }

    function _emptyI() internal pure returns (int256[] memory) {
        return new int256[](0);
    }

    /// @dev Deposit+age, register, allocate full stake, warp to claim epoch.
    function _stageClaimable(address init, address voter, uint256 stake) internal returns (uint256 claimEpoch) {
        _depositAndAge(voter, stake);
        _register(voter, init);
        vm.warp(gov.epochStart() + gov.EPOCH_DURATION() + 3600); // votes open the epoch after registration
        _allocate(voter, _emptyA(), _arr1(init), _arr1i(int256(stake)), _arr1i(0));
        claimEpoch = gov.epoch();
        vm.warp(gov.epochStart() + gov.EPOCH_DURATION() + 60);
    }

    // ---------- X1: lazy-snapshot accrual timing ----------

    function test_X9_gaugeStrandingAndRetry() public {
        MockGauge gauge = new MockGauge();
        CurveV2GaugeRewards init =
            new CurveV2GaugeRewards(address(gov), address(bold), address(lqty), address(gauge), 604800);
        _stageClaimable(address(init), alice, 90_000_000 ether);
        gauge.setReject(true);
        uint256 paid = gov.claimForInitiative(address(init));
        assertGt(paid, 0, "governance claim paid");
        assertEq(bold.balanceOf(address(init)), paid, "BOLD stranded in initiative");
        assertEq(init.remainder(), 0, "remainder not consumed by failed deposit");
        assertEq(gauge.deposited(), 0, "gauge received nothing");
        gauge.setReject(false);
        vm.warp(gov.epochStart() + gov.EPOCH_DURATION() + 60);
        uint256 paid2 = gov.claimForInitiative(address(init));
        assertGt(paid2, 0, "second claim paid");
        // The retry deposits only the new claim amount: _depositIntoGauge
        // moves amount+remainder, never the stranded balance. The first
        // claim's BOLD stays in the initiative permanently (no sweep).
        assertEq(gauge.deposited(), paid2, "retry deposits new amount only");
        assertEq(bold.balanceOf(address(init)), paid, "first claim stranded permanently");
        // Third epoch: stranding persists; only new amounts move.
        vm.warp(gov.epochStart() + gov.EPOCH_DURATION() + 60);
        uint256 paid3 = gov.claimForInitiative(address(init));
        assertEq(gauge.deposited(), paid2 + paid3, "third claim deposits its amount");
        assertEq(bold.balanceOf(address(init)), paid, "stranded amount unchanged after third claim");
        emit log_named_uint("X9 strandedPermanent", paid);
        emit log_named_uint("X9 gaugeTotal", gauge.deposited());
    }

}
// ---------- X13/X14: live gauge stranding + fix ----------
interface ICurveGauge {
    function deposit_reward_token(address token, uint256 amount) external;
    function set_reward_distributor(address token, address distributor) external;
}

interface IVotiumLive {
    function depositIncentiveSimple(address token, uint256 amount, address gauge) external;
}

// Patched variant: failed deposits are queued into remainder and retried.
contract PatchedGaugeRewards {
    IGovLike public immutable governance;
    IERC20x public immutable bold;
    ICurveGauge public immutable gauge;
    uint256 public immutable duration;
    uint256 public remainder;

    constructor(address _gov, address _bold, address _gauge, uint256 _duration) {
        governance = IGovLike(_gov);
        bold = IERC20x(_bold);
        gauge = ICurveGauge(_gauge);
        duration = _duration;
    }

    function onRegisterInitiative(uint256) external {}
    function onUnregisterInitiative(uint256) external {}
    function onAfterAllocateLQTY(address, uint256, int256, int256, uint256) external {}

    function onClaimForInitiative(uint256, uint256 _bold) external {
        require(msg.sender == address(governance), "only governance");
        uint256 total = _bold + remainder;
        if (total < duration * 1000) {
            remainder += _bold;
            return;
        }
        uint256 available = bold.balanceOf(address(this));
        if (available < total) total = available;
        bold.approve(address(gauge), total);
        try gauge.deposit_reward_token(address(bold), total) {
            remainder = 0;
        } catch {
            remainder = total; // queue the full amount for retry
        }
    }
}

interface IGovLike {
    function claimForInitiative(address) external returns (uint256);
}

contract LiveGaugePass is ExecPassTest {
    address constant LIVE_INIT = 0xbA415Afa8fCD65196764B5E08cb4dBF90BEE33B4;
    address constant LIVE_GAUGE = 0x07a01471fA544D9C6531B631E6A96A79a9AD05E9;
    address constant GAUGE_MANAGER = 0x40907540d8a6C65c637785e8f8B742ae6b0b9968;
    address constant VOTIUM_INIT = 0x69eFEc83296c711db4A403B1Ee281E87f99590d6;
    address constant VOTIUM = 0x63942E31E98f1833A234077f47880A66136a2D1e;

    function _nextEpoch() internal {
        vm.warp(gov.epochStart() + gov.EPOCH_DURATION() + 60);
    }

    function test_X13_liveGaugeDistributorRotationStrands() public {
        ICurveGauge gauge = ICurveGauge(LIVE_GAUGE);
        // Control epoch: deposits succeed.
        _nextEpoch();
        uint256 gaugeBefore = bold.balanceOf(LIVE_GAUGE);
        uint256 paid1 = gov.claimForInitiative(LIVE_INIT);
        assertGt(paid1, 0, "live claim paid");
        assertEq(bold.balanceOf(LIVE_INIT), 0, "control: initiative drained to gauge");
        assertEq(bold.balanceOf(LIVE_GAUGE) - gaugeBefore, paid1, "control: gauge received claim");

        // Curve DAO rotates the BOLD reward distributor away from the initiative.
        vm.prank(GAUGE_MANAGER);
        gauge.set_reward_distributor(address(bold), address(0xdead));

        _nextEpoch();
        uint256 paid2 = gov.claimForInitiative(LIVE_INIT);
        assertGt(paid2, 0, "claim still pays after rotation");
        assertEq(bold.balanceOf(LIVE_INIT), paid2, "epoch claim stranded in initiative");
        assertEq(bold.balanceOf(LIVE_GAUGE) - gaugeBefore, paid1, "gauge received nothing new");

        _nextEpoch();
        uint256 paid3 = gov.claimForInitiative(LIVE_INIT);
        assertEq(bold.balanceOf(LIVE_INIT), paid2 + paid3, "stranding accumulates");

        // Distributor restored: only the new claim moves; stranded stays.
        vm.prank(GAUGE_MANAGER);
        gauge.set_reward_distributor(address(bold), LIVE_INIT);
        _nextEpoch();
        uint256 paid4 = gov.claimForInitiative(LIVE_INIT);
        assertEq(bold.balanceOf(LIVE_GAUGE) - gaugeBefore, paid1 + paid4, "recovery deposits new claim only");
        assertEq(bold.balanceOf(LIVE_INIT), paid2 + paid3, "stranded amount permanent after recovery");
        emit log_named_uint("X13 paid1 control", paid1);
        emit log_named_uint("X13 strandedPermanent", paid2 + paid3);
        emit log_named_uint("X13 paid4 after recovery", paid4);
    }

    function test_X13b_votiumMinimumProbe() public {
        IVotiumLive votium = IVotiumLive(VOTIUM);
        deal(address(bold), VOTIUM_INIT, 10_000 ether);
        uint256[6] memory amounts = [uint256(604_800_000), 1e15, 1e16, 1e17, 5e17, 1 ether];
        for (uint256 i = 0; i < amounts.length; i++) {
            vm.startPrank(VOTIUM_INIT);
            bold.approve(VOTIUM, amounts[i]);
            try votium.depositIncentiveSimple(address(bold), amounts[i], LIVE_GAUGE) {
                emit log_named_uint("X13b votium accepted amount", amounts[i]);
            } catch {
                emit log_named_uint("X13b votium REJECTED amount", amounts[i]);
            }
            vm.stopPrank();
        }
    }

    function test_X14_patchedRetryRecovers() public {
        MockGauge gauge = new MockGauge();
        PatchedGaugeRewards patched = new PatchedGaugeRewards(address(gov), address(bold), address(gauge), 604_800);
        gauge.setReject(true);
        _stageClaimable(address(patched), alice, 90_000_000 ether);

        uint256 paid1 = gov.claimForInitiative(address(patched));
        assertGt(paid1, 0, "claim paid");
        assertEq(bold.balanceOf(address(patched)), paid1, "failed deposit held");
        assertEq(patched.remainder(), paid1, "failure queued into remainder");

        gauge.setReject(false);
        _warpNextEpoch();
        uint256 paid2 = gov.claimForInitiative(address(patched));
        assertEq(gauge.deposited(), paid1 + paid2, "retry deposits stranded + new");
        assertEq(bold.balanceOf(address(patched)), 0, "patched initiative drained");
        assertEq(patched.remainder(), 0, "remainder cleared");
    }
}
