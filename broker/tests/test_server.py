# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/tests/test_server.py
import http.client, json, socket, threading, pytest
from types import SimpleNamespace
from keybroker import server, release
from keybroker.errors import BrokerError
from keybroker.identify import ImageRef

# name prefix of Secrets Manager ids (a name, not a secret)
PFX = "pfx/p2-"

IMG = ImageRef("r.example/demo", "sha256:" + "a"*64)

def fake_identify(cids, starts=None):
    it, st = iter(cids), iter(starts) if starts is not None else None
    return SimpleNamespace(container_id_of_pid=lambda pid: next(it), image_of_container=lambda cid: IMG,
                           process_start_time=lambda pid: next(st) if st is not None else 1000.0)

class Reg:
    def __init__(self, sigs): self.sigs = sigs
    def cosign_signatures(self, repo, digest): return self.sigs

class Sm:
    def get_secret_value(self, SecretId): return {"SecretBinary": b"CT:" + SecretId.encode()}

def make(monkeypatch, cids=("c1", "c1"), sigs=((b"p", "s"),), app="wallet", decrypt=None, starts=None,
         secrets=None, secret_prefix=None, sm=None, identify=None):
    monkeypatch.setattr(server.cosignverify, "verify_any", lambda s, k, r, d: app if s else (_ for _ in ()).throw(BrokerError("unsigned", 403)))
    monkeypatch.setattr(server.release, "decrypt_for_recipient", decrypt or (lambda kms, ct, a, doc, key: b"PLAIN(" + ct + b"," + a.encode() + b")"))
    logs = []
    b = server.Broker({"wallet": "eksntpm/wallet"} if secrets is None else secrets, pubkey=None,
                      registry=Reg(list(sigs)), kms=None, sm=sm or Sm(), attest_fn=lambda der: b"DOC",
                      identify=identify or fake_identify(cids, starts), log=logs.append,
                      secret_prefix=secret_prefix)
    return b, logs

def test_explicit_map_wins_over_prefix(monkeypatch):
    b, _ = make(monkeypatch, secret_prefix=PFX)
    assert b.get_secret(42, "wallet") == b"PLAIN(CT:eksntpm/wallet,wallet)"

def test_prefix_lookup(monkeypatch):
    b, logs = make(monkeypatch, secrets={}, secret_prefix=PFX)
    assert b.get_secret(42, "web.v1_x-2") == b"PLAIN(CT:pfx/p2-web.v1_x-2,wallet)"
    assert json.loads(logs[-1])["result"] == "allow"

class NoCall:
    def __getattr__(self, n): raise AssertionError(f"must not be called: {n}")

@pytest.mark.parametrize("name", ["../x", "a/b", "", "a" * 129, "a..b", "..", ".x", "-x", "a b", "a%2Fb"])
def test_invalid_names_rejected_before_any_lookup(monkeypatch, name):
    b, logs = make(monkeypatch, secrets={}, secret_prefix=PFX, sm=NoCall(), identify=NoCall())
    with pytest.raises(BrokerError) as e: b.get_secret(42, name, accepted_at=1000.0)
    assert (e.value.code, e.value.status) == ("unknown-secret", 404)
    assert json.loads(logs[-1])["reason"] == "unknown-secret"

def test_128_char_name_ok(monkeypatch):
    b, _ = make(monkeypatch, secrets={}, secret_prefix=PFX)
    assert b.get_secret(42, "a" * 128) == b"PLAIN(CT:pfx/p2-" + b"a" * 128 + b",wallet)"

def test_no_prefix_unknown_name_404(monkeypatch):
    b, _ = make(monkeypatch, sm=NoCall(), identify=NoCall())
    with pytest.raises(BrokerError) as e: b.get_secret(42, "web")
    assert (e.value.code, e.value.status) == ("unknown-secret", 404)

def test_get_secret_happy_path(monkeypatch):
    b, logs = make(monkeypatch)
    assert b.get_secret(42, "wallet") == b"PLAIN(CT:eksntpm/wallet,wallet)"
    rec = json.loads(logs[-1])
    assert rec["result"] == "allow" and rec["app"] == "wallet" and "PLAIN" not in logs[-1]

def test_unknown_secret(monkeypatch):
    b, _ = make(monkeypatch)
    with pytest.raises(BrokerError) as e: b.get_secret(42, "nope")
    assert (e.value.code, e.value.status) == ("unknown-secret", 404)

def test_pid_reuse_detected(monkeypatch):
    b, _ = make(monkeypatch, cids=("c1", "c2"))
    with pytest.raises(BrokerError) as e: b.get_secret(42, "wallet")
    assert e.value.code == "unknown-caller"

def test_unsigned(monkeypatch):
    b, logs = make(monkeypatch, sigs=())
    with pytest.raises(BrokerError) as e: b.get_secret(42, "wallet")
    assert e.value.code == "unsigned" and json.loads(logs[-1])["reason"] == "unsigned"

def test_unexpected_exception_is_internal(monkeypatch):
    def boom(*a): raise RuntimeError("x")
    b, _ = make(monkeypatch, decrypt=boom)
    with pytest.raises(BrokerError) as e: b.get_secret(42, "wallet")
    assert (e.value.code, e.value.status) == ("internal", 500)

def test_accepted_at_ok(monkeypatch):
    b, logs = make(monkeypatch, starts=(1000.0, 1000.0))
    assert b.get_secret(42, "wallet", accepted_at=1000.5) == b"PLAIN(CT:eksntpm/wallet,wallet)"

def test_start_time_after_accept_rejected(monkeypatch):
    b, logs = make(monkeypatch, starts=(2000.0, 2000.0))
    with pytest.raises(BrokerError) as e: b.get_secret(42, "wallet", accepted_at=1000.0)
    assert (e.value.code, e.value.status) == ("unknown-caller", 403)
    assert json.loads(logs[-1])["reason"] == "unknown-caller"

def test_start_time_changed_between_reads_rejected(monkeypatch):
    b, _ = make(monkeypatch, starts=(900.0, 950.0))
    with pytest.raises(BrokerError) as e: b.get_secret(42, "wallet", accepted_at=1000.0)
    assert (e.value.code, e.value.status) == ("unknown-caller", 403)

class UdsConn(http.client.HTTPConnection):
    def __init__(self, path): super().__init__("localhost"); self.path = path
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(self.path)

def test_http_over_uds(monkeypatch, tmp_path):
    b, _ = make(monkeypatch)
    peer_calls, calls = [], []
    monkeypatch.setattr(server.identify_mod, "peer_pid", lambda conn: peer_calls.append(conn) or 42)
    real = b.get_secret
    b.get_secret = lambda pid, name, accepted_at=None: calls.append((pid, accepted_at)) or real(pid, name, accepted_at)
    sock = str(tmp_path / "b.sock")
    srv = server.make_server(sock, b); threading.Thread(target=srv.serve_forever, daemon=True).start()
    assert srv.RequestHandlerClass.timeout == 5
    try:
        for path, status, body in [("/healthz", 200, b"ok"),
                                   ("/v1/secrets/wallet", 200, b"PLAIN(CT:eksntpm/wallet,wallet)")]:
            c = UdsConn(sock); c.request("GET", path); r = c.getresponse()
            assert (r.status, r.read()) == (status, body)
        c = UdsConn(sock); c.request("GET", "/v1/secrets/nope"); r = c.getresponse()
        assert r.status == 404 and json.loads(r.read())["reason"] == "unknown-secret"
        assert len(peer_calls) == 3  # once per connection, at accept time (setup)
        assert [p for p, _ in calls] == [42, 42] and all(isinstance(a, float) for _, a in calls)
    finally:
        srv.shutdown(); srv.server_close()
