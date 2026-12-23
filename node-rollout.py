#!/usr/bin/env python3
"""Local rollback for one standard Marzban Compose project. No registry writes."""

import argparse
from copy import deepcopy
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

SERVICE = "marzban-node"
DATA_TARGET = "/var/lib/marzban-node"
LABEL = "com.centurylinklabs.watchtower.enable"
BASE = Path("docker-compose.yml")
SAVE = Path(".npvpn-2554")
ARCHIVE = SAVE / "previous.tar"


def check(ok, message):
    if not ok:
        raise SystemExit(message)


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True).strip()


def compose(path, *args):
    return docker("compose", "-p", project, "-f", str(path), *args)


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def image_id(ref):
    return docker("image", "inspect", "--format", "{{.Id}}", ref)


def container():
    cid = compose(BASE, "ps", "-aq", SERVICE)
    if not cid:
        return None
    (item,) = json.loads(docker("inspect", cid))
    labels = item["Config"]["Labels"]
    check(
        labels["com.docker.compose.project.config_files"] == str(BASE.resolve()),
        "Unexpected Compose files",
    )
    return item


def config(path):
    return json.loads(compose(path, "config", "--format", "json"))


def check_data_mount(item, service):
    expected_mounts = [
        mount
        for mount in service.get("volumes", [])
        if mount.get("target") == DATA_TARGET
    ]
    actual_mounts = [
        mount for mount in item["Mounts"] if mount.get("Destination") == DATA_TARGET
    ]
    check(
        len(expected_mounts) == len(actual_mounts) == 1,
        f"Data bind mount drift. Expected one mount at {DATA_TARGET} in Compose and Docker.",
    )
    (expected,) = expected_mounts
    (actual,) = actual_mounts
    source = expected.get("source")
    check(
        expected.get("type") == actual.get("Type") == "bind"
        and expected.get("read_only", False) is False
        and actual.get("RW") is True
        and source
        and source == actual.get("Source"),
        f"Data bind mount drift. Expected the same writable bind source at {DATA_TARGET}.",
    )


def render(name, image, add_cap, configuration):
    source = BASE.read_text()
    block = re.search(r"(?ms)^  marzban-node:\n.*?(?=^  [^ \n]|^\S|\Z)", source)
    check(block, "Expected standard marzban-node service")
    part, images = re.subn(r"(?m)^    image: .+$", "    image: " + image, block[0])
    part, labels = re.subn(re.escape(LABEL) + "=(true|false)", LABEL + "=false", part)
    check(images == labels == 1, "Expected standard image and Watchtower label")
    expected = deepcopy(configuration)
    service = expected["services"][SERVICE]
    service["image"] = image
    service["labels"][LABEL] = "false"
    if add_cap and not {"NET_ADMIN", "CAP_NET_ADMIN"}.intersection(
        service.get("cap_add", [])
    ):
        check("cap_add" not in service, "Review custom capabilities manually")
        part = part.replace("    image:", "    cap_add: [NET_ADMIN]\n    image:", 1)
        service["cap_add"] = ["NET_ADMIN"]
    data = source[: block.start()] + part + source[block.end() :]
    # Validate in the original project directory so relative paths resolve identically.
    with tempfile.NamedTemporaryFile(dir=".", mode="w") as tmp:
        tmp.write(data)
        tmp.flush()
        check(config(tmp.name) == expected, "Unexpected Compose changes")
    (SAVE / name).write_text(data)
    return fingerprint(expected)


def fingerprint(configuration):
    return hashlib.sha256(
        json.dumps(configuration, sort_keys=True).encode()
    ).hexdigest()


def prepare(ref, cap):
    check(
        not SAVE.exists(), "Backup already exists. Keep it until rollout is accepted."
    )
    item = container()
    check(item and item["State"]["Running"], "Expected one running node")
    check(item["HostConfig"]["NetworkMode"] == "host", "Expected host networking")
    configuration = config(BASE)
    service = configuration["services"][SERVICE]
    check_data_mount(item, service)
    check(item["Config"]["Image"] == service["image"], "Image reference drift")
    current = item["Image"]
    candidate = image_id(ref)
    check(candidate != current, "Already running candidate")
    SAVE.mkdir(mode=0o700)
    (SAVE / "original").write_bytes(BASE.read_bytes())
    old = "npvpn-local/rollback:" + current.split(":")[1]
    new = "npvpn-local/candidate:" + candidate.split(":")[1]
    resolved = {
        "rollback": render("rollback", old, False, configuration),
        "deploy": render("deploy", new, cap, configuration),
    }
    docker("image", "tag", current, old)
    docker("image", "tag", candidate, new)
    docker("image", "save", "-o", str(ARCHIVE), old)
    meta = dict(
        project=project,
        resolved=resolved,
        old=old,
        new=new,
        previous=current,
        candidate=candidate,
        archive=checksum(ARCHIVE),
        env=checksum(Path(".env")) if Path(".env").exists() else None,
        files={
            name: checksum(SAVE / name) for name in ("original", "deploy", "rollback")
        },
    )
    check(container()["Image"] == current, "Node changed during backup")
    (SAVE / "manifest.json").write_text(json.dumps(meta, indent=2))
    print("Prepared", current, "->", candidate, "archive", ARCHIVE)


def switch(action):
    meta = json.loads((SAVE / "manifest.json").read_text())
    check(project == meta["project"], "Wrong project")
    check(
        meta["env"] == (checksum(Path(".env")) if Path(".env").exists() else None),
        ".env changed",
    )
    for name, digest in meta["files"].items():
        check(checksum(SAVE / name) == digest, "Backup modified: " + name)
    check(checksum(BASE) in meta["files"].values(), "Compose drift. Inspect manually.")
    item = container()
    check(
        not item or item["Image"] in (meta["previous"], meta["candidate"]),
        "Unexpected running image",
    )
    revert = action == "rollback"
    target = meta["previous" if revert else "candidate"]
    tag = meta["old" if revert else "new"]
    if revert and not docker("image", "ls", "-q", tag):
        check(checksum(ARCHIVE) == meta["archive"], "Damaged backup")
        docker("image", "load", "-i", str(ARCHIVE))
    check(image_id(tag) == target, "Local tag changed")
    data = (SAVE / action).read_bytes()
    if (
        BASE.read_bytes() == data
        and item
        and item["Image"] == target
        and item["State"]["Running"]
    ):
        print("Already running", target)
        return
    with tempfile.NamedTemporaryFile(dir=".", delete=False) as tmp:
        tmp.write(data)
        tmp.flush()
        try:
            check(
                fingerprint(config(tmp.name)) == meta["resolved"][action],
                "Resolved Compose config changed",
            )
        except BaseException:
            Path(tmp.name).unlink()
            raise
    os.replace(tmp.name, BASE)
    compose(
        BASE,
        "up",
        "-d",
        "--no-deps",
        "--force-recreate",
        "--pull",
        "never",
        "--no-build",
        SERVICE,
    )
    item = container()
    check(
        item and item["State"]["Running"] and item["Image"] == target,
        "Container failed. Check logs.",
    )
    print("Running", target, "Verify Xray, panel and traffic separately.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prepare", "deploy", "rollback"])
    parser.add_argument("--project", default=SERVICE)
    parser.add_argument("--image", help="locally available release image")
    parser.add_argument(
        "--net-admin", action="store_true", help="grant NET_ADMIN during deployment"
    )
    args = parser.parse_args()
    project = args.project
    os.umask(0o077)
    check(
        BASE.is_file() and not BASE.is_symlink(),
        "Run in the standard Compose directory",
    )
    with open(".npvpn-rollout.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == "prepare":
            check(args.image, "Missing --image")
            prepare(args.image, args.net_admin)
        else:
            check(
                not args.image and not args.net_admin,
                "Options only valid during prepare",
            )
            switch(args.action)
