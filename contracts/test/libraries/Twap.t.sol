// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Twap} from "../../src/libraries/Twap.sol";
import {Test} from "forge-std/Test.sol";

contract TwapHarness {
    using Twap for Twap.State;

    Twap.State internal state;

    function initialize(uint32 time, int24 tick) external {
        state.initialize(time, tick);
    }

    function write(uint32 time, int24 tick) external returns (bool) {
        return state.write(time, tick);
    }

    function meanTick(uint32 now_, uint32 window) external view returns (int24) {
        return state.meanTick(now_, window);
    }

    function size() external view returns (uint256) {
        return state.size();
    }
}

/// @notice Plan 1A.1. Design: docs/design/contracts.md (MaltaHook storage).
contract TwapTest is Test {
    TwapHarness internal h;

    // Reference history: tick[i] is in force from time[i] until time[i + 1] (or now).
    uint32[] internal refTimes;
    int24[] internal refTicks;

    function setUp() public {
        h = new TwapHarness();
    }

    function test_initializeTwiceReverts() public {
        h.initialize(100, 5);
        vm.expectRevert(Twap.TwapAlreadyInitialized.selector);
        h.initialize(200, 5);
    }

    function test_writeBeforeInitializeReverts() public {
        vm.expectRevert(Twap.TwapNotInitialized.selector);
        h.write(100, 5);
    }

    function test_meanBeforeInitializeReverts() public {
        vm.expectRevert(Twap.TwapNotInitialized.selector);
        h.meanTick(100, 10);
    }

    function test_windowZeroReverts() public {
        h.initialize(100, 5);
        vm.expectRevert(Twap.TwapWindowZero.selector);
        h.meanTick(200, 0);
    }

    function test_sameTimestampWriteIsIgnoredButUpdatesTick() public {
        h.initialize(100, 0);
        assertTrue(h.write(200, 10));
        assertFalse(h.write(200, 50)); // same block: no new slot
        assertEq(h.size(), 2);
        // Tick 50 is in force from 200 on.
        assertEq(h.meanTick(300, 100), 50);
    }

    function test_constantTick() public {
        h.initialize(1000, -42);
        assertEq(h.meanTick(5000, 3000), -42);
    }

    function test_twoSegmentsMean() public {
        h.initialize(0, 100);
        h.write(100, 300);
        // [0,100) at 100 and [100,200) at 300 -> mean 200
        assertEq(h.meanTick(200, 200), 200);
        // [50,100) at 100, [100,150) at 300 -> mean 200
        assertEq(h.meanTick(150, 100), 200);
        // Window only inside the second segment
        assertEq(h.meanTick(200, 50), 300);
    }

    function test_negativeMeanRoundsDown() public {
        h.initialize(0, -1);
        h.write(10, 0);
        // (-1 * 10 + 0 * 10) / 20 = -0.5 -> -1
        assertEq(h.meanTick(20, 20), -1);
    }

    function test_windowBeforeOldestReverts() public {
        h.initialize(100, 0);
        vm.expectRevert(abi.encodeWithSelector(Twap.TwapWindowTooLong.selector, uint32(100), uint32(99)));
        h.meanTick(150, 51);
    }

    function test_ringWrapsAndForgetsOldest() public {
        h.initialize(0, 0);
        for (uint32 i = 1; i <= 100; ++i) {
            h.write(i * 10, int24(int32(i)));
        }
        assertEq(h.size(), 64);
        // Newest slot is t=1000; oldest kept is t=370 (100 - 64 + 1 = 37th write).
        // Window back to 370 works, 369 does not.
        h.meanTick(1000, 630);
        vm.expectRevert(abi.encodeWithSelector(Twap.TwapWindowTooLong.selector, uint32(370), uint32(369)));
        h.meanTick(1000, 631);
    }

    /// @dev Random history of up to 40 writes, compared against a brute-force integral.
    function testFuzz_meanMatchesReference(uint256 seed, uint8 stepsRaw, uint32 windowRaw) public {
        uint256 steps = bound(stepsRaw, 1, 40);
        uint32 t = 1000;
        int24 tick = int24(int256(bound(seed, 0, 1_774_544)) - 887_272);
        h.initialize(t, tick);
        refTimes.push(t);
        refTicks.push(tick);

        for (uint256 i = 0; i < steps; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            t += uint32(bound(seed, 1, 3600));
            tick = int24(int256(bound(seed >> 32, 0, 1_774_544)) - 887_272);
            h.write(t, tick);
            refTimes.push(t);
            refTicks.push(tick);
        }
        uint32 now_ = t + uint32(bound(seed >> 64, 0, 3600));
        uint32 window = uint32(bound(windowRaw, 1, now_ - refTimes[0]));

        assertEq(h.meanTick(now_, window), _referenceMean(now_, window));
    }

    function _referenceMean(uint32 now_, uint32 window) internal view returns (int24) {
        uint32 from = now_ - window;
        int256 area;
        for (uint256 i = 0; i < refTimes.length; ++i) {
            uint32 segStart = refTimes[i];
            uint32 segEnd = i + 1 < refTimes.length ? refTimes[i + 1] : now_;
            uint32 a = segStart > from ? segStart : from;
            uint32 b = segEnd < now_ ? segEnd : now_;
            if (b > a) area += int256(refTicks[i]) * int256(uint256(b - a));
        }
        int256 w = int256(uint256(window));
        int256 mean = area / w;
        if (area < 0 && area % w != 0) --mean;
        return int24(mean);
    }
}
