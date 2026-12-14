#!/usr/bin/env python3
"""Baseline sources for ./gsm profiles: provenance verification, mirror fetch, dependency check, verified export.

Python >= 3.6 (runs on Ubuntu 18.04 hosts). Never writes to an existing repository: every git command on a submodule
store runs with GIT_OPTIONAL_LOCKS=0 and only reads (cat-file, rev-parse, archive, show, describe); mirrors live in
_cache/mirrors/ (git-ignored). Version strings come from the component's own git-version-gen, run in a temporary
`git clone --shared` (objects read through alternates; the temporary clone is deleted afterwards).

  baseline.py show    --root R --baseline B --components "..." [--optional "..."]
  baseline.py verify  --root R --baseline B --components "..." --cache C
  baseline.py fetch   --root R --baseline B --components "..." --cache C [--lab-clone DIR]
  baseline.py deps    --root R --baseline B --components "..." --cache C
  baseline.py export  --root R --baseline B --components "..." --cache C --dest D --evidence E [--with "c=path[@ref] ..."]
"""
import argparse, datetime, hashlib, io, json, os, re, shutil, subprocess, sys, tarfile, tempfile

ENV = dict(os.environ, GIT_OPTIONAL_LOCKS="0", LC_ALL="C", GIT_TERMINAL_PROMPT="0")
LAB_CLONE = os.path.expanduser("~/Documents/osmocom/gsm")      # read-only source for mirror components (approved)


def run(cmd, cwd=None, binary=False, check=False):
    r = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV)
    if check and r.returncode != 0:
        raise RuntimeError("%s: %s" % (" ".join(cmd), r.stderr.decode(errors="replace").strip()))
    return r.stdout if binary else r.stdout.decode("utf-8", "replace")


def git(repo, *a, **kw):
    return run(["git", "--git-dir" if repo.endswith(".git") and os.path.isdir(os.path.join(repo, "objects")) else "-C", repo] + list(a), **kw)


def load_components(root, baseline):
    comps, order = {}, []
    with open(os.path.join(root, "baselines", baseline, "components.tsv")) as f:
        for line in f:
            if line.startswith("#") or not line.strip():
                continue
            v = line.rstrip("\n").split("\t")
            keys = ["name", "selected", "tag", "tag_object", "commit", "tree", "provider", "upstream", "lab", "node", "notes"]
            c = dict(zip(keys, v))
            comps[c["name"]] = c
            order.append(c["name"])
    return comps, order


def store(root, cache, c):
    kind, _, where = c["provider"].partition(":")
    return os.path.join(root, where) if kind == "store" else os.path.join(cache, "mirrors", where + ".git")


def check_one(root, cache, c):
    """-> list of (ok, message)"""
    out, repo = [], store(root, cache, c)
    if not os.path.exists(repo):
        return [(False, "source store missing: %s%s" % (os.path.relpath(repo, root),
                 " (./gsm sources fetch)" if c["provider"].startswith("mirror") else ""))]
    t = git(repo, "cat-file", "-t", c["commit"]).strip()
    out.append((t == "commit", "commit %s %s" % (c["commit"][:12], "present" if t == "commit" else "MISSING")))
    if t != "commit":
        return out
    tree = git(repo, "rev-parse", c["commit"] + "^{tree}").strip()
    out.append((tree == c["tree"], "tree %s %s" % (tree[:12], "== recorded" if tree == c["tree"] else "!= recorded " + c["tree"][:12])))
    if c["tag_object"] not in ("", "-"):
        to = git(repo, "rev-parse", "-q", "--verify", "refs/tags/" + c["tag"]).strip()
        peel = git(repo, "rev-parse", "-q", "--verify", "refs/tags/%s^{commit}" % c["tag"]).strip()
        typ = git(repo, "cat-file", "-t", c["tag_object"]).strip()
        good = to == c["tag_object"] and peel == c["commit"]
        out.append((good, "tag %s: object %s (%s) -> %s" % (c["tag"], (to or "MISSING")[:12], typ or "?",
                                                           "commit matches" if peel == c["commit"] else "commit MISMATCH")))
    return out


def cmd_show(a):
    comps, order = load_components(a.root, a.baseline)
    sel, opt = a.components.split(), (a.optional or "").split()
    print("  %-16s %-9s %-13s %-12s %-12s %-6s %s" % ("COMPONENT", "SELECTED", "TAG", "COMMIT", "TREE", "NODE", "PROVIDER / NOTES"))
    for n in order:
        if n in sel or n in opt:
            c = comps[n]
            print("  %-16s %-9s %-13s %-12s %-12s %-6s %s%s" % (n + ("" if n in sel else " (opt)"), c["selected"], c["tag"],
                  c["commit"][:12], c["tree"][:12], c["node"], c["provider"], "" if c["notes"] == "-" else " | " + c["notes"]))
    return 0


def cmd_verify(a):
    comps, _ = load_components(a.root, a.baseline)
    bad = 0
    for n in a.components.split():
        c = comps.get(n)
        if not c:
            print("[FAIL] %s: not in baseline %s" % (n, a.baseline)); bad += 1; continue
        res = check_one(a.root, a.cache, c)
        good = all(ok for ok, _ in res)
        bad += not good
        print("%s %-16s %s %-9s %s" % ("[ OK ]" if good else "[FAIL]", n, c["provider"], c["selected"], "; ".join(m for _, m in res)))
    print("\nResult: %s" % ("all components verified (commit, tree, tag object)" if not bad else "%d component(s) FAILED" % bad))
    return 1 if bad else 0


def cmd_fetch(a):
    comps, _ = load_components(a.root, a.baseline)
    bad = 0
    for n in a.components.split():
        c = comps[n]
        if not c["provider"].startswith("mirror:"):
            continue
        m = store(a.root, a.cache, c)
        if not os.path.isdir(m):
            os.makedirs(os.path.dirname(m), exist_ok=True)
            run(["git", "init", "-q", "--bare", m], check=True)
        if check_one(a.root, a.cache, c)[0][0] and all(ok for ok, _ in check_one(a.root, a.cache, c)):
            print("[ OK ] %-12s already in %s" % (n, os.path.relpath(m, a.root))); continue
        lab = os.path.join(a.lab_clone, n)
        sources = ([lab] if os.path.isdir(lab) else []) + [c["upstream"]]
        got = None
        for src in sources:
            r = subprocess.run(["git", "--git-dir", m, "fetch", "-q", "--no-tags", src,
                                "+refs/tags/%s:refs/tags/%s" % (c["tag"], c["tag"])], env=ENV,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if r.returncode == 0 and all(ok for ok, _ in check_one(a.root, a.cache, c)):
                got = src; break
            print("       %s: fetch from %s did not yield the verified commit (%s)" % (n, src, r.stderr.decode(errors="replace").strip()[:120]))
        if not got:
            print("[FAIL] %s: no source provided commit %s with tree %s" % (n, c["commit"][:12], c["tree"][:12])); bad += 1; continue
        prov = {"component": n, "source": got, "fetched": datetime.datetime.now().isoformat(timespec="seconds"),
                "tag": c["tag"], "tag_object": c["tag_object"], "commit": c["commit"], "tree": c["tree"]}
        with open(m + ".provenance.json", "w") as f:
            json.dump(prov, f, indent=1)
        print("[ OK ] %-12s %s from %s -> %s (commit, tree and tag object verified)" % (n, c["tag"], got, os.path.relpath(m, a.root)))
    return 1 if bad else 0


PKG_RE = re.compile(r"PKG_CHECK_MODULES\(\s*\[?\w+\]?\s*,\s*\[?\s*([A-Za-z0-9_.+-]+)(?:\s*>=\s*([0-9.]+))?")


def subprojects(root, comp):
    """build.conf SUBPROJECTS[comp] (the build runner reads the same file)"""
    m = re.search(r"SUBPROJECTS\[%s\]=\"([^\"]*)\"" % re.escape(comp), open(os.path.join(root, "baselines", ARGS.baseline, "build.conf")).read())
    return m.group(1).split() if m else ["."]


def cmd_deps(a):
    comps, order = load_components(a.root, a.baseline)
    sel = a.components.split()
    provider, reqs = {}, {}
    for n in sel:
        c, repo = comps[n], store(a.root, a.cache, comps[n])
        files = git(repo, "ls-tree", "-r", "--name-only", c["commit"]).split()
        subs = subprojects(a.root, n)
        for f in files:
            if f.endswith(".pc.in") and any(s == "." or f.startswith(s + "/") for s in subs):
                provider.setdefault(os.path.basename(f)[:-6], n)
        txt = "".join(git(repo, "show", "%s:%s" % (c["commit"], (s + "/" if s != "." else "") + "configure.ac")) for s in subs)
        reqs[n] = PKG_RE.findall(txt)
    if "liburing" in sel:                                     # liburing ships liburing.pc.in at the top level
        provider.setdefault("liburing", "liburing")
    pos = {n: i for i, n in enumerate(sel)}
    bad = 0
    for n in sel:
        need = sorted({provider[m] for m, _ in reqs[n] if m in provider and provider[m] != n})
        msgs = []
        for m, ver in reqs[n]:
            p = provider.get(m)
            if not p or p == n:
                continue
            if pos[p] > pos[n]:
                msgs.append("ORDER: needs %s (from %s) which is built later" % (m, p)); bad += 1
            have = comps[p]["selected"]
            if ver and [int(x) for x in re.findall(r"\d+", have)] < [int(x) for x in ver.split(".")]:
                msgs.append("VERSION: needs %s >= %s, baseline has %s %s" % (m, ver, p, have)); bad += 1
        print("%s %-16s needs: %s%s" % ("[ OK ]" if not msgs else "[FAIL]", n, ", ".join(need) or "-", "".join("\n       " + x for x in msgs)))
    print("\nResult: %s" % ("dependency order and all version minimums satisfied by the baseline" if not bad else "%d problem(s)" % bad))
    return 1 if bad else 0


def version_string(repo, commit, subdir):
    """the version git-version-gen would print in a checkout of `commit` (temporary shared clone, deleted afterwards)"""
    tmp = tempfile.mkdtemp(prefix="gsm-ver-")
    try:
        src = repo if repo.endswith(".git") else git(repo, "rev-parse", "--absolute-git-dir").strip()
        run(["git", "clone", "-q", "--shared", "--no-checkout", src, tmp + "/r"], check=True)
        run(["git", "-C", tmp + "/r", "checkout", "-q", "--detach", commit], check=True)
        d = os.path.join(tmp, "r", subdir)
        if not os.path.exists(os.path.join(d, "git-version-gen")):
            return None
        return run(["sh", "./git-version-gen", ".tarball-version"], cwd=d).strip()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def export_tree(repo, ref, dest):
    data = git(repo, "archive", "--format=tar", ref, binary=True, check=True)
    with tarfile.open(fileobj=io.BytesIO(data)) as t:
        t.extractall(dest)


def cmd_export(a):
    comps, _ = load_components(a.root, a.baseline)
    overlays = {}
    for w in (a.with_ or "").split():
        n, _, spec = w.partition("=")
        path, _, ref = spec.partition("@")
        overlays[n] = (os.path.abspath(os.path.join(a.root, path)), ref)
    os.makedirs(a.evidence, exist_ok=True)
    manifest, bad = [], 0
    for n in a.components.split():
        c = comps.get(n)
        if not c:
            print("[FAIL] %s: not in baseline" % n); bad += 1; continue
        dest = os.path.join(a.dest, n)
        if os.path.exists(dest):
            subprocess.run(["chmod", "-R", "u+w", dest]); shutil.rmtree(dest)
        os.makedirs(dest)
        if n in overlays:                                   # a developer tree replaces the baseline commit
            path, ref = overlays[n]
            head = git(path, "rev-parse", ref or "HEAD").strip()
            if ref:
                export_tree(path, head, dest); dirty = "no (exported from ref)"; dh = "-"
            else:                                           # working-tree content of the tracked files
                files = [f for f in git(path, "ls-files", "-z").split("\0") if f and os.path.lexists(os.path.join(path, f))]
                for f in files:
                    s, d = os.path.join(path, f), os.path.join(dest, f)
                    os.makedirs(os.path.dirname(d), exist_ok=True)
                    if os.path.islink(s):
                        os.symlink(os.readlink(s), d)
                    elif os.path.isfile(s):
                        shutil.copy2(s, d)
                diff = git(path, "diff", "HEAD", "--binary", binary=True)
                dirty = "yes" if diff else "no"; dh = hashlib.sha256(diff).hexdigest()[:16] if diff else "-"
                untracked = [f for f in git(path, "ls-files", "-o", "--exclude-standard").split("\n") if f]
            ver = version_string(path, head, ".")
            if ver and dirty == "yes":
                ver += "-dirty"
            line = "%s\tOVERLAY\tpath=%s\tref=%s\tcommit=%s\tmodified=%s\tdiff-sha256=%s\tversion=%s\tuntracked-excluded=%d" % (
                n, os.path.relpath(path, a.root), ref or "worktree", head, dirty, dh, ver, len(untracked) if not ref else 0)
        else:
            res = check_one(a.root, a.cache, c)
            if not all(ok for ok, _ in res):
                print("[FAIL] %s: provenance check failed: %s" % (n, "; ".join(m for _, m in res))); bad += 1; continue
            repo = store(a.root, a.cache, c)
            export_tree(repo, c["commit"], dest)
            ver = None
            for sp in subprojects(a.root, n):
                v = version_string(repo, c["commit"], sp)
                if v:
                    with open(os.path.join(dest, sp, ".tarball-version"), "w") as f:
                        f.write(v + "\n")
                    ver = ver or v
            line = "%s\tBASELINE\ttag=%s\tcommit=%s\ttree=%s\tprovider=%s\tversion=%s" % (n, c["tag"], c["commit"], c["tree"], c["provider"], ver or "-")
        if n in overlays and ver:
            with open(os.path.join(dest, ".tarball-version"), "w") as f:
                f.write(ver + "\n")
        manifest.append(line)
        print("[ OK ] %-16s %s" % (n, line.split("\t", 1)[1].replace("\t", " ")[:150]))
    with open(os.path.join(a.evidence, "sources.tsv"), "w") as f:
        f.write("\n".join(manifest) + "\n")
    return 1 if bad else 0


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("cmd", choices=["show", "verify", "fetch", "deps", "export"])
    p.add_argument("--root", required=True); p.add_argument("--baseline", required=True)
    p.add_argument("--components", default=""); p.add_argument("--optional", default="")
    p.add_argument("--cache", default=""); p.add_argument("--dest", default=""); p.add_argument("--evidence", default="")
    p.add_argument("--with", dest="with_", default=""); p.add_argument("--lab-clone", default=LAB_CLONE)
    ARGS = p.parse_args()
    sys.exit({"show": cmd_show, "verify": cmd_verify, "fetch": cmd_fetch, "deps": cmd_deps, "export": cmd_export}[ARGS.cmd](ARGS))
