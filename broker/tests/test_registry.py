# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/tests/test_registry.py
import base64, datetime, hashlib, io, json, urllib.error, pytest
from keybroker.registry import EcrRegistry
from keybroker.cosignverify import SIG_ANNOTATION
from keybroker.errors import BrokerError

REPO = "123456789012.dkr.ecr.ap-northeast-1.amazonaws.com/eksntpm-demo"
DIGEST = "sha256:" + "a" * 64
PAYLOAD = b'{"critical":{}}'
LAYER = "sha256:" + hashlib.sha256(PAYLOAD).hexdigest()

class FakeEcr:
    def get_authorization_token(self):
        return {"authorizationData": [{"authorizationToken": base64.b64encode(b"AWS:pw").decode(),
                 "expiresAt": datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=12)}]}

class FakeOpener:
    def __init__(self, routes): self.routes, self.seen = routes, []
    def open(self, req, timeout=None):
        self.seen.append(req)
        body = self.routes.get(req.full_url)
        if isinstance(body, int):
            raise urllib.error.HTTPError(req.full_url, body, "err", {}, io.BytesIO(b""))
        return io.BytesIO(body)

def manifest(sig="c2ln"):
    return json.dumps({"layers": [{"digest": LAYER, "annotations": {SIG_ANNOTATION: sig}},
                                   {"digest": "sha256:" + "f"*64, "annotations": {}}]}).encode()

BASE = "https://123456789012.dkr.ecr.ap-northeast-1.amazonaws.com/v2/eksntpm-demo"

def test_returns_payload_and_signature():
    op = FakeOpener({f"{BASE}/manifests/sha256-{'a'*64}.sig": manifest(), f"{BASE}/blobs/{LAYER}": PAYLOAD})
    sigs = EcrRegistry(FakeEcr(), opener=op).cosign_signatures(REPO, DIGEST)
    assert sigs == [(PAYLOAD, "c2ln")]
    assert op.seen[0].unredirected_hdrs["Authorization"].startswith("Basic ")

def test_missing_sig_manifest_returns_empty():
    op = FakeOpener({f"{BASE}/manifests/sha256-{'a'*64}.sig": 404})
    assert EcrRegistry(FakeEcr(), opener=op).cosign_signatures(REPO, DIGEST) == []

def test_server_error_is_registry_error():
    op = FakeOpener({f"{BASE}/manifests/sha256-{'a'*64}.sig": 500})
    with pytest.raises(BrokerError) as e:
        EcrRegistry(FakeEcr(), opener=op).cosign_signatures(REPO, DIGEST)
    assert e.value.code == "registry-error"

def test_blob_digest_mismatch_is_registry_error():
    op = FakeOpener({f"{BASE}/manifests/sha256-{'a'*64}.sig": manifest(), f"{BASE}/blobs/{LAYER}": b"tampered"})
    with pytest.raises(BrokerError) as e:
        EcrRegistry(FakeEcr(), opener=op).cosign_signatures(REPO, DIGEST)
    assert e.value.code == "registry-error"

@pytest.mark.parametrize("repo", ["attacker.example/x", "123456789012.dkr.ecr.ap-northeast-1.amazonaws.com.attacker.example/x",
                                  "1.dkr.ecr.ap-northeast-1.amazonaws.com/x", "attacker.example:443/x"])
def test_non_ecr_host_returns_empty_without_request(repo):
    op = FakeOpener({})
    assert EcrRegistry(FakeEcr(), opener=op).cosign_signatures(repo, DIGEST) == []
    assert op.seen == []

def test_ecr_host_not_in_allowed_hosts_returns_empty_without_request():
    op = FakeOpener({})
    reg = EcrRegistry(FakeEcr(), opener=op, allowed_hosts={"999999999999.dkr.ecr.ap-northeast-1.amazonaws.com"})
    assert reg.cosign_signatures(REPO, DIGEST) == []
    assert op.seen == []

def test_allowed_host_still_works():
    op = FakeOpener({f"{BASE}/manifests/sha256-{'a'*64}.sig": manifest(), f"{BASE}/blobs/{LAYER}": PAYLOAD})
    reg = EcrRegistry(FakeEcr(), opener=op, allowed_hosts={REPO.split("/")[0]})
    assert reg.cosign_signatures(REPO, DIGEST) == [(PAYLOAD, "c2ln")]
