# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/keybroker/registry.py
"""Minimal ECR (OCI distribution v2) client: fetch cosign .sig manifests and payload blobs."""
import datetime, hashlib, json, re, urllib.error, urllib.request
from .cosignverify import SIG_ANNOTATION
from .errors import BrokerError

_ACCEPT = ", ".join(["application/vnd.oci.image.manifest.v1+json",
                     "application/vnd.docker.distribution.manifest.v2+json"])

# The ECR token is only ever sent to a private ECR registry host (never to a host a pod names).
_ECR_HOST = re.compile(r"^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com$")

class EcrRegistry:
    def __init__(self, ecr_client, opener=None, allowed_hosts=None):
        self._ecr, self._opener = ecr_client, opener or urllib.request.build_opener()
        self._allowed = set(allowed_hosts) if allowed_hosts is not None else None
        self._token, self._exp = None, datetime.datetime.min.replace(tzinfo=datetime.timezone.utc)

    def _auth(self) -> str:
        # ECR auth token is cached until 5 minutes before it expires.
        now = datetime.datetime.now(datetime.timezone.utc)
        if self._token is None or now >= self._exp - datetime.timedelta(minutes=5):
            d = self._ecr.get_authorization_token()["authorizationData"][0]
            self._token, self._exp = d["authorizationToken"], d["expiresAt"]
        return "Basic " + self._token

    def _get(self, url: str, accept: str = None) -> bytes:
        req = urllib.request.Request(url)
        # Unredirected: blob GETs redirect to a presigned S3 URL that rejects a second auth mechanism.
        req.add_unredirected_header("Authorization", self._auth())
        if accept:
            req.add_header("Accept", accept)
        with self._opener.open(req, timeout=10) as r:
            return r.read()

    def cosign_signatures(self, repo: str, digest: str):
        host, _, name = repo.partition("/")
        if not _ECR_HOST.fullmatch(host) or (self._allowed is not None and host not in self._allowed):
            return []  # not an allowed ECR host: no request, no token -> verify_any reports unsigned
        base = f"https://{host}/v2/{name}"
        try:
            # cosign stores signatures under the tag "sha256-<hex>.sig".
            m = json.loads(self._get(f"{base}/manifests/{digest.replace(':', '-')}.sig", _ACCEPT))
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return []
            raise BrokerError("registry-error", 502, f"sig manifest HTTP {e.code}")
        except (urllib.error.URLError, OSError, ValueError) as e:
            raise BrokerError("registry-error", 502, f"sig manifest: {e}")
        out = []
        for layer in m.get("layers", []):
            sig = (layer.get("annotations") or {}).get(SIG_ANNOTATION)
            if not sig:
                continue
            try:
                blob = self._get(f"{base}/blobs/{layer['digest']}")
            except (urllib.error.URLError, OSError) as e:
                raise BrokerError("registry-error", 502, f"blob {layer['digest']}: {e}")
            if "sha256:" + hashlib.sha256(blob).hexdigest() != layer["digest"]:
                raise BrokerError("registry-error", 502, f"blob {layer['digest']} content digest mismatch")
            out.append((blob, sig))
        return out
