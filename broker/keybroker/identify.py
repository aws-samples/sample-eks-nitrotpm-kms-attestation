# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/keybroker/identify.py
"""Who is calling: UDS peer PID -> container ID (cgroup) -> image repo@digest (CRI)."""
import json, os, re, socket, struct, subprocess
from dataclasses import dataclass
from .errors import BrokerError

_CID = re.compile(r"(?:cri-containerd-|/)([0-9a-f]{64})(?:\.scope)?\s*$")

@dataclass(frozen=True)
class ImageRef:
    repo: str
    digest: str

def container_id_from_cgroup(text: str):
    for line in text.splitlines():
        m = _CID.search(line.split(":", 2)[-1])
        if m:
            return m.group(1)
    return None

def container_id_of_pid(pid: int, proc_root: str = "/proc") -> str:
    try:
        with open(os.path.join(proc_root, str(pid), "cgroup")) as f:
            cid = container_id_from_cgroup(f.read())
    except OSError as e:
        raise BrokerError("unknown-caller", 403, f"cannot read cgroup of pid {pid}: {e}")
    if not cid:
        raise BrokerError("unknown-caller", 403, f"pid {pid} is not in a container")
    return cid

def process_start_time(pid: int, proc_root: str = "/proc") -> float:
    """Start time of pid as UNIX epoch seconds: /proc/<pid>/stat field 22 (ticks since boot) + btime."""
    try:
        with open(os.path.join(proc_root, str(pid), "stat")) as f:
            stat = f.read()
        # comm (field 2) may contain spaces and ')': parse only what follows the last ')'.
        fields = stat[stat.rindex(")") + 1:].split()
        ticks = int(fields[22 - 3])  # fields[0] is field 3 (state)
        with open(os.path.join(proc_root, "stat")) as f:
            btime = next(int(l.split()[1]) for l in f if l.startswith("btime "))
        return btime + ticks / os.sysconf("SC_CLK_TCK")
    except (OSError, ValueError, IndexError, StopIteration) as e:
        raise BrokerError("unknown-caller", 403, f"cannot read start time of pid {pid}: {e!r}")

def peer_pid(conn: socket.socket) -> int:
    pid, _uid, _gid = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))
    return pid

def _crictl_json(run, crictl, *args):
    r = run([crictl, *args[:1], "-o", "json", *args[1:]], capture_output=True, text=True, timeout=10)
    if r.returncode != 0 or not r.stdout:
        raise BrokerError("unknown-caller", 403, f"crictl {args[0]} failed: {r.stderr.strip()[:200]}")
    return json.loads(r.stdout)

def _repo_of(image: str) -> str:
    image = image.split("@", 1)[0]
    head, _, tail = image.rpartition(":")
    return head if head and "/" not in tail else image

def image_of_container(cid: str, run=subprocess.run, crictl: str = "crictl") -> ImageRef:
    st = _crictl_json(run, crictl, "inspect", cid)["status"]
    ref = st.get("imageRef", "")
    if "@sha256:" in ref:
        repo, digest = ref.split("@", 1)
        return ImageRef(repo, digest)
    want = _repo_of(st.get("image", {}).get("image", ""))
    digests = _crictl_json(run, crictl, "inspecti", ref).get("status", {}).get("repoDigests", [])
    for rd in digests:
        repo, digest = rd.split("@", 1)
        if repo == want:
            return ImageRef(repo, digest)
    raise BrokerError("unknown-caller", 403, f"no repo digest for {want} in {digests}")
