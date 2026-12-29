// SPDX-License-Identifier: MIT
pragma solidity ^0.8.31;

import {Test} from "forge-std/Test.sol";

import {LibSecp256k1} from "../../src/libs/LibSecp256k1.sol";

contract LibSecp256k1Test is Test {
    using LibSecp256k1 for LibSecp256k1.Point;

    function _secret(uint256 slot) internal pure returns (uint256) {
        return (uint256(keccak256(abi.encodePacked("MOLPHA_SECP_TEST_KEY", slot))) % (LibSecp256k1.Q() - 1)) + 1;
    }

    function _assertPointEq(LibSecp256k1.Point memory actual, LibSecp256k1.Point memory expected, string memory tag)
        internal
        pure
    {
        assertEq(actual.x, expected.x, string.concat(tag, ": x"));
        assertEq(actual.y, expected.y, string.concat(tag, ": y"));
    }

    // ---------------------------------------------------------------------
    // Curve constants and predicates
    // ---------------------------------------------------------------------

    function test_generatorIsOnCurveAndHasEvenParity() public pure {
        LibSecp256k1.Point memory g = LibSecp256k1.G();
        assertTrue(g.isOnCurve(), "G must satisfy y^2 = x^3 + 7");
        assertEq(g.yParity(), 0, "Gy is even, which the ecrecover trick relies on");
        assertFalse(g.isZeroPoint());
    }

    function test_zeroPointIsRecognisedAndOffCurve() public pure {
        LibSecp256k1.Point memory zero = LibSecp256k1.ZERO_POINT();
        assertTrue(zero.isZeroPoint());
        assertFalse(zero.isOnCurve(), "(0,0) does not satisfy the curve equation");
    }

    /// @dev `isZeroPoint` is an OR over both coordinates, so a half-zero point is not the sentinel.
    function test_isZeroPoint_requiresBothCoordinatesZero() public pure {
        assertFalse(LibSecp256k1.Point({x: 1, y: 0}).isZeroPoint());
        assertFalse(LibSecp256k1.Point({x: 0, y: 1}).isZeroPoint());
    }

    function test_isOnCurve_rejectsAnArbitraryOffCurvePoint() public pure {
        assertFalse(LibSecp256k1.Point({x: 1, y: 1}).isOnCurve());
    }

    function testFuzz_yParity_matchesLowBit(uint128 slotSeed) public view {
        LibSecp256k1.Point memory p = LibSecp256k1.mulAffine(LibSecp256k1.G(), _secret(slotSeed));
        assertEq(p.yParity(), p.y & 1);
    }

    // ---------------------------------------------------------------------
    // Point arithmetic
    // ---------------------------------------------------------------------

    function test_mulAffine_returnsTheZeroPointForDegenerateInputs() public view {
        _assertPointEq(LibSecp256k1.mulAffine(LibSecp256k1.G(), 0), LibSecp256k1.ZERO_POINT(), "scalar 0");
        _assertPointEq(LibSecp256k1.mulAffine(LibSecp256k1.ZERO_POINT(), 5), LibSecp256k1.ZERO_POINT(), "zero point");
    }

    function test_mulAffine_byOneIsTheIdentity() public view {
        _assertPointEq(LibSecp256k1.mulAffine(LibSecp256k1.G(), 1), LibSecp256k1.G(), "1 * G");
    }

    /// @dev Doubling has its own formula; it must agree with the scalar ladder.
    function test_jacobianDouble_matchesScalarMultiplicationByTwo() public view {
        LibSecp256k1.JacobianPoint memory j = LibSecp256k1.G().toJacobian();
        LibSecp256k1.jacobianDouble(j);

        _assertPointEq(LibSecp256k1.toAffine(j), LibSecp256k1.mulAffine(LibSecp256k1.G(), 2), "2 * G");
    }

    /// @dev z = 0 is the Jacobian point at infinity; doubling it must leave it untouched rather
    ///      than divide through by zero.
    function test_jacobianDouble_leavesThePointAtInfinityUnchanged() public pure {
        LibSecp256k1.JacobianPoint memory infinity = LibSecp256k1.JacobianPoint({x: 7, y: 9, z: 0});
        LibSecp256k1.jacobianDouble(infinity);

        assertEq(infinity.x, 7);
        assertEq(infinity.y, 9);
        assertEq(infinity.z, 0);
    }

    function test_toJacobian_liftsWithUnitZ() public pure {
        LibSecp256k1.JacobianPoint memory j = LibSecp256k1.G().toJacobian();
        assertEq(j.x, LibSecp256k1.G().x);
        assertEq(j.y, LibSecp256k1.G().y);
        assertEq(j.z, 1, "an affine point lifts to z = 1");
    }

    /// @dev z == 1 short-circuits the modular inversion; the coordinates must pass through as-is.
    function test_toAffineModexpXYZ_shortCircuitsForUnitZ() public view {
        LibSecp256k1.Point memory result = LibSecp256k1.toAffineModexpXYZ(123, 456, 1);
        assertEq(result.x, 123);
        assertEq(result.y, 456);
    }

    /// @dev The aggregate public key is a sum of member keys, so point addition has to be the
    ///      homomorphic image of scalar addition. `VerifierLib.aggregatePubKey` inlines this same
    ///      formula, which makes the property the backbone of aggregate verification.
    function testFuzz_pointAdditionIsHomomorphicOverScalarAddition(uint128 slotA, uint128 slotB) public view {
        uint256 a = _secret(slotA);
        uint256 b = _secret(uint256(slotB) + 1e18); // keep the two scalars distinct
        vm.assume(a != b);

        LibSecp256k1.Point memory pa = LibSecp256k1.mulAffine(LibSecp256k1.G(), a);
        LibSecp256k1.Point memory pb = LibSecp256k1.mulAffine(LibSecp256k1.G(), b);

        (uint256 x, uint256 y, uint256 z) = LibSecp256k1.addAffinePointToXYZ(pa.x, pa.y, 1, pb.x, pb.y);
        LibSecp256k1.Point memory sum = LibSecp256k1.toAffineModexpXYZ(x, y, z);

        LibSecp256k1.Point memory expected = LibSecp256k1.mulAffine(LibSecp256k1.G(), addmod(a, b, LibSecp256k1.Q()));

        _assertPointEq(sum, expected, "(a + b) * G");
        assertTrue(sum.isOnCurve(), "the sum stays on the curve");
    }

    /// @dev The struct wrapper must produce the same result as the scalar form it delegates to.
    function test_addAffinePoint_matchesTheScalarForm() public view {
        LibSecp256k1.Point memory pa = LibSecp256k1.mulAffine(LibSecp256k1.G(), _secret(1));
        LibSecp256k1.Point memory pb = LibSecp256k1.mulAffine(LibSecp256k1.G(), _secret(2));

        LibSecp256k1.JacobianPoint memory acc = pa.toJacobian();
        LibSecp256k1.addAffinePoint(acc, pb);

        (uint256 x, uint256 y, uint256 z) = LibSecp256k1.addAffinePointToXYZ(pa.x, pa.y, 1, pb.x, pb.y);

        _assertPointEq(LibSecp256k1.toAffine(acc), LibSecp256k1.toAffineModexpXYZ(x, y, z), "struct vs scalar form");
    }

    /// @dev Node identity is `keccak256(x || y)` truncated to 20 bytes; distinct keys must not
    ///      collide into one registry slot.
    function test_toAddress_distinguishesDistinctKeys() public view {
        address a = LibSecp256k1.mulAffine(LibSecp256k1.G(), _secret(1)).toAddress();
        address b = LibSecp256k1.mulAffine(LibSecp256k1.G(), _secret(2)).toAddress();

        assertTrue(a != b);
        assertTrue(a != address(0));
    }
}
