# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/tests/test_cosignverify.py
import base64, json, pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from keybroker import cosignverify as cv
from keybroker.errors import BrokerError

REPO = "1.dkr.ecr.ap-northeast-1.amazonaws.com/eksntpm-demo"
DIGEST = "sha256:" + "a" * 64

def keypair():
    k = ec.generate_private_key(ec.SECP256R1())
    pem = k.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
    return k, cv.load_public_key(pem)

def payload(repo=REPO, digest=DIGEST, app="wallet"):
    doc = {"critical": {"identity": {"docker-reference": repo},
                        "image": {"docker-manifest-digest": digest},
                        "type": "cosign container image signature"},
           "optional": ({"app": app} if app is not None else None)}
    return json.dumps(doc).encode()

def sign(k, p):
    return base64.b64encode(k.sign(p, ec.ECDSA(hashes.SHA256()))).decode()

def test_valid_signature_returns_app():
    k, pub = keypair(); p = payload()
    assert cv.verify_signature(p, sign(k, p), pub, REPO, DIGEST) == "wallet"

@pytest.mark.parametrize("p_kwargs", [{"digest": "sha256:" + "b"*64}, {"repo": REPO + "-other"}, {"app": None}, {"app": "Bad App!"}])
def test_payload_mismatch_is_bad_signature(p_kwargs):
    k, pub = keypair(); p = payload(**p_kwargs)
    with pytest.raises(BrokerError) as e:
        cv.verify_signature(p, sign(k, p), pub, REPO, DIGEST)
    assert e.value.code == "bad-signature"

def test_wrong_key_is_bad_signature():
    k, _ = keypair(); _, other_pub = keypair(); p = payload()
    with pytest.raises(BrokerError) as e:
        cv.verify_signature(p, sign(k, p), other_pub, REPO, DIGEST)
    assert e.value.code == "bad-signature"

def test_tampered_payload_is_bad_signature():
    k, pub = keypair(); p = payload(); s = sign(k, p)
    with pytest.raises(BrokerError):
        cv.verify_signature(payload(app="admin"), s, pub, REPO, DIGEST)

def test_verify_any_empty_is_unsigned():
    _, pub = keypair()
    with pytest.raises(BrokerError) as e:
        cv.verify_any([], pub, REPO, DIGEST)
    assert e.value.code == "unsigned"

def test_verify_any_picks_the_valid_one():
    k, pub = keypair(); other, _ = keypair(); p = payload()
    assert cv.verify_any([(p, sign(other, p)), (p, sign(k, p))], pub, REPO, DIGEST) == "wallet"

def test_verify_any_conflicting_apps_is_bad_signature():
    k, pub = keypair(); pw, pa = payload(app="wallet"), payload(app="web")
    with pytest.raises(BrokerError) as e:
        cv.verify_any([(pw, sign(k, pw)), (pa, sign(k, pa))], pub, REPO, DIGEST)
    assert e.value.code == "bad-signature"

def test_verify_any_same_app_twice_is_ok():
    k, pub = keypair(); p = payload()
    assert cv.verify_any([(p, sign(k, p)), (p, sign(k, p))], pub, REPO, DIGEST) == "wallet"

import pathlib
DATA = pathlib.Path(__file__).parent / "data"

# tests/data mirrors a real cosign v2.6.5 payload captured from a test run (byte-for-byte the same JSON layout),
# with the account ID replaced by 123456789012 and re-signed by a throwaway P-256 key (private key discarded).
@pytest.mark.skipif(not (DATA / "wallet-payload.json").exists(), reason="fixture missing")
def test_real_cosign_payload():
    payload = (DATA / "wallet-payload.json").read_bytes()
    doc = json.loads(payload)
    repo = doc["critical"]["identity"]["docker-reference"]
    digest = doc["critical"]["image"]["docker-manifest-digest"]
    pub = cv.load_public_key((DATA / "wallet-cosign.pub").read_bytes())
    assert cv.verify_signature(payload, (DATA / "wallet-payload.sig").read_text().strip(), pub, repo, digest) == "wallet"
    assert "@" not in repo and ":" not in repo.split("/")[-1]   # docker-reference is the bare repository
