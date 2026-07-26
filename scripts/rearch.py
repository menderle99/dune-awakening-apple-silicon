"""Rewrite the `architecture` field of an OCI image tarball from amd64 to arm64.

Why this is needed: containerd's CRI layer hides images whose architecture does not
match the node. `ctr images import` succeeds, but `crictl` never sees the image and
kubelet tries to pull it instead. Rewriting the metadata makes the image visible.

The contents stay amd64 — Rosetta executes them anyway. This changes metadata only;
it does not translate, repack, or modify a single byte of the actual program.

Usage:  python3 rearch.py input.tar output.tar
"""
import hashlib, json, os, shutil, sys, tarfile, tempfile

src, dst = sys.argv[1], sys.argv[2]

work = tempfile.mkdtemp(prefix="rearch-")
try:
    with tarfile.open(src) as tf:
        tf.extractall(work)

    blobs = os.path.join(work, "blobs", "sha256")
    index_path = os.path.join(work, "index.json")
    index = json.load(open(index_path))

    for entry in index["manifests"]:
        man_dg = entry["digest"].split(":")[1]
        man_path = os.path.join(blobs, man_dg)
        man = json.load(open(man_path))

        cfg_dg = man["config"]["digest"].split(":")[1]
        cfg_path = os.path.join(blobs, cfg_dg)
        cfg = json.load(open(cfg_path))

        if cfg.get("architecture") != "amd64":
            print("  architecture is %s, left alone" % cfg.get("architecture"))
            continue
        cfg["architecture"] = "arm64"

        # changing the config changes its digest, so the manifest that references it
        # has to be rewritten too, and then the index entry that references *that*
        new_cfg = json.dumps(cfg, separators=(",", ":")).encode()
        new_cfg_dg = hashlib.sha256(new_cfg).hexdigest()
        with open(os.path.join(blobs, new_cfg_dg), "wb") as f:
            f.write(new_cfg)
        os.remove(cfg_path)

        man["config"]["digest"] = "sha256:" + new_cfg_dg
        man["config"]["size"] = len(new_cfg)

        new_man = json.dumps(man, separators=(",", ":")).encode()
        new_man_dg = hashlib.sha256(new_man).hexdigest()
        with open(os.path.join(blobs, new_man_dg), "wb") as f:
            f.write(new_man)
        os.remove(man_path)

        entry["digest"] = "sha256:" + new_man_dg
        entry["size"] = len(new_man)
        entry.setdefault("platform", {})
        entry["platform"]["architecture"] = "arm64"
        entry["platform"]["os"] = "linux"
        print("  config %s -> %s" % (cfg_dg[:12], new_cfg_dg[:12]))

    json.dump(index, open(index_path, "w"), separators=(",", ":"))

    # the docker-style manifest.json references the config by filename; drop it
    dm_path = os.path.join(work, "manifest.json")
    if os.path.exists(dm_path):
        os.remove(dm_path)

    with tarfile.open(dst, "w") as tf:
        for name in sorted(os.listdir(work)):
            tf.add(os.path.join(work, name), arcname=name)
    print("  wrote:", dst)
finally:
    shutil.rmtree(work, ignore_errors=True)
