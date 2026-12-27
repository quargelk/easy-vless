#!/usr/bin/env python3
"""Event separation of .github/workflows/build.yml (checks job and locally):

  pull request, workflow_dispatch  full CI: checks, build, build-apk, dist,
                                    the whole runtime-tests matrix, ubifs;
                                    no release
  push to main                      checks, build, build-apk, dist
                                    (post-merge build)
  push of a v* tag                  release pipeline only: checks, build,
                                    build-apk, dist, release
  documentation only                pull request or push to main: checks
                                    (tests/ci/change-kind.sh decides)

The jobs of an event are computed from the workflow itself: the job-level
"if" (github.event_name == '...', startsWith(github.ref, '...') with !, &&,
||) is evaluated for the event, and a job whose "needs" did not run is
skipped, as on GitHub.

  python3 tests/ci/workflow-events.py [.github/workflows/build.yml]
"""
import os
import re
import subprocess
import sys
import tempfile

import yaml

path = sys.argv[1] if len(sys.argv) > 1 else ".github/workflows/build.yml"
with open(path, encoding="utf-8") as f:
    wf = yaml.safe_load(f)

FAILED = []


def check(ok, msg):
    print(("PASS: " if ok else "FAIL: ") + msg)
    if not ok:
        FAILED.append(msg)


def cond(expr, event, ref, code=True):
    """Evaluate a job-level "if" for github.event_name/github.ref (only the forms used here)."""
    if expr is None:
        return True
    e = str(expr).strip()
    m = re.fullmatch(r"\$\{\{(.*)\}\}", e, re.S)
    if m:
        e = m.group(1).strip()
    e = re.sub(r"github\.event_name\s*==\s*'([^']*)'", lambda m: repr(event == m.group(1)), e)
    e = re.sub(r"needs\.checks\.outputs\.code\s*!=\s*'false'", lambda m: repr(code), e)
    e = re.sub(r"startsWith\(\s*github\.ref\s*,\s*'([^']*)'\s*\)",
               lambda m: repr(ref.startswith(m.group(1))), e)
    e = e.replace("&&", " and ").replace("||", " or ")
    e = re.sub(r"!(?!=)", " not ", e)
    if not re.fullmatch(r"[\sA-Za-z()]*", e) or set(re.findall(r"[A-Za-z]+", e)) - {"True", "False", "and", "or", "not"}:
        raise SystemExit("FAIL: unsupported job condition in %s: %r" % (path, expr))
    return bool(eval(e))


def needs(job):
    n = job.get("needs", [])
    return [n] if isinstance(n, str) else list(n)


def matrix_size(job):
    m = (job.get("strategy") or {}).get("matrix")
    if not m:
        return 1
    size = 1
    for k, v in m.items():
        if isinstance(v, list) and k not in ("include", "exclude"):
            size *= len(v)
    return size


jobs = wf["jobs"]


def running(event, ref, code=True):
    run = {}

    def runs(name):
        if name not in run:
            job = jobs[name]
            run[name] = cond(job.get("if"), event, ref, code) and all(runs(n) for n in needs(job))
        return run[name]

    return {n: matrix_size(jobs[n]) for n in jobs if runs(n)}


FULL = {"checks", "build", "build-apk", "dist", "runtime-tests", "ubifs"}
BUILD = {"checks", "build", "build-apk", "dist"}
RELEASE = {"checks", "build", "build-apk", "dist", "release"}
EVENTS = [  # label, github.event_name, github.ref, expected jobs
    ("pull_request", "pull_request", "refs/pull/1/merge", FULL),
    ("push main", "push", "refs/heads/main", BUILD),
    ("workflow_dispatch (main)", "workflow_dispatch", "refs/heads/main", FULL),
    ("push tag v*", "push", "refs/tags/v0.0.0", RELEASE),
]

# PyYAML reads the key "on" as True
on = wf.get("on", wf.get(True))
check(isinstance(on, dict) and {"push", "pull_request", "workflow_dispatch"} <= set(on), "triggers: push, pull_request, workflow_dispatch")
push = on.get("push") or {}
pr = on.get("pull_request") or {}
check(push.get("branches") == ["main"] and push.get("tags") == ["v*"], "push: branch main and v* tags")
check(pr.get("paths") == push.get("paths") and bool(pr.get("paths")), "pull_request runs for the same paths as a push to main")
check(not pr.get("branches"), "pull_request: every target branch (full CI for every PR)")

for label, event, ref, want in EVENTS:
    r = running(event, ref)
    print("  %-26s %s" % (label + ":", ", ".join("%s%s" % (n, " (x%d)" % c if c > 1 else "") for n, c in r.items())))
    check(set(r) == want, "%s: exactly %s" % (label, ", ".join(sorted(want))))

for label, event, ref, want in EVENTS[:2]:
    r = running(event, ref, code=False)
    check(set(r) == {"checks"}, "%s, documentation only: checks alone" % label)

# change-kind.sh on a throw-away repository
kind = os.path.abspath(os.path.join(os.path.dirname(__file__), "change-kind.sh"))
with tempfile.TemporaryDirectory() as d:
    def git(*a):
        return subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                               "-c", "commit.gpgsign=false"] + list(a), check=True, capture_output=True, text=True).stdout.strip()

    def commit(*files):
        for f in files:
            p = os.path.join(d, f)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "a") as out:
                out.write("x\n")
        git("add", "-A")
        git("commit", "-qm", "c")
        return git("rev-parse", "HEAD")

    def says(event, ref, base):
        return subprocess.run(["sh", kind, event, ref, base], cwd=d, capture_output=True, text=True).stdout.strip()

    git("init", "-q")
    first = commit("Makefile")
    commit("README.md", "docs/guide.md", "docs/images/a.png")
    check(says("pull_request", "refs/pull/1/merge", first) == "code=false", "change-kind: README and docs/ are documentation")
    check(says("push", "refs/heads/main", first) == "code=false", "change-kind: a documentation push to main")
    check(says("workflow_dispatch", "refs/heads/main", first) == "code=true", "change-kind: workflow_dispatch is always full")
    check(says("push", "refs/tags/v1", first) == "code=true", "change-kind: a tag is always built")
    check(says("push", "refs/heads/main", "0" * 40) == "code=true", "change-kind: unknown base means code")
    for n, f in enumerate(("root/a.md", "scripts/install.sh", "tests/x.lua", ".github/workflows/build.yml", "luci/po/ru.po")):
        before = git("rev-parse", "HEAD")
        commit(f, "docs/guide.md")
        check(says("pull_request", "refs/pull/1/merge", before) == "code=true", "change-kind: %s needs the full CI" % f)
    before = git("rev-parse", "HEAD")
    git("mv", "Makefile", "docs/Makefile")
    git("commit", "-qm", "m")
    check(says("pull_request", "refs/pull/1/merge", before) == "code=true", "change-kind: moving code into docs/ is a code change")

check(matrix_size(jobs["runtime-tests"]) >= 52, "runtime-tests matrix: %d jobs (13 targets x 4 groups)" % matrix_size(jobs["runtime-tests"]))
targets = (jobs["runtime-tests"].get("strategy") or {}).get("matrix", {}).get("target", [])
check(any(t.get("apk") == "1" and "25.12" in t.get("image", "") for t in targets), "runtime-tests matrix has OpenWrt 25.12 (apk) images")
apk_arch = {t.get("arch", "").split("_")[0] for t in targets if t.get("apk") == "1"}
opkg_arch = {t.get("arch", "").split("_")[0] for t in targets if t.get("apk") != "1"}
for fam in ("x86", "aarch64", "arm", "mips"):
    check(fam in apk_arch, "runtime-tests matrix has an OpenWrt 25.12 (apk) image for %s" % fam)
for fam in ("x86", "aarch64", "arm", "mips"):
    check(fam in opkg_arch, "runtime-tests matrix has an OpenWrt 24.10 (opkg) image for %s" % fam)
check(len({t.get("image") for t in targets if t.get("apk") == "1"} & {"openwrt/rootfs:x86-64-25.12.0", "openwrt/rootfs:x86-64-25.12.6"}) == 2, "runtime-tests matrix has two 25.12 patch releases")
check(set(needs(jobs["release"])) == {"checks", "build", "build-apk", "dist"}, "release needs checks, build, build-apk and dist")
steps = jobs["release"].get("steps", [])
gate = [i for i, s in enumerate(steps) if "full CI run of the tagged commit" in s.get("name", "")]
create = [i for i, s in enumerate(steps) if "gh release create" in s.get("run", "")]
check(bool(gate) and bool(create) and gate[0] < create[0], "release requires a successful full CI run of the tagged commit before the draft is created")
check(bool(gate) and "tree_id" in steps[gate[0]].get("run", ""), "the release gate matches the full CI run by the tree of the tagged commit")
check(bool(create) and "--draft" in steps[create[0]]["run"], "release creates a draft")
writers = [n for n, j in jobs.items() if (j.get("permissions") or {}).get("contents") == "write"]
check(writers == ["release"], "contents: write only in release (%s)" % ", ".join(writers))

print("===== workflow event separation: %s =====" % ("FAILED: %d" % len(FAILED) if FAILED else "ok"))
sys.exit(1 if FAILED else 0)
