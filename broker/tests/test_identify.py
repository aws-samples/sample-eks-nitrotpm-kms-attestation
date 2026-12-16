# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# broker/tests/test_identify.py
import json, pytest
from types import SimpleNamespace
from keybroker import identify
from keybroker.errors import BrokerError


def done(argv, rc, out, err):
    """The part of a finished process that the code under test reads (no process is started)."""
    return SimpleNamespace(args=argv, returncode=rc, stdout=out, stderr=err)

CID = "a" * 64

@pytest.mark.parametrize("text", [
    f"0::/kubepods.slice/kubepods-besteffort.slice/kubepods-besteffort-pod1234.slice/cri-containerd-{CID}.scope\n",
    f"0::/kubepods/besteffort/pod1234/{CID}\n",
    f"12:memory:/kubepods/burstable/pod1/{CID}\n11:cpu:/kubepods/burstable/pod1/{CID}\n",
])
def test_container_id_from_cgroup(text):
    assert identify.container_id_from_cgroup(text) == CID

def test_container_id_from_cgroup_host_process():
    assert identify.container_id_from_cgroup("0::/system.slice/kubelet.service\n") is None

def test_container_id_of_pid_missing(tmp_path):
    with pytest.raises(BrokerError) as e:
        identify.container_id_of_pid(999999, proc_root=str(tmp_path))
    assert e.value.code == "unknown-caller" and e.value.status == 403

def fake_run(responses):
    def run(argv, **kw):
        key = tuple(argv[1:2]) + (argv[-1],)
        out = responses[key]
        return done(argv, 0 if out is not None else 1, json.dumps(out) if out else "", "")
    return run

def test_image_of_container_repo_digest_in_imageRef():
    run = fake_run({("inspect", CID): {"status": {"image": {"image": "1.dkr.ecr.r.amazonaws.com/demo:wallet"},
                                                   "imageRef": "1.dkr.ecr.r.amazonaws.com/demo@sha256:" + "b"*64}}})
    ref = identify.image_of_container(CID, run=run)
    assert ref == identify.ImageRef("1.dkr.ecr.r.amazonaws.com/demo", "sha256:" + "b"*64)

def test_image_of_container_resolves_image_id_via_inspecti():
    run = fake_run({
        ("inspect", CID): {"status": {"image": {"image": "1.dkr.ecr.r.amazonaws.com/demo:wallet"}, "imageRef": "sha256:" + "c"*64}},
        ("inspecti", "sha256:" + "c"*64): {"status": {"repoDigests": ["other.example/x@sha256:" + "d"*64,
                                                                     "1.dkr.ecr.r.amazonaws.com/demo@sha256:" + "e"*64]}},
    })
    assert identify.image_of_container(CID, run=run).digest == "sha256:" + "e"*64

def test_image_of_container_crictl_fails():
    run = fake_run({("inspect", CID): None})
    with pytest.raises(BrokerError) as e:
        identify.image_of_container(CID, run=run)
    assert e.value.code == "unknown-caller"

def fake_proc(tmp_path, pid, starttime_ticks, btime=1700000000, comm="(a) b)"):
    (tmp_path / "stat").write_text(f"cpu  1 2 3 4\nbtime {btime}\nprocesses 10\n")
    d = tmp_path / str(pid); d.mkdir()
    # fields 3..21 after comm, then field 22 = starttime
    rest = ["S"] + [str(i) for i in range(4, 22)] + [str(starttime_ticks)] + ["0"] * 30
    (d / "stat").write_text(f"{pid} {comm} " + " ".join(rest) + "\n")

def test_process_start_time_parses_after_last_paren(tmp_path):
    import os
    hz = os.sysconf("SC_CLK_TCK")
    fake_proc(tmp_path, 4242, starttime_ticks=hz * 50)
    assert identify.process_start_time(4242, proc_root=str(tmp_path)) == pytest.approx(1700000050.0)

def test_process_start_time_missing_pid(tmp_path):
    (tmp_path / "stat").write_text("btime 1700000000\n")
    with pytest.raises(BrokerError) as e:
        identify.process_start_time(999999, proc_root=str(tmp_path))
    assert (e.value.code, e.value.status) == ("unknown-caller", 403)
