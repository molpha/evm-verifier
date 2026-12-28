// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.31;

import {IVerifier} from "../interfaces/IVerifier.sol";
import {LibSchnorr} from "../libs/LibSchnorr.sol";
import {LibSecp256k1} from "../libs/LibSecp256k1.sol";

/// @title MolphaSigLib
/// @notice Stateless Schnorr signing helpers for tests: deterministic keys, aggregate signing, and
///         the attestation builder behind `MolphaTestSigner`.
/// @dev Test-only. Never deploy this against real keys — the nonce is deterministic and public.
///
///      Uses no cheatcodes, so it does not depend on forge-std and works from any contract.
///      Pinned to `^0.8.31` because it reaches into `LibSecp256k1`; consumers on older compilers
///      should use `MockVerifier` instead.
///
///      The message encoding below intentionally RE-IMPLEMENTS the wire format
///      rather than delegating to `VerifierLib`. That independence is what makes
///      `test/integration/MessageFormatSpec.t.sol` an actual check instead of a tautology.
///      Keep them in sync with `docs/message-format.md`, not with `VerifierLib`.
library MolphaSigLib {
    using LibSecp256k1 for LibSecp256k1.Point;

    error CouldNotProduceSignature();
    error NotEnoughNodes();

    bytes32 internal constant MESSAGE_PREFIX = keccak256("MOLPHA_MESSAGE_V2");

    /// @notice Deterministic test private key number `n`.
    /// @dev The domain string and the `% (Q-1) + 1` reduction are load-bearing: the vectors shared with
    ///      the Rust and Cairo verifiers are signed with these keys.
    function testSecret(uint256 n) internal pure returns (uint256) {
        return (uint256(keccak256(abi.encodePacked("MOLPHA_VERIFIER_TEST_KEY", n))) % (LibSecp256k1.Q() - 1)) + 1;
    }

    /// @notice Produce `(signature, commitment)` for `pubKey` / `privateKey` / `message`.
    /// @param privateKey Discrete log of `pubKey` on secp256k1: `[privateKey]G == pubKey`.
    /// @param nonceSalt Varies the deterministic nonce search if the first attempts fail rare edge cases.
    function sign(LibSecp256k1.Point memory pubKey, uint256 privateKey, bytes32 digest, uint256 nonceSalt)
        internal
        view
        returns (bytes32 signature, address commitment)
    {
        uint256 q = LibSecp256k1.Q();
        uint256 k;
        LibSecp256k1.Point memory r;
        uint256 e;
        uint256 s;

        for (uint256 attempt; attempt < 128; ++attempt) {
            k =
                (uint256(
                            keccak256(
                                abi.encodePacked("SCHNORR_TEST_NONCE", nonceSalt, attempt, digest, pubKey.x, pubKey.y)
                            )
                        )
                        % (q - 1)) + 1;

            r = LibSecp256k1.mulAffine(LibSecp256k1.G(), k);
            commitment = r.toAddress();
            if (commitment == address(0)) continue;

            e = uint256(keccak256(abi.encodePacked(pubKey.x, uint8(pubKey.yParity()), digest, commitment))) % q;

            s = addmod(k, mulmod(e, privateKey, q), q);
            if (s == 0) continue;

            signature = bytes32(s);
            if (uint256(signature) >= q) continue;

            if (LibSchnorr.verifySignature(pubKey, digest, signature, commitment)) {
                return (signature, commitment);
            }
        }
        revert CouldNotProduceSignature();
    }

    /// @notice The public key of `secret`.
    function publicKey(uint256 secret) internal view returns (LibSecp256k1.Point memory) {
        return LibSecp256k1.mulAffine(LibSecp256k1.G(), secret);
    }

    /// @notice The digest the aggregate signature is produced over.
    function message(IVerifier.AttestationPayload memory payload, uint64 nodeBitmap, uint32 providerKeyId)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(
            abi.encodePacked(
                MESSAGE_PREFIX,
                payload.value,
                payload.sourceId,
                payload.registryVersion,
                payload.signaturesRequired,
                payload.timestamp,
                nodeBitmap,
                providerKeyId
            )
        );
    }

    /// @notice Sign `payload` and package the attestation.
    /// @dev The aggregate key is the sum of the signers' keys, so its secret is the sum of theirs.
    /// @param aggregateSecret The signers' secrets added up mod Q. Pass another set's sum to build an
    ///        attestation whose signature does not match the signers it names.
    function attest(
        IVerifier.AttestationPayload memory payload,
        uint64 nodeBitmap,
        uint32 providerKeyId,
        uint256 aggregateSecret
    ) internal view returns (IVerifier.Attestation memory) {
        (bytes32 signature, address commitment) = sign(
            publicKey(aggregateSecret), aggregateSecret, message(payload, nodeBitmap, providerKeyId), 0
        );
        return IVerifier.Attestation({
            payload: payload,
            signature: IVerifier.SchnorrSignature({
                signature: signature, commitment: commitment, nodeBitmap: nodeBitmap, providerKeyId: providerKeyId
            })
        });
    }

    /// @notice The lowest `count` set bits of `bitmap`.
    function lowestBits(uint64 bitmap, uint256 count) internal pure returns (uint64 picked) {
        for (; count != 0; --count) {
            if (bitmap == 0) revert NotEnoughNodes();
            uint64 rest = bitmap & (bitmap - 1);
            picked |= bitmap ^ rest;
            bitmap = rest;
        }
    }
}
