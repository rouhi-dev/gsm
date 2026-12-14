#!/usr/bin/env python3
"""Repository preservation fingerprints for the gsm superproject (all submodules included).

  gsm-preserve.py snapshot ROOT OUTDIR        write fingerprint.json (and nothing else) into OUTDIR
  gsm-preserve.py compare A.json B.json [--expect RULES.json]
                                               exit 0 only if every difference is allowed by RULES

The fingerprint is built from actual Git state, never from timestamps:
  head      HEAD commit and symbolic ref
  ref       every ref (for-each-ref: heads, tags, remotes, stash, notes, others)
  index     index CONTENT: mode, object, stage per path (ls-files --stage) and per-path flags (ls-files -v)
  diff      SHA256 of the tracked changes: worktree-vs-index, index-vs-HEAD, worktree-vs-HEAD (binary diffs)
  file      every untracked and every ignored file: category + SHA256 of the content (symlink: its target)
  sub       for the superproject level of each repo: gitlink in HEAD / in the index / actual checkout
  meta      git config files, info/exclude, hooks, worktree list, stash, in-progress operations, shallow,
            object-store statistics and pack names
Every git command runs with GIT_OPTIONAL_LOCKS=0, so taking a fingerprint never writes to a repository.
"""
import hashlib, json, os, re, subprocess, sys

ENV = dict(os.environ, GIT_OPTIONAL_LOCKS="0", LC_ALL="C")


def git(repo, *args, binary=False):
    r = subprocess.run(["git", "-C", repo, *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=ENV)
    return r.stdout if binary else r.stdout.decode("utf-8", "surrogateescape")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def file_sha(path):
    if os.path.islink(path):
        return "link:" + os.readlink(path)
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def repos(root):
    """[(key, path)] superproject first, then every checked-out submodule, recursively."""
    out = [(".", root)]

    def walk(key, path):
        cfg = git(path, "config", "-f", ".gitmodules", "--get-regexp", r"^submodule\..*\.path$")
        for line in cfg.splitlines():
            sub = line.split(" ", 1)[1]
            p = os.path.join(path, sub)
            k = sub if key == "." else f"{key}/{sub}"
            if os.path.exists(os.path.join(p, ".git")):
                out.append((k, p))
                walk(k, p)
    walk(".", root)
    return out


def fingerprint_repo(path):
    fp = {}
    gitdir = git(path, "rev-parse", "--absolute-git-dir").strip()
    fp["head:commit"] = git(path, "rev-parse", "HEAD").strip()
    fp["head:symref"] = git(path, "symbolic-ref", "-q", "HEAD").strip() or "(detached)"
    for line in git(path, "for-each-ref", "--format=%(objectname) %(refname)").splitlines():
        o, r = line.split(" ", 1)
        fp[f"ref:{r}"] = o
    for rec in git(path, "ls-files", "--stage", "-z").split("\0"):
        if rec:
            meta, p = rec.split("\t", 1)
            fp[f"index:{p}"] = fp.get(f"index:{p}", "") + meta + ";"
    for line in git(path, "ls-files", "-v", "-z").split("\0"):
        if line and line[0] != "H":                       # only non-default flags (assume-unchanged, skip-worktree...)
            fp[f"flag:{line[2:]}"] = line[0]
    fp["diff:worktree-index"] = sha(git(path, "diff", "--binary", "--ignore-submodules=none", binary=True))
    fp["diff:index-head"] = sha(git(path, "diff", "--cached", "--binary", "--ignore-submodules=none", binary=True))
    fp["diff:worktree-head"] = sha(git(path, "diff", "HEAD", "--binary", "--ignore-submodules=none", binary=True))
    fp["diff:names-vs-head"] = git(path, "diff", "HEAD", "--name-status", "--ignore-submodules=none").strip()
    for cat, extra in (("untracked", []), ("ignored", ["-i"])):
        for p in git(path, "ls-files", "-o", *extra, "--exclude-standard", "-z").split("\0"):
            if p:
                full = os.path.join(path, p)
                if os.path.isdir(full) and not os.path.islink(full):
                    # a nested repository (git lists it as one entry): its HEAD, not its files
                    fp[f"file:{p}"] = f"{cat} nested-repo {git(full, 'rev-parse', 'HEAD').strip()}"
                else:
                    fp[f"file:{p}"] = f"{cat} {file_sha(full) if os.path.lexists(full) else 'missing'}"
    # gitlinks of this repository's own submodules: HEAD tree vs index vs actual checkout
    head_links = {l.split("\t")[1]: l.split()[2] for l in git(path, "ls-tree", "-r", "HEAD").splitlines() if l.split()[1] == "commit"}
    idx_links = {l.split("\t")[1]: l.split()[1] for l in git(path, "ls-files", "--stage").splitlines() if l.startswith("160000")}
    for p in sorted(set(head_links) | set(idx_links)):
        co = git(os.path.join(path, p), "rev-parse", "HEAD").strip() if os.path.exists(os.path.join(path, p, ".git")) else "(not checked out)"
        fp[f"sub:{p}"] = f"head={head_links.get(p)} index={idx_links.get(p)} checkout={co}"
    # metadata
    for name in ("config", "info/exclude", "shallow", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                 "rebase-merge", "rebase-apply", "sequencer"):
        f = os.path.join(gitdir, name)
        fp[f"meta:{name}"] = (file_sha(f) if os.path.isfile(f) else "dir" if os.path.isdir(f) else "absent")
    hooks = os.path.join(gitdir, "hooks")
    fp["meta:hooks"] = ",".join(sorted(h for h in os.listdir(hooks) if not h.endswith(".sample"))) if os.path.isdir(hooks) else ""
    fp["meta:worktrees"] = git(path, "worktree", "list", "--porcelain").strip()
    fp["meta:stash"] = git(path, "stash", "list").strip()
    co = dict(l.split(": ", 1) for l in git(path, "count-objects", "-v").splitlines() if ": " in l)
    for k in ("count", "in-pack", "packs", "prune-packable", "garbage"):
        fp[f"meta:objects-{k}"] = co.get(k, "?")
    packdir = os.path.join(gitdir, "objects", "pack")
    fp["meta:packs"] = ",".join(sorted(os.listdir(packdir))) if os.path.isdir(packdir) else ""
    return fp


def snapshot(root, outdir):
    root = os.path.abspath(root)
    data = {"root": root, "repos": {}}
    for key, path in repos(root):
        data["repos"][key] = fingerprint_repo(path)
    os.makedirs(outdir, exist_ok=True)
    with open(os.path.join(outdir, "fingerprint.json"), "w") as f:
        json.dump(data, f, indent=0, sort_keys=True)
    n = sum(len(v) for v in data["repos"].values())
    print(f"fingerprint: {len(data['repos'])} repositories, {n} entries -> {outdir}/fingerprint.json")


def compare(a_path, b_path, rules_path=None):
    A, B = json.load(open(a_path))["repos"], json.load(open(b_path))["repos"]
    rules = json.load(open(rules_path)) if rules_path else []
    diffs = []
    for repo in sorted(set(A) | set(B)):
        a, b = A.get(repo, {}), B.get(repo, {})
        for k in sorted(set(a) | set(b)):
            va, vb = a.get(k), b.get(k)
            if va == vb:
                continue
            kind = "added" if va is None else "removed" if vb is None else "changed"
            diffs.append((repo, k, kind, va, vb))
    unexplained = []
    used = [0] * len(rules)
    for d in diffs:
        repo, k, kind, va, vb = d
        ok = False
        for i, r in enumerate(rules):
            if r.get("repo", ".") != repo or not re.search(r["key"], k):
                continue
            if r.get("kind", "any") not in ("any", kind):
                continue
            if r.get("same_content") and not (va and vb and va.split(" ", 1)[-1] == vb.split(" ", 1)[-1]):
                continue
            if "to" in r and vb != r["to"]:
                continue
            ok = True; used[i] += 1
            break
        if not ok:
            unexplained.append(d)
    print(f"differences: {len(diffs)}; allowed by rules: {len(diffs) - len(unexplained)}; UNEXPLAINED: {len(unexplained)}")
    for i, r in enumerate(rules):
        print(f"  rule {i}: {used[i]:5d} x  {r.get('why', '')}")
    for repo, k, kind, va, vb in unexplained[:200]:
        print(f"  UNEXPLAINED [{repo}] {k}: {kind}\n      before: {va}\n      after:  {vb}")
    return 1 if unexplained else 0


if __name__ == "__main__":
    if len(sys.argv) >= 4 and sys.argv[1] == "snapshot":
        snapshot(sys.argv[2], sys.argv[3])
    elif len(sys.argv) >= 4 and sys.argv[1] == "compare":
        rp = sys.argv[sys.argv.index("--expect") + 1] if "--expect" in sys.argv else None
        sys.exit(compare(sys.argv[2], sys.argv[3], rp))
    else:
        print(__doc__); sys.exit(2)
