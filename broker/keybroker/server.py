# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/keybroker/server.py
"""key-broker: release a secret only to a container whose image carries a valid signature of your own key."""
import http.server, json, os, re, socketserver, sys, time
from . import attest as attest_mod, cosignverify, identify as identify_mod, release
from .errors import BrokerError
from .registry import EcrRegistry

# Convention-based names: one path segment, no "/" and (checked separately) no "..".
_NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")

class Broker:
    def __init__(self, secrets, pubkey, registry, kms, sm, attest_fn, identify=identify_mod, log=print,
                 secret_prefix=None):
        self.secrets, self.pubkey, self.registry = secrets or {}, pubkey, registry
        self.secret_prefix = secret_prefix or None
        self.kms, self.sm, self.attest_fn, self.identify, self.log = kms, sm, attest_fn, identify, log

    def secret_id_for(self, name: str) -> str:
        """Map a requested name to a Secrets Manager id, or raise 404. Runs before any caller/AWS work."""
        if name in self.secrets:
            return self.secrets[name]
        if self.secret_prefix and _NAME_RE.fullmatch(name) and ".." not in name:
            return self.secret_prefix + name
        raise BrokerError("unknown-secret", 404, name)

    def get_secret(self, pid: int, name: str, accepted_at: float = None) -> bytes:
        t0, rec = time.time(), {"pid": pid, "secret": name}
        try:
            secret_id = self.secret_id_for(name)
            if accepted_at is not None:
                # A process that started after the connection was accepted cannot be the connecting
                # peer: the pid was reused (1s tolerance for clock-tick rounding of start time).
                start = self.identify.process_start_time(pid)
                if start > accepted_at + 1.0:
                    raise BrokerError("unknown-caller", 403, "caller pid was reused after connect")
            cid = self.identify.container_id_of_pid(pid); rec["container"] = cid[:12]
            img = self.identify.image_of_container(cid); rec["image"] = f"{img.repo}@{img.digest}"
            if self.identify.container_id_of_pid(pid) != cid:
                raise BrokerError("unknown-caller", 403, "caller pid changed container during lookup")
            if accepted_at is not None and self.identify.process_start_time(pid) != start:
                raise BrokerError("unknown-caller", 403, "caller pid was reused during lookup")
            app = cosignverify.verify_any(self.registry.cosign_signatures(img.repo, img.digest),
                                          self.pubkey, img.repo, img.digest)
            rec["app"] = app
            ct = self.sm.get_secret_value(SecretId=secret_id)["SecretBinary"]
            key, der = release.new_ephemeral_key()
            out = release.decrypt_for_recipient(self.kms, ct, app, self.attest_fn(der), key)
            rec.update(result="allow")
            return out
        except BrokerError as e:
            rec.update(result="deny", reason=e.code, detail=e.detail); raise
        except Exception as e:  # never leak a stack trace to the caller
            rec.update(result="deny", reason="internal", detail=repr(e))
            raise BrokerError("internal", 500, repr(e))
        finally:
            rec.update(ts=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), ms=int((time.time() - t0) * 1000))
            self.log(json.dumps(rec, ensure_ascii=False))

class UnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

def make_server(sock_path: str, broker: Broker) -> UnixHTTPServer:
    class Handler(http.server.BaseHTTPRequestHandler):
        timeout = 5  # seconds; a client must not be able to hold the connection open and choose the moment
        def setup(self):
            super().setup()
            # Bind the caller identity at accept time, before reading the request.
            self.accepted_at = time.time()
            try:
                self.peer = identify_mod.peer_pid(self.request)
            except Exception:
                self.peer = None
        def address_string(self): return "uds"
        def log_message(self, *a): pass
        def _send(self, status, body: bytes, ctype):
            self.send_response(status); self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        def do_GET(self):
            if self.path == "/healthz":
                return self._send(200, b"ok", "text/plain")
            if not self.path.startswith("/v1/secrets/"):
                return self._send(404, b'{"reason":"not-found"}', "application/json")
            try:
                if self.peer is None:
                    raise BrokerError("unknown-caller", 403, "cannot read peer credentials")
                body = broker.get_secret(self.peer, self.path[len("/v1/secrets/"):], accepted_at=self.accepted_at)
                self._send(200, body, "application/octet-stream")
            except BrokerError as e:
                self._send(e.status, json.dumps({"reason": e.code, "detail": e.detail}).encode(), "application/json")
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    srv = UnixHTTPServer(sock_path, Handler)
    os.chmod(sock_path, 0o666)
    return srv

def main():
    import boto3
    region = os.environ["AWS_REGION"]
    with open(os.environ["KB_CONFIG"]) as f:
        cfg = json.load(f)
    secrets, secret_prefix = cfg.get("secrets") or {}, cfg.get("secret_prefix") or None
    with open(os.environ.get("KB_PUBKEY", "/etc/key-broker/cosign.pub"), "rb") as f:
        pubkey = cosignverify.load_public_key(f.read())
    lock = os.environ.get("KB_LOCK", "/run/key-broker/tpm.lock")
    scrub = os.environ.get("KB_SCRUB", "/opt/key-broker/tpm-scrub.sh")
    hosts = os.environ.get("KB_REGISTRY_HOSTS")
    allowed = {h.strip() for h in hosts.split(",") if h.strip()} if hosts else None
    broker = Broker(secrets, pubkey, EcrRegistry(boto3.client("ecr", region_name=region), allowed_hosts=allowed),
                    boto3.client("kms", region_name=region), boto3.client("secretsmanager", region_name=region),
                    attest_fn=lambda der: attest_mod.attest(der, lock, scrub),
                    log=lambda line: print(line, flush=True), secret_prefix=secret_prefix)
    sock = os.environ.get("KB_SOCKET", "/run/key-broker/sock/broker.sock")
    os.makedirs(os.path.dirname(sock), exist_ok=True)
    print(json.dumps({"event": "start", "socket": sock, "secrets": sorted(secrets),
                      "secret_prefix": secret_prefix}), flush=True)
    make_server(sock, broker).serve_forever()

if __name__ == "__main__":
    sys.exit(main())
