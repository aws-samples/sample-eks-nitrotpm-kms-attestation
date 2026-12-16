# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/keybroker/cosignverify.py
"""Verify cosign 'simple signing' signatures (cosign v2 .sig format) against a pinned public key."""
import base64, binascii, json, re
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from .errors import BrokerError

SIG_ANNOTATION = "dev.cosignproject.cosign/signature"
_APP = re.compile(r"[a-z0-9][a-z0-9-]{0,62}")

def load_public_key(pem: bytes):
    key = serialization.load_pem_public_key(pem)
    if not isinstance(key, ec.EllipticCurvePublicKey):
        raise ValueError("cosign public key must be ECDSA")
    return key

def verify_signature(payload: bytes, sig_b64: str, pubkey, repo: str, digest: str) -> str:
    try:
        pubkey.verify(base64.b64decode(sig_b64), payload, ec.ECDSA(hashes.SHA256()))
        doc = json.loads(payload)
    except (InvalidSignature, ValueError, binascii.Error) as e:
        raise BrokerError("bad-signature", 403, f"signature does not verify: {type(e).__name__}")
    crit = doc.get("critical") or {}
    if (crit.get("image") or {}).get("docker-manifest-digest") != digest:
        raise BrokerError("bad-signature", 403, "signed digest differs from running image")
    if (crit.get("identity") or {}).get("docker-reference") != repo:
        raise BrokerError("bad-signature", 403, "signed repository differs from running image")
    app = (doc.get("optional") or {}).get("app")
    if not isinstance(app, str) or not _APP.fullmatch(app):
        raise BrokerError("bad-signature", 403, "signature has no valid app annotation")
    return app

def verify_any(sigs, pubkey, repo: str, digest: str) -> str:
    if not sigs:
        raise BrokerError("unsigned", 403, f"no cosign signature for {repo}@{digest}")
    last = None
    apps = set()
    for payload, sig in sigs:
        try:
            apps.add(verify_signature(payload, sig, pubkey, repo, digest))
        except BrokerError as e:
            last = e
    if len(apps) > 1:  # several valid signatures disagree on app: refuse rather than pick one
        raise BrokerError("bad-signature", 403, f"valid signatures carry conflicting app values: {sorted(apps)}")
    if apps:
        return apps.pop()
    raise BrokerError("bad-signature", 403, f"{len(sigs)} signature(s), none valid: {last.detail}")
