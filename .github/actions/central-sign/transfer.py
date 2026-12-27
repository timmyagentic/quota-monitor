"""Send encrypted inputs only. The per-request return key never leaves this runner."""
from pathlib import Path
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
HUB = "timmyagentic/apple-signing"


def run(*cmd, **kwargs):
    return subprocess.check_output(cmd, **kwargs)


def openssl(*args):
    exe = Path(run("brew", "--prefix", "openssl@3").decode().strip()) / "bin/openssl"
    run(exe, *args)


def output(key, value):
    with open(os.environ["GITHUB_OUTPUT"], "a") as f:
        print(f"{key}={value}", file=f)


def seal():
    product = Path(os.environ["PRODUCT"]).absolute()
    root = Path(tempfile.mkdtemp(dir=os.environ["RUNNER_TEMP"]))
    output("dir", root)
    os.chdir(root)
    Path("send").mkdir()
    run(sys.executable, "-I", HERE / "pack.py", product)
    openssl("req", "-newkey", "rsa:3072", "-nodes", "-x509", "-days", "1",
            "-subj", "/CN=one-time-reply", "-keyout", "one-time.key", "-out", "send/reply.crt")
    openssl("cms", "-encrypt", "-binary", "-aes-256-gcm", "-in", "payload.tar",
            "-outform", "DER", "-out", "send/payload.cms", HERE / "recipient.crt")
    Path("payload.tar").unlink()


def api(endpoint, payload=None):
    cmd = ["gh", "api", "-H", "X-GitHub-Api-Version: 2026-03-10", f"repos/{HUB}/actions/{endpoint}"]
    if payload is not None:
        return json.loads(run(*cmd, "--method", "POST", "--input", "-", input=json.dumps(payload).encode()))
    return json.loads(run(*cmd))


def receive():
    env = os.environ
    request = dict(source=env["GITHUB_REPOSITORY"], run_id=env["GITHUB_RUN_ID"],
                   artifact_id=env["ARTIFACT_ID"], profile=env["PROFILE"],
                   revision=run("git", "rev-parse", "HEAD").decode().strip())
    dispatch = api("workflows/sign.yml/dispatches", {"ref": "main", "inputs": request})
    rid = int(dispatch["workflow_run_id"])
    print(f"https://github.com/{HUB}/actions/runs/{rid}", flush=True)
    # Job-scoped synchronization only. Installation tokens expire after an hour.
    deadline = time.monotonic() + 54*60
    while time.monotonic() < deadline:
        time.sleep(20)
        status = api(f"runs/{rid}")
        if status["status"] == "completed":
            if (status["path"] != ".github/workflows/sign.yml" or status["event"] != "workflow_dispatch"
                    or status["head_branch"] != "main" or status["conclusion"] != "success"):
                sys.exit("Signing failed or untrusted response")
            break
    else:
        sys.exit("Signing request timed out")
    os.chdir(env["WORK"])
    run("gh", "run", "download", str(rid), "-R", HUB, "-n", "signed-macos", "-D", "result")
    receipt = json.loads(Path("result/receipt.json").read_bytes())
    if any(receipt.get(k) != v for k, v in dict(request, sha=env["GITHUB_SHA"], version=env["GITHUB_REF_NAME"]).items()):
        sys.exit("Unexpected signing receipt")
    name = receipt["file"]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 ._-]+\.(zip|dmg)", name):
        sys.exit("Bad result name")
    openssl("cms", "-decrypt", "-binary", "-inform", "DER", "-in", "result/signed.cms",
            "-inkey", "one-time.key", "-out", name)
    actual = run("shasum", "-a", "256", name).decode().split()[0]
    if actual != receipt["sha256"]:
        sys.exit("Result digest mismatch")
    print("Verified", name, actual)
    output("file", Path(name).absolute())


if __name__ == "__main__":
    os.umask(0o077)
    if not (os.environ["GITHUB_EVENT_NAME"], os.environ["GITHUB_REF_TYPE"]) in (
            ("push", "tag"), ("workflow_dispatch", "branch")):
        sys.exit("Unsupported release trigger")
    {"seal": seal, "receive": receive}[sys.argv[1]]()
