#!/usr/bin/env python3
"""/review: the layer program behind it, then the overlay on a pseudo-terminal.

Usage: python3 tests/review.py [path-to-cinnamon]
Linux only; needs Bubblewrap overlay support and git. No model is called.
Live layers only work on ext4, XFS and Btrfs, so the projects are in /var/tmp
or $REVIEW_TMP, which has to be on one of them.
"""
import atexit
import collections
import fcntl
import hashlib
import json
import mmap
import os
import pty
import re
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unicodedata
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out/bin/cinnamon").resolve())
passed = 0


def check(name, condition, detail=""):
    global passed
    if not condition:
        raise AssertionError(f"{name}: {detail}")
    passed += 1
    print(f"ok {name}")


def filesystem(path):
    return subprocess.run(["stat", "-f", "-c", "%t", str(path)], capture_output=True, text=True).stdout.strip()


disk = os.environ.get("REVIEW_TMP", "/var/tmp")
if filesystem(disk) not in ("ef53", "58465342", "9123683e"):
    sys.exit(f"{disk} isn't on ext4, XFS or Btrfs, so live layers can't be tested there; set REVIEW_TMP")
tmp = Path(tempfile.mkdtemp(prefix="cinnamon-review.", dir=disk))
memory = Path(tempfile.mkdtemp(prefix="cinnamon-review.", dir="/dev/shm")) if filesystem("/dev/shm") == "1021994" else None
layers = []
env = {k: v for k, v in os.environ.items() if not k.startswith(("CINNAMON_", "GIT_")) and "API_KEY" not in k and k != "HF_TOKEN"}
env.update(HOME=str(tmp / "home"), CINNAMON_CONFIG_DIR=str(tmp / "config"), XDG_STATE_HOME=str(tmp / "state"),
           XDG_RUNTIME_DIR=str(tmp / "runtime"), XDG_CONFIG_HOME=str(tmp / "home/.config"), TERM="xterm-256color",
           CINNAMON_CHRISTMAS="0", CINNAMON_DECIDER="off", CINNAMON_CLASSIFY="off", GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
for name in ("home", "config", "state", "runtime"):
    (tmp / name).mkdir(mode=0o700)
project = tmp / "my project"
project.mkdir()


# m.vfs, defined the way /review defines it.
HEAD = f"__cinnamon_exe='{CINNAMON}'\nsource '{ROOT}/src/tools/vfs.bash'\nsource '{ROOT}/src/tools/vfs_review.bash'\n"


def bash(script, *args, cwd=project, extra=None, ok=True, stdin=b""):
    r = subprocess.run(["bash", "-euo", "pipefail", "-c", HEAD + script, "review", *args], cwd=cwd,
                       env={**env, **(extra or {})}, input=stdin, capture_output=True, timeout=60)
    if ok and r.returncode:
        raise AssertionError((script, r.stdout, r.stderr))
    return r


def layer(script, *flags, extra=None, cwd=project):
    ident = bash('m.vfs create "$@"', *flags, extra=extra, cwd=cwd).stdout.decode().strip()
    layers.append(ident)
    bash('id=$1; shift; m.vfs run "$id" bash -euc "$1"', ident, script, cwd=cwd)
    return ident


@atexit.register
def cleanup():
    for ident in layers:
        if Path(f"/tmp/cinnamon-vfs.{ident}").exists():
            bash('m.vfs destroy "$1"', ident, ok=False)
    subprocess.run(["chmod", "-R", "u+rwx", str(tmp)], capture_output=True)
    shutil.rmtree(tmp, ignore_errors=True)
    if memory: shutil.rmtree(memory, ignore_errors=True)


def records(data):
    return [(chr(x[0]), x[1:]) for x in data.split(b"\0") if x]


def look(ident, mode="list"):
    files, totals = {}, {}
    for kind, value in records(bash('m.vfs review "$1" "$2"', ident, mode).stdout):
        if kind == "F":
            f = dict(status=chr(value[0]), cap=chr(value[1]), token=value[2:].decode(), hunks=[], note="")
        elif kind == "p": files[os.fsdecode(value)] = f
        elif kind == "n": f["note"] = value.decode()
        elif kind == "m": f["mode"] = value.decode()
        elif kind == "H": f["hunks"].append([value.decode()])
        elif kind in "Lt": f["hunks"][-1].append(value)
        elif kind == "W": totals.setdefault("W", []).append(value.decode())
        else: totals[kind] = value.decode()
    assert "E" in totals
    return files, totals


def take(ident, *wanted):
    stdin = b"\0".join(os.fsencode(x) for w in wanted for x in w) + b"\0\n"
    said, rows = [], {}
    for kind, value in records(bash('m.vfs review "$1" take', ident, stdin=stdin).stdout):
        if kind == "R": said.append([value.decode()])
        elif kind in "pn": said[-1].append(os.fsdecode(value))
    return {path: (result, note) for result, path, note in said}


def read(name):
    p = project / name
    return p.read_bytes() if p.exists() else None


def reset():
    bash("git reset -q --hard; git clean -qfdx")


lines = b"".join(b"line %d\n" % n for n in range(1, 61))
subprocess.run(["git", "init", "-q", str(project)], check=True, env=env)
for name, data in {"edit.txt": lines, "both.txt": lines, "clash.txt": lines, "gone.txt": b"bye\n", "lost.txt": b"bye\n",
                   "tool.sh": b"#!/bin/sh\n", "blob": b"\0one", "blob2": b"\0one", "crlf": b"a\r\nb\r\nc",
                   "deep/a": b"a\n", "deep/b/c": b"c\n", ".gitignore": b"*.log\ncache/\n", "swap": b"file\n",
                   "link": None}.items():
    (project / name).parent.mkdir(parents=True, exist_ok=True)
    if data is None: (project / name).symlink_to("edit.txt")
    else: (project / name).write_bytes(data)
(project / "both.txt").chmod(0o640)
bash("git add -A; git -c user.name=t -c user.email=t@localhost commit -qm one; chmod 640 both.txt")
time.sleep(.05)

edits = r"""
sed -i 's/^line 3$/three/; s/^line 30$/thirty/; s/^line 55$/fifty-five/' edit.txt both.txt clash.txt
rm gone.txt lost.txt; rm -r deep; chmod +x tool.sh; printf '\0two' >blob; printf '\0two' >blob2; printf 'a\r\nB\r\nc' >crlf
mkdir -p new/dir cache; printf 'hi\n' >new/dir/file; printf '#!/bin/sh' >new/run; chmod 750 new/run; : >empty
echo x >noise.log; echo x >cache/x; echo same >same; ln -sf tool.sh link; rm swap; mkdir swap; echo x >swap/x
printf 'evil\033]0;owned\a\033[2J\xff\xe2\x80\xaeend\n' >"$(printf 'odd\033[31m\n\xffname')"
echo x >secret; touch -d 2001-01-01 .gitignore
"""
snap = layer(edits, "--source", "--read-only", "secret")
files, totals = look(snap)
odd = "odd\x1b[31m\n\udcffname"
check("only what the layer changed is listed, and ignored files are counted", totals["I"] == "2" and totals["D"] == "0" and set(files) == {
    "edit.txt", "both.txt", "clash.txt", "gone.txt", "lost.txt", "tool.sh", "blob", "blob2", "crlf", "deep/a", "deep/b/c",
    "new/dir/file", "new/run", "empty", "same", "link", "swap", "secret", odd}, (files.keys(), totals))
check("text is offered by hunk, the rest whole or not at all",
      {k: v["cap"] for k, v in files.items() if v["cap"] != "w"} == {"edit.txt": "h", "both.txt": "h", "clash.txt": "h", "crlf": "h", "link": "n", "swap": "n", "secret": "n"}
      and [len(files[k]["hunks"]) for k in ("edit.txt", "gone.txt", "empty", "blob")] == [3, 1, 0, 0]
      and files["tool.sh"]["mode"] == "644 755" and "read-only by policy" in files["secret"]["note"] and not files["secret"]["hunks"], files)
summary, _ = look(snap, "summary")
check("the summary names the same files without their lines", summary.keys() == files.keys() and not any(f["hunks"] for f in summary.values()))

(project / "both.txt").write_bytes(lines.replace(b"line 3\n", b"three\n").replace(b"line 45\n", b"mine\n"))
(project / "clash.txt").write_bytes(lines.replace(b"line 30\n", b"mine\n"))
(project / "lost.txt").write_bytes(b"bye\nmine\n")
(project / "blob2").write_bytes(b"\0mine")
(project / "same").write_bytes(b"same\n")
files, totals = look(snap)
check("project edits since show in every hunk they touch",
      [h[0][0] for h in files["both.txt"]["hunks"]] == ["a", "o", "o"] and [h[0][0] for h in files["clash.txt"]["hunks"]] == ["o", "c", "o"]
      and files["lost.txt"]["cap"] == files["blob2"]["cap"] == "n" and "same" not in files and totals["D"] == "1", (files, totals))
before = {p: read(p) for p in ("lost.txt", "blob2", "secret", "tool.sh", "crlf")}
got = take(snap, ("edit.txt", files["edit.txt"]["token"], "0,2"), ("both.txt", files["both.txt"]["token"], "w"),
           ("clash.txt", files["clash.txt"]["token"], "w"), ("lost.txt", "0", "w"), ("blob2", "0", "w"), ("secret", "0", "w"),
           ("blob", files["blob"]["token"], "w"), ("gone.txt", files["gone.txt"]["token"], "w"), ("crlf", "0" * 64, "w"),
           ("new/dir/file", files["new/dir/file"]["token"], "w"), ("new/run", files["new/run"]["token"], "w"),
           ("empty", files["empty"]["token"], "w"), (odd, files[odd]["token"], "w"), ("../outside", "0", "w"), (".git/config", "0", "w"))
check("accepted hunks land, beside the project's own edits", read("edit.txt") == lines.replace(b"line 3\n", b"three\n").replace(b"line 55\n", b"fifty-five\n")
      and read("both.txt") == lines.replace(b"line 3\n", b"three\n").replace(b"line 30\n", b"thirty\n").replace(b"line 45\n", b"mine\n").replace(b"line 55\n", b"fifty-five\n")
      and got["edit.txt"] == ("m", "2 of 3 hunks"), got)
check("conflicts, stale choices and covered files are named and left alone",
      {k for k, v in got.items() if v[0] == "c"} == {"clash.txt", "lost.txt", "blob2", "secret", "crlf", "../outside", ".git/config"}
      and read("clash.txt") == lines.replace(b"line 30\n", b"mine\n") and all(read(k) == v for k, v in before.items()), got)
check("additions, deletions, binary files and permissions come through",
      read("blob") == b"\0two" and read("gone.txt") is None and read("new/dir/file") == b"hi\n" and read("empty") == b""
      and (project / "new/run").stat().st_mode & 0o777 == 0o750 and (project / "both.txt").stat().st_mode & 0o777 == 0o640
      and read(os.fsdecode(os.fsencode(odd))) is not None, got)
check("nothing is left behind", not [p for p in project.rglob(".cinnamon-*")]
      and not [p for p in Path(f"/tmp/cinnamon-vfs.{snap}").iterdir() if p.name.startswith(("merged", "tmp"))])
files, _ = look(snap)
check("the rest stays in the layer", [h[0][0] for h in files["edit.txt"]["hunks"]] == ["a", "o", "a"] and "gone.txt" not in files, files)
got = take(snap, ("tool.sh", files["tool.sh"]["token"], "w"), ("crlf", files["crlf"]["token"], "0"), ("deep/b/c", files["deep/b/c"]["token"], "w"))
check("a mode, CRLF lines and a file in a deleted folder apply", (project / "tool.sh").stat().st_mode & 0o777 == 0o755
      and read("crlf") == b"a\r\nB\r\nc" and read("deep/b/c") is None and read("deep/a") == b"a\n", got)
reset()

time.sleep(.05)
live = layer("sed -i 's/^line 3$/three/; s/^line 30$/thirty/' edit.txt both.txt; rm gone.txt lost.txt; echo hi >fresh; echo big >>clash.txt")
(project / "both.txt").write_bytes(lines + b"mine\n")
os.utime(project / "both.txt", (1, 1))
(project / "clash.txt").unlink()
files, _ = look(live)
check("a live layer merges only what the project hasn't touched since",
      {k: v["cap"] for k, v in files.items()} == {"edit.txt": "h", "both.txt": "n", "gone.txt": "w", "lost.txt": "w", "fresh": "w", "clash.txt": "n"}
      and "no baseline" in files["both.txt"]["note"] and "deleted or moved" in files["clash.txt"]["note"], files)
check("a file that can only be viewed still shows its lines", files["both.txt"]["hunks"] and all(h[0][0] == "v" for h in files["both.txt"]["hunks"]))
(project / "lost.txt").write_bytes(b"bye\n")
got = take(live, *((k, files[k]["token"], "1" if k == "edit.txt" else "w") for k in files))
check("and applies those by hunk", read("edit.txt") == lines.replace(b"line 30\n", b"thirty\n") and read("gone.txt") is None
      and read("fresh") == b"hi\n" and read("both.txt") == lines + b"mine\n" and read("lost.txt") == b"bye\n"
      and got["both.txt"][0] == got["lost.txt"][0] == "c", got)
files, _ = look(live)
check("after which the rest of such a file has no baseline either", files["edit.txt"]["cap"] == "n", files)
reset()

big = b"".join(b"%d\n" % n for n in range(400000))
(project / "big").write_bytes(big)
(project / "busy").write_bytes(big[:200000])
(project / "bin").write_bytes(b"\0" * 5000000)
large = layer("sed -i 's/$/ x/' big; sed -i 's/0$/x/' busy; printf x >>bin; rm link", "--source")
began = time.time()
raw = bash('m.vfs review "$1" list', large).stdout
files, _ = look(large)
check("a huge diff stays within bounds, and what isn't shown is counted", len(raw) < 4 * 1024 * 1024
      and len(files["big"]["hunks"]) == 1 and int(files["big"]["hunks"][0][2]) > 700000
      and files["busy"]["cap"] == "w" and "separate changes" in files["busy"]["note"], (len(raw), time.time() - began))
got = take(large, ("big", files["big"]["token"], "w"), ("busy", files["busy"]["token"], "w"), ("bin", files["bin"]["token"], "w"))
check("and still applies", read("big") == big.replace(b"\n", b" x\n") and read("bin")[-1:] == b"x" and got["busy"][0] == "m", got)
reset()


# The rule above all others: an edit that wasn't shown is never lost.
# Each of these once was, or could have been.
HOOKED = r"""
eval "real$(declare -f __cinnamon_vfs_review_source)"
__cinnamon_vfs_review_source() {
  real__cinnamon_vfs_review_source
  [[ $merge_main == *$'\n\ntry:\n    for name in'* ]] || exit 9
  merge_main=${merge_main/$'\n\ntry:\n    for name in'/$'\n\n'"$HOOK"$'\ntry:\n    for name in'}
}
"""


def hooked(ident, hook, *wanted, ok=True, extra=None):
    """`take` with some of the program replaced, to reach a certain moment."""
    stdin = b"\0".join(os.fsencode(x) for w in wanted for x in w) + b"\0\n"
    r = bash(HOOKED + 'm.vfs review "$1" take', ident, stdin=stdin, ok=ok, extra={"HOOK": hook, **(extra or {})})
    said = []
    for kind, value in records(r.stdout):
        if kind == "R": said.append([value.decode()])
        elif kind in "pn": said[-1].append(os.fsdecode(value))
    return r, {path: (result, note) for result, path, note in said}


# What `--cinnamon-tool vfs-review` runs. That finds cinnamon in its parent, so
# only the overlay can start it, further down.
PROGRAM = "\n".join(re.findall(r"^ *\\\\(.*)$", (ROOT / "src/tools/vfs_review.zig").read_text(), re.M))


def strays():
    return [p.name for p in project.rglob(".cinnamon-merge-*")]


def kept():
    return [p for p in project.rglob("*.cinnamon-kept-*")]


def baseline(ident):
    return Path(f"/tmp/cinnamon-vfs.{ident}/baseline")


def sealed(data):
    line, _, rest = data.partition(b"\n")
    return data + hashlib.sha256(rest + line + b"\n").digest()


def forge(ident, **changes):
    """The same record with other claims, and a hash that fits."""
    head, _, rest = baseline(ident).read_bytes()[:-32].partition(b"\n")
    baseline(ident).write_bytes(sealed(json.dumps({**json.loads(head), **changes}).encode() + b"\n" + rest))


def settled():
    """A file has to be a tick older than its layer."""
    time.sleep(.05)


# 1. A fork must not take the project as it is now for its baseline.
settled()
source = layer("sed -i 's/^line 3$/three/' edit.txt; sed -i 's/^line 3$/three/' both.txt")
(project / "edit.txt").write_bytes(lines + b"mine\n")
settled()
fork = bash('m.vfs fork "$1"', source).stdout.decode().strip()
again = bash('m.vfs fork "$1"', fork).stdout.decode().strip()
layers += [again, fork]
for ident in (source, fork, again):
    files, _ = look(ident)
    got = take(ident, ("edit.txt", files["edit.txt"]["token"], "w"))
    check("a fork keeps the baseline of the layer it came from", files["edit.txt"]["cap"] == "n" and files["both.txt"]["cap"] == "h"
          and got["edit.txt"][0] == "c" and read("edit.txt") == lines + b"mine\n" and baseline(ident).samefile(baseline(source)), (files, got))
bash('m.vfs destroy "$1"', source)
files, _ = look(again)
check("even once that layer is gone", files["both.txt"]["cap"] == "h", files)
reset()

# 2. Old files in a folder that was moved into place.
mine = tmp / "mine"
for name in ("a", "b/c", "theirs"):
    (mine / name).parent.mkdir(parents=True, exist_ok=True)
    (mine / name).write_bytes(b"mine\n")
settled()
live = layer("echo agent >>deep/a; echo agent >>deep/b/c; echo new >deep/added")
whole = layer("rm -r deep; mkdir deep; echo agent >deep/a")
(project / "deep").rename(tmp / "deep.old")
mine.rename(project / "deep")
for ident in (live, whole):
    files, _ = look(ident)
    got = take(ident, *((k, f["token"], "w") for k, f in files.items()))
    check("a folder moved into place is not what the layer started from", len(files) >= 3 and all(f["cap"] == "n" for f in files.values())
          and all(r == "c" for r, _ in got.values()) and [read("deep/" + n) for n in ("a", "b/c", "theirs")] == [b"mine\n"] * 3, (files, got))
shutil.rmtree(project / "deep")
(tmp / "deep.old").rename(project / "deep")
files, _ = look(live)
check("the folder itself, moved back, is", files["deep/a"]["cap"] == "h" and files["deep/added"]["cap"] == "w", files)

# Without a record that holds up, a live layer can only be viewed.
good = baseline(live).read_bytes()
head = json.loads(good.partition(b"\n")[0])
other = good[:-40] + bytes([good[-40] ^ 1]) + good[-39:]
for name, how, why in (
        ("made by an older cinnamon", lambda: baseline(live).unlink(), "no record"),
        ("damaged", lambda: baseline(live).write_bytes(other), "damaged"),
        ("cut short", lambda: baseline(live).write_bytes(good[:len(good) // 2]), "damaged"),
        ("another project's", lambda: forge(live, root="/elsewhere"), "damaged"),
        ("a clock set back", lambda: forge(live, offset_ns=head["offset_ns"] + 3600 * 10**9), "clock was changed"),
        ("a clock set forward", lambda: forge(live, offset_ns=head["offset_ns"] - 5 * 10**6), "clock was changed"),
        ("a restart", lambda: forge(live, boot="0" * 36), "restarted"),
        ("another disk", lambda: forge(live, dev_minor=head["dev_minor"] + 1), "moved or replaced"),
        ("a filesystem that isn't trusted", lambda: forge(live, why="its filesystem can't be trusted"), "can't be trusted")):
    baseline(live).unlink(missing_ok=True)
    baseline(live).write_bytes(good)
    how()
    files, _ = look(live)
    got = take(live, *((k, f["token"], "w") for k, f in files.items()))
    check(f"view only: {name}", len(files) == 3 and all(f["cap"] == "n" and why in f["note"] and f["hunks"] for f in files.values())
          and all(r == "c" for r, _ in got.values()) and read("deep/a") == b"a\n" and read("deep/added") is None, (files, got))
baseline(live).write_bytes(good)
check("and the record is what made the difference", look(live)[0]["deep/a"]["cap"] == "h")
outer = layer("true")
inner = bash('m.vfs run "$1" bash -euc "$2"', outer, f'__cinnamon_exe={CINNAMON}; source "{ROOT}/src/tools/vfs.bash"; id=$(m.vfs create); head -1 /tmp/cinnamon-vfs.$id/baseline; m.vfs destroy $id').stdout
check("a project on an overlay isn't trusted", b"can be trusted" in inner and b"794c7630" in inner, inner)
young = layer("echo agent >>edit.txt")
data = bytearray(baseline(young).read_bytes()[:-32])
data[data.index(b"edit.txt\0") - 17] = ord("r")
baseline(young).write_bytes(sealed(bytes(data)))
files, _ = look(young)
check("nor is a file written right before the layer", files["edit.txt"]["cap"] == "n" and "too shortly" in files["edit.txt"]["note"], files)
reset()

# 4. Exactly what was accepted, for the project as it was shown.
settled()
snap = layer("sed -i 's/^line 3$/three/; s/^line 30$/thirty/' edit.txt both.txt; echo x >new", "--source")
(project / "edit.txt").write_bytes(lines.replace(b"line 3\n", b"three\n"))
files, _ = look(snap)
(project / "edit.txt").write_bytes(lines)
(project / "both.txt").chmod(0o600)
(project / "new").write_bytes(b"mine\n")
got = take(snap, ("edit.txt", files["edit.txt"]["token"], "w"), ("both.txt", files["both.txt"]["token"], "0"), ("new", files["new"]["token"], "w"))
check("a hunk that was in the project already isn't put back after it's reverted", [h[0][0] for h in files["edit.txt"]["hunks"]] == ["a", "o"]
      and got["edit.txt"] == ("c", "changed since you reviewed it") and read("edit.txt") == lines, got)
check("a new mode or a new file there stops it too", got["both.txt"][0] == got["new"][0] == "c" and read("both.txt") == lines and read("new") == b"mine\n", got)
files, _ = look(snap)
got = take(snap, ("edit.txt", files["edit.txt"]["token"], "7"), ("both.txt", files["both.txt"]["token"], "1"))
check("and only hunks that were offered are taken", got["edit.txt"][0] == "c" and got["both.txt"][0] == "m"
      and read("both.txt") == lines.replace(b"line 30\n", b"thirty\n"), got)
reset()

# 5. More files than there are descriptors, 7. and a name like an option.
settled()
many = layer("for i in {1..150}; do mkdir -p many/$i; echo $i >many/$i/f; done; echo x >./--apply", "--read-only", "--*")
files, _ = look(many)
stdin = b"\0".join(os.fsencode(x) for k, f in files.items() for x in (k, f["token"], "w")) + b"\0\n"
r = bash('ulimit -n 40; m.vfs review "$1" take', many, stdin=stdin)
check("many files need few descriptors", len(files) == 151 and all(read(f"many/{i}/f") == b"%d\n" % i for i in range(1, 151)) and b"Too many" not in r.stdout)
check("a file named --apply is covered by the policy", files["--apply"]["cap"] == "n" and "read-only by policy" in files["--apply"]["note"] and read("--apply") is None, files["--apply"])
reset()

# 6. Killed, at the worst moments. The next look tidies up.
settled()
live = layer("for f in edit both clash; do echo agent >>$f.txt; done; rm gone.txt")
files, _ = look(live)
pick = lambda *names: [(n, files[n]["token"], "w") for n in names]
hooked(live, "def keep(*_): os.kill(os.getpid(), 9)", *pick("edit.txt"), ok=False)
check("a kill while staging leaves nothing", not strays() and read("edit.txt") == lines)
named = """
real_publish = publish
def publish(*a):
    real_publish(*a)
    os.kill(os.getpid(), 9)
"""
hooked(live, named, *pick("edit.txt"), ok=False)
check("a kill before the swap leaves a copy", len(strays()) == 1 and read("edit.txt") == lines)
look(live, "summary")
check("which the next look removes", not strays() and not kept() and not Path(f"/tmp/cinnamon-vfs.{live}/staging").exists())
swap = """
real_rename = rename
def rename(a, old, b, new, flags):
    if flags == EXCHANGE or new.startswith(STAGED):
        USER
    real_rename(a, old, b, new, flags)
    os.kill(os.getpid(), 9)
"""
hooked(live, swap.replace("USER", "pass"), *pick("edit.txt"), ok=False)
check("a kill right after the swap leaves the old version", len(strays()) == 1 and read("edit.txt") == lines + b"agent\n")
look(live, "summary")
check("which was accepted, so it goes", not strays() and not kept() and read("edit.txt") == lines + b"agent\n")
for name in ("both.txt", "gone.txt"):
    hooked(live, swap.replace("USER", f"with open(root + '/{name}', 'ab') as f: f.write(b'mine\\n')"), *pick(name), ok=False)
    r = bash(PROGRAM, live, "destroy" if name == "gone.txt" else "summary")
    check("but an edit nobody has seen gets a name", r.returncode == 0 and not strays() and len(kept()) == 1
          and kept()[0].name.startswith(name + ".cinnamon-kept-") and kept()[0].read_bytes().endswith(b"mine\n"), (r.stderr, kept()))
    if name == "both.txt":
        said = look(live)[1]["K"]
        kept()[0].unlink()
        check("which is said for as long as it's there", said.startswith("both.txt.cinnamon-kept-") and "K" not in look(live)[1], said)
    else: kept()[0].unlink()
check("even when the layer is destroyed first", not Path(f"/tmp/cinnamon-vfs.{live}").exists())
reset()

settled()
many = layer("mkdir many; for i in {1..1500}; do echo $i >many/$i; done; for i in {1..60}; do echo >>many/$i; done")
files, _ = look(many)
stdin = b"\0".join(os.fsencode(x) for k, f in files.items() for x in (k, f["token"], "w")) + b"\0\n"
for sent in (15, 9):
    proc = subprocess.Popen(["bash", "-o", "pipefail", "-c", HEAD + PROGRAM, "review", many, "take"], cwd=project, env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    proc.stdin.write(stdin)
    proc.stdin.close()
    first = proc.stdout.read(1)
    os.killpg(proc.pid, sent)
    said = records(first + proc.stdout.read())
    proc.stderr.read()
    code = proc.wait()
    done = sum(k == "R" and v == b"a" for k, v in said)
    if sent == 15:
        check("asked to stop, it finishes the file it's on and names the rest", code == 0 and said[-1][0] == "E" and 0 < done < 1500 and not strays()
              and sum(k == "n" and b"out of time" in v for k, v in said) == 1500 - done, (code, done, said[-3:]))
    shutil.rmtree(project / "many")
look(many, "summary")
check("and a kill leaves nothing for long", not strays() and not kept())
reset()

# The same edit has to survive any other way a layer goes, and be said.
def displaced(ident, name="both.txt"):
    """A review killed right after it swapped out an edit nobody has seen."""
    files, _ = look(ident)
    hooked(ident, swap.replace("USER", f"with open(root + '/{name}', 'ab') as f: f.write(b'mine\\n')"), (name, files[name]["token"], "w"), ok=False)
    assert len(strays()) == 1, strays()


def journal(ident):
    return Path(f"/tmp/cinnamon-vfs.{ident}/staging")


settled()
live = layer("echo agent >>both.txt")
displaced(live)
r = bash('m.vfs destroy "$1"', live)
check("a plain destroy gives an unseen edit a name, and says which", not strays() and len(kept()) == 1 and kept()[0].read_bytes() == lines + b"mine\n"
      and kept()[0].name.encode() in r.stderr and not Path(f"/tmp/cinnamon-vfs.{live}").exists(), (r.stderr, strays()))
kept()[0].unlink()
reset()
settled()
live = layer("echo agent >>both.txt")
displaced(live)
look(live, "summary")
r = bash('m.vfs destroy "$1"', live)
check("one that was set aside earlier is said again before the notes on it go", len(kept()) == 1 and kept()[0].name.encode() in r.stderr, r.stderr)
kept()[0].unlink()
reset()
settled()
live = layer("echo agent >>deep/a")
displaced(live, "deep/a")
(project / "deep").rename(project / "moved")
said = look(live)[1]
check("an edit whose folder was moved isn't forgotten", len(strays()) == 1 and journal(live).exists() and any("may still be .cinnamon-merge-" in x for x in said.get("W", [])), said)
r = bash('m.vfs destroy "$1"', live)
check("and destroying says where to look", strays()[0].encode() in r.stderr and next(project.rglob(".cinnamon-merge-*")).read_bytes() == b"a\nmine\n", r.stderr)
reset()
settled()
live = layer("echo agent >>deep/a")
displaced(live, "deep/a")
(project / "deep").chmod(0o500)
r = bash('m.vfs destroy "$1"', live, ok=False)
check("a layer isn't destroyed while its folder can't be written", r.returncode != 0 and b"not destroyed" in r.stderr and journal(live).exists() and len(strays()) == 1, r.stderr)
(project / "deep").chmod(0o700)
r = bash('m.vfs destroy "$1"', live)
check("and is once it can", len(kept()) == 1 and not strays() and kept()[0].read_bytes() == b"a\nmine\n", r.stderr)
kept()[0].unlink()
reset()
outer = layer("true")
inner = layer("echo x >x", extra={"CINNAMON_VFS_ID": outer})
journal(inner).write_text("x\n")
r = bash('m.vfs destroy "$1"', inner, ok=False)
check("nor from outside the layer that its notes are about", r.returncode != 0 and outer.encode() in r.stderr and journal(inner).exists(), r.stderr)
journal(inner).unlink()

# Its journal is only believed about what could be its own, in this project.
settled()
live = layer("echo agent >>both.txt; echo agent >>deep/a")
outside = tmp / "outside"
outside.mkdir()
staged = ".cinnamon-merge-" + "a" * 24
goods = dict(folder=str(project), tmp=staged, name="both.txt", old=hashlib.sha256(b"victim\n").hexdigest(), new="0" * 64)
(project / "way").symlink_to(outside)
(project / ".git" / staged).write_bytes(b"victim\n")
bad = [{**goods, **x} for x in (
    dict(folder=str(outside)), dict(folder=str(project) + "/../outside"), dict(folder=str(project) + "-x"), dict(folder=str(project) + "/.git"),
    dict(folder=str(project) + "/"), dict(folder=str(project) + "/./deep"), dict(folder="deep"), dict(folder=None), dict(folder="/"), dict(folder=str(project) + "\0"),
    dict(name="../../outside/evil"), dict(name=".."), dict(name=""), dict(name=".git"), dict(name="a\0b"), dict(name=7), dict(name="\ud800"),
    dict(tmp="../outside/" + staged), dict(tmp="edit.txt"), dict(tmp=staged + "\n"), dict(tmp=".cinnamon-merge-"), dict(tmp=[staged]),
    dict(old=None), dict(old="x"), dict(new=5), dict(new=""), dict(extra="x"))]
bad += [{k: v for k, v in goods.items() if k != gone} for gone in goods] + [None, [], [goods], "x", 3, {}]
for place in (outside, project, project / "deep"): (place / staged).write_bytes(b"victim\n")
(outside / "keep").write_bytes(b"keep\n")
raw_rows = [json.dumps(x) for x in bad] + ["{", "[" * 100000, "\udcff"]
def everything():
    return {str(p): p.read_bytes() for top in (outside, project) for p in top.rglob("*") if p.is_file() and not p.is_symlink()}
before = everything()
for row in raw_rows:
    journal(live).write_bytes(row.encode("utf-8", "surrogateescape") + b"\n")
    files, totals = look(live)
    assert set(files) >= {"both.txt", "deep/a"} and everything() == before and any("damaged" in x for x in totals["W"]), (row[:200], totals)
journal(live).write_bytes(b"\n".join(x.encode("utf-8", "surrogateescape") for x in raw_rows))
look(live)
check("a journal with any field wrong, or missing, moves and deletes nothing", everything() == before and not journal(live).exists())
journal(live).write_text(json.dumps({**goods, "folder": str(project / "way")}) + "\n")
look(live)
check("nor does one that leads out through a link", everything() == before)
for name in ("staging", "rescued"):
    path = Path(f"/tmp/cinnamon-vfs.{live}") / name
    for how in ("symlink_to", "hardlink_to"):
        path.unlink(missing_ok=True)
        # Not on the same disk, so the hard link leads to another file.
        (path.parent / "elsewhere").write_bytes(b"keep\n")
        getattr(path, how)(outside / "keep" if how == "symlink_to" else path.parent / "elsewhere")
        r = bash('m.vfs review "$1" list', live, ok=False)
        assert r.returncode != 0 and b"Traceback" not in r.stderr and everything() == before and (path.parent / "elsewhere").read_bytes() == b"keep\n", (name, how, r.stderr)
    path.unlink()
check("nor is a link in place of the layer's own files followed", (outside / "keep").read_bytes() == b"keep\n")
Path(f"/tmp/cinnamon-vfs.{live}/rescued").write_text("\n".join(json.dumps(x) for x in (str(outside / "keep"), str(project / "edit.txt"), 5, None, {})) + "\n{\n")
check("nor are other files said to be set aside", "K" not in look(live)[1])
journal(live).write_text(json.dumps(goods) + "\n")
look(live)
check("while a sound entry still does its work", not (project / staged).exists() and (project / "deep" / staged).exists() and (project / ".git" / staged).exists())
r = bash('m.vfs destroy "$1"', live)
check("and destroying says that notes were damaged", b"damaged" in r.stderr and (outside / staged).exists(), r.stderr)
(project / ".git" / staged).unlink()
(project / "deep" / staged).unlink()
reset()

# What's in place of the old version is on the disk before that goes.
settled()
live = layer("echo agent >>both.txt")
files, _ = look(live)
order = tmp / "order"
hooked(live, """
real_sync, real_unlink, real_rename = os.fsync, os.unlink, rename
def told(what, real):
    def run(*a, **k):
        with open(os.environ['ORDER'], 'a') as f: f.write(what + ' ')
        return real(*a, **k)
    return run
os.fsync, rename = told('sync', os.fsync), told('swap', rename)
def dropped(name, **k):
    if str(name).startswith(STAGED):
        with open(os.environ['ORDER'], 'a') as f: f.write('drop ')
    return real_unlink(name, **k)
os.unlink = dropped
""", ("both.txt", files["both.txt"]["token"], "w"), extra={"ORDER": str(order)})
check("new contents are on the disk before the old version is removed", order.read_text().split() == ["sync", "swap", "drop"], order.read_text())
reset()

# Nothing ignored is offered, also where the project's Git can't tell.
def commit_all(where):
    bash("git add -A; git -c user.name=t -c user.email=t@localhost commit -qm more", cwd=where)


parts = tmp / "with submodules"
for name in ("one", "two"):
    (tmp / name).mkdir()
    (tmp / name / "f").write_bytes(b"f\n")
    (tmp / name / ".gitignore").write_bytes(b"*.key\n")
    bash("git init -q", cwd=tmp / name)
    commit_all(tmp / name)
(parts / "pkg").mkdir(parents=True)
(parts / "pkg/f").write_bytes(b"f\n")
(parts / ".gitignore").write_bytes(b".env\n")
bash("git init -q; for i in one two; do git -c protocol.file.allow=always submodule --quiet add ../$i sm/$i; done", cwd=parts, extra={"GIT_ALLOW_PROTOCOL": "file"})
commit_all(parts)
bash("git submodule --quiet deinit -f sm/two", cwd=parts)
(parts / "away").symlink_to("pkg")
settled()
secret = "echo f >>sm/one/f; echo k >sm/one/a.key; echo k >pkg/.env; echo k >pkg/new; echo k >':(top)odd'; mkdir sm/two/d; echo k >sm/two/.env; echo k >sm/two/d/x"
for flags in ((), ("--snapshot",)):
    ident = layer(secret, *flags, cwd=parts)
    files, totals = look(ident)
    offered = {k for k, f in files.items() if f["cap"] != "n"}
    check("an ignored file isn't offered beside a change in a submodule", offered == {"sm/one/f", "pkg/new", ":(top)odd"} and int(totals["I"]) == 2
          and not {"pkg/.env", "sm/one/a.key"} & set(files), (files, totals))
    check("in a submodule that isn't there to ask, all is view only, without its lines", all("couldn't say" in files[k]["note"] and not files[k]["hunks"]
          and files[k]["token"] == "0" for k in ("sm/two/.env", "sm/two/d")), files)
    (parts / ".gitignore").write_bytes(b".env\nnew\n")
    got = take(ident, *((k, f["token"], "w") for k, f in files.items()), ("pkg/.env", "0", "w"))
    check("nor is one applied that's ignored by now", got["sm/one/f"][0] == "m" and got["pkg/new"] == ("c", "ignored by Git") == got["pkg/.env"] and got["sm/two/.env"][0] == "c"
          and not (parts / "pkg/new").exists() and not (parts / "pkg/.env").exists(), got)
    (parts / ".gitignore").write_bytes(b".env\n")
    (parts / ":(top)odd").unlink()
    (parts / "sm/one/f").write_bytes(b"f\n")
    settled()
ident = layer(secret, cwd=parts)
(parts / ".git/HEAD").rename(tmp / "HEAD")
files, _ = look(ident)
check("nor anything at all when Git can't answer", {"pkg", "sm", ":(top)odd"} <= set(files) and all(f["cap"] == "n" and not f["hunks"] for f in files.values()), files)
(tmp / "HEAD").rename(parts / ".git/HEAD")
plain = tmp / "plain"
plain.mkdir()
(plain / "f").write_bytes(b"f\n")
settled()
files, _ = look(layer("echo x >new; echo x >>f", cwd=plain))
check("a folder without Git has nothing that's ignored", {k: f["cap"] for k, f in files.items()} == {"new": "w", "f": "h"}, files)

# A program that has a file mapped can change it without a new change time.
def mapped(where, flags=()):
    where.mkdir(exist_ok=True)
    (where / "f").write_bytes(b"one\n\n\ntwo\n")
    settled()
    with open(where / "f", "r+b") as f: view = mmap.mmap(f.fileno(), 0)
    # The page is writable from here on, until it's written out.
    view[0:1] = b"O"
    settled()
    before = (where / "f").stat().st_ctime_ns
    ident = layer("sed -i 's/two/agent/' f", *flags, cwd=where)
    view[0:3] = b"ME!"
    view.close()
    files, _ = look(ident)
    got = take(ident, ("f", files["f"]["token"], "w"))
    return (where / "f").stat().st_ctime_ns != before, files["f"], got["f"], (where / "f").read_bytes()


moved, f, got, data = mapped(tmp / "mapped")
check("an edit through a mapping that's older than the layer is noticed", moved and f["cap"] == "n" and got[0] == "c" and data == b"ME!\n\n\ntwo\n", (moved, f, got, data))
if memory:
    moved, f, got, data = mapped(memory / "live")
    check("on tmpfs, where it can't be, a live layer is view only", not moved and f["cap"] == "n" and "can be trusted" in f["note"]
          and got[0] == "c" and data == b"ME!\n\n\ntwo\n", (moved, f, got, data))
    moved, f, got, data = mapped(memory / "copy", ("--snapshot",))
    check("while a snapshot merges with it", f["cap"] == "h" and data == b"ME!\n\n\nagent\n", (f, got, data))

# Making a layer mustn't wait for a huge project, however it's laid out.
def made(where):
    began = time.monotonic()
    ident = bash("m.vfs create", cwd=where).stdout.decode().strip()
    took = time.monotonic() - began
    layers.append(ident)
    return took, json.loads(baseline(ident).read_bytes().partition(b"\n")[0])


usual = min(made(plain)[0] for _ in range(3))
# Where listing them takes the time, and where opening them does; which of the
# two that is depends on how fast the build is.
for thousands in (100, 300):
    wide = tmp / "wide"
    subprocess.run([sys.executable, "-c", "import os, sys\nfor i in range(int(sys.argv[2])):\n for j in range(1000): os.makedirs(f'{sys.argv[1]}/{i}/{j}')", str(wide), str(thousands)], check=True)
    took, head = made(wide)
    check(f"{thousands},000 empty folders stay within the time limit", took - usual < .4 + .25 and (head["cut"] or took - usual < .4), (took, usual, head))
    shutil.rmtree(wide)

# Someone still writing.
settled()
live = layer("echo agent >>edit.txt; echo agent >>both.txt; rm gone.txt")
files, _ = look(live)
with open(project / "edit.txt", "ab") as f, open(project / "gone.txt", "r+b") as g:
    view = mmap.mmap(g.fileno(), 0)
    g.close()
    got = take(live, *((k, x["token"], "w") for k, x in files.items()))
    f.write(b"mine\n")
    view[:1] = b"B"
    view.close()
check("a file that's open for writing, or mapped, is left alone", got["edit.txt"] == got["gone.txt"] == ("c", "another program has it open for writing")
      and got["both.txt"][0] == "m" and read("edit.txt") == lines + b"mine\n" and read("gone.txt") == b"Bye\n", got)
reset()

# Every step of a commit, with the user busy in between. Whatever they
# wrote has to be somewhere they'd find it, whichever way they save.
USER = r"""
import random
rng, serial, held, log = random.Random(int(os.environ['SEED'])), [0], [], open(os.environ['LOG'], 'ab', buffering=0)
odds = float(os.environ['ODDS'])

def user(rel):
    if not rel or rng.random() > odds: return
    serial[0] += 1
    path, mark = root + '/' + rel, b'mark-%s-%d;\n' % (os.environ['SEED'].encode(), serial[0])
    # Saving a new file over one they still write to would be their own loss.
    how = rng.choice(('append', 'rewrite', 'hold') if held else ('append', 'save', 'rewrite', 'recreate', 'hold'))
    try:
        with open(path, 'rb') as f: old = f.read()
    except OSError: old = b''
    if how == 'append':
        with open(path, 'ab') as f: f.write(mark)
    elif how == 'hold':
        held.append((open(path, 'ab', buffering=0), mark))
    elif how == 'rewrite':
        with open(path, 'wb') as f: f.write(old + mark)
    else:
        with open(path + '.new', 'wb') as f: f.write(old + mark)
        if how == 'recreate':
            with contextlib.suppress(FileNotFoundError): os.unlink(path)
        os.replace(path + '.new', path)
    log.write(rel.encode() + b'\0' + mark)

now = ['']
def around(real, before=True, after=True):
    def step(*a, **k):
        if before: user(now[0])
        try: return real(*a, **k)
        finally:
            if after: user(now[0])
    return step
# A lease is held after `steady`, and this process can't wait for itself.
rename, steady, check, nearest = around(rename), around(steady, after=False), around(check), around(nearest)
drop, jot, publish = around(drop), around(jot), around(publish)
real_commit = commit
def commit(rel, *a):
    now[0] = rel
    try: return real_commit(rel, *a)
    finally:
        while held:
            f, mark = held.pop()
            f.write(mark)
            f.close()
"""


def survived(log, names):
    files = {n: (read(n) or b"") + b"".join(p.read_bytes() for p in kept() if p.name.startswith(n.split("/")[-1] + ".")) for n in names}
    return [row for row in log.read_bytes().split(b"\n") if row and row.split(b"\0")[1] not in files[row.split(b"\0")[0].decode()]]


tally = collections.Counter()
seeds = [int(x) for x in os.environ.get("REVIEW_SEEDS", "").split()] or [1, 2, 3, 4, 5, 6]
for seed in seeds:
    for n in range(60):
        (project / f"r{n:02}").write_bytes(lines)
    settled()
    ident = layer("for i in {00..39}; do sed -i 's/^line 9$/nine/' r$i; done; rm r4? r50; for i in {60..75}; do echo new >r$i; done", *(["--source"] if seed % 2 else []))
    files, _ = look(ident)
    names = sorted(files)
    log = tmp / f"log{seed}"
    r, got = hooked(ident, USER, *((n, files[n]["token"], "w") for n in names), extra={"SEED": str(seed), "ODDS": [".04", ".15", ".4"][seed % 3], "LOG": str(log)})
    check(f"no edit made during a commit is lost, seed {seed}", len(got) == 67 and not survived(log, names) and not strays(), (survived(log, names), got))
    marked = {row.split(b"\0")[0].decode() for row in log.read_bytes().split(b"\n") if row}
    want = lambda n: lines.replace(b"line 9\n", b"nine\n") if n < "r40" else None if n < "r60" else b"new\n"
    check(f"and files left in peace get exactly what was accepted, seed {seed}", all(got[n][0] in "amd" and read(n) == want(n) for n in names if n not in marked))
    tally.update(r[0] for r in got.values())
    tally["kept"] += len(kept())
    for p in kept(): p.unlink()
    reset()
check("those runs met every outcome", len(seeds) < 6 or all(tally[k] for k in ("a", "m", "d", "c", "kept")), tally)

# The same with a user who really runs at the same time, against the clock.
EDITOR = r"""
import os, random, sys, time
root, log, seed = sys.argv[1], open(sys.argv[2], 'ab', buffering=0), int(sys.argv[3])
rng, n = random.Random(seed), 0
print('up', flush=True)
while os.getppid() == int(sys.argv[4]) and not os.path.exists(sys.argv[2] + '.stop'):
    n += 1
    rel, mark = 'r%02d' % rng.randrange(60), b'live-%d-%d;\n' % (seed, n)
    path = root + '/' + rel
    try:
        if n % 3:
            # An editor that appends keeps it open for a while.
            fd = os.open(path, os.O_WRONLY | os.O_APPEND)
            if n % 2: time.sleep(rng.random() / 500)
            os.write(fd, mark)
            os.close(fd)
        else:
            with open(path, 'rb') as f: old = f.read()
            with open(root + '/.new', 'wb') as f: f.write(old + mark)
            # Only this user saves, so whatever changed in between was a swap.
            os.rename(root + '/.new', path)
        log.write(rel.encode() + b'\0' + mark)
    except FileNotFoundError: pass
    time.sleep(rng.random() / 300)
"""
raced = collections.Counter()
for seed in (seeds[0], seeds[0] + 100, seeds[0] + 200):
    for n in range(60):
        (project / f"r{n:02}").write_bytes(lines)
    settled()
    ident = layer("for i in {00..39}; do sed -i 's/^line 9$/nine/' r$i; done; rm r4? r5?", *(["--source"] if seed % 2 else []))
    files, _ = look(ident)
    log = tmp / f"live{seed}"
    editor = subprocess.Popen([sys.executable, "-c", EDITOR, str(project), str(log), str(seed), str(os.getpid())], stdout=subprocess.PIPE)
    editor.stdout.readline()
    got = take(ident, *((n, f["token"], "w") for n, f in files.items()))
    Path(str(log) + ".stop").touch()
    editor.wait()
    check(f"no edit from another process is lost, seed {seed}", not survived(log, files) and not strays() and editor.returncode == 0, (survived(log, files), got))
    raced.update(r[0] for r in got.values())
    for p in kept(): p.unlink()
    reset()
check("some of those files were taken and some refused", (raced["m"] or raced["d"]) and raced["c"], raced)


# The overlay itself. The provider is a stand-in, and nothing should ask it.
class Provider(BaseHTTPRequestHandler):
    asked = []

    def log_message(self, *args): pass

    def do_GET(self):
        body = b'{"data": [{"id": "mock-1"}]}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        self.asked.append(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_error(500)


server = HTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = [CINNAMON, "--base-url", f"http://127.0.0.1:{server.server_port}/v1", "--model", "mock-1"]


class Screen:
    """Enough of a terminal to read the overlay back. A sequence it doesn't
    know is a failure, since a layer's text could have put it there."""
    def __init__(self, rows, cols):
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

        def claim():
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        self.proc = subprocess.Popen(base, cwd=project / "deep", env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=claim)
        os.close(slave)
        self.raw = self.partial = b""
        self.size(rows, cols)

    def size(self, rows, cols):
        self.rows, self.cols, self.r, self.c = rows, cols, 0, 0
        self.grid = [[" "] * cols for _ in range(rows)]

    def resize(self, rows, cols):
        self.size(rows, cols)
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def send(self, data):
        os.write(self.master, data.encode())

    def lines(self):
        return ["".join(x).rstrip() for x in self.grid]

    def feed(self, data):
        self.raw += data
        data = self.partial + data
        cut = re.search(rb"(?:\x1b(?:\[[?<>=0-9;]*|\][^\x07\x1b]*\x1b?)?|[\xc0-\xff][\x80-\xbf]{0,2})$", data)
        if cut and cut.group()[0] != 0x1b:
            try: cut.group().decode(); cut = None
            except UnicodeDecodeError: pass
        self.partial = data[cut.start():] if cut else b""
        s, i = data[:cut.start() if cut else None].decode("utf-8", "replace"), 0
        while i < len(s):
            if s[i] == "\x1b":
                m = re.compile(r"\x1b\[([?<>=0-9;]*)([A-Za-z@`])|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[78=>]").match(s, i)
                assert m, repr(s[i:i + 20])
                i = m.end()
                if not m[2] or m[1][:1] in ("?", "<", ">", "="): continue
                nums = [int(x or 0) for x in m[1].split(";")]
                n = max(1, nums[0])
                if m[2] == "A": self.r = max(0, self.r - n)
                elif m[2] == "B": self.r = min(self.rows - 1, self.r + n)
                elif m[2] == "C": self.c = min(self.cols - 1, self.c + n)
                elif m[2] == "G": self.c = n - 1
                elif m[2] == "H": self.r, self.c = min(n, self.rows) - 1, max(1, nums[1] if len(nums) > 1 else 1) - 1
                elif m[2] == "K": self.grid[self.r][self.c:] = [" "] * (self.cols - self.c)
                elif m[2] == "J" and nums[0] == 2: self.grid = [[" "] * self.cols for _ in range(self.rows)]
                elif m[2] == "J" and nums[0] == 0:
                    self.grid[self.r][self.c:] = [" "] * (self.cols - self.c)
                    for r in range(self.r + 1, self.rows): self.grid[r] = [" "] * self.cols
                continue
            ch, i = s[i], i + 1
            if ch == "\r": self.c = 0
            elif ch == "\n":
                if self.r == self.rows - 1: self.grid = self.grid[1:] + [[" "] * self.cols]
                else: self.r += 1
            elif ch >= " " and self.c < self.cols:
                self.grid[self.r][self.c] = ch
                self.c += 2 if unicodedata.east_asian_width(ch) in "WF" else 1

    def until(self, needle, settle=.15, timeout=15):
        """The screen once it has `needle`, or passes it as a check, and is still."""
        ready = needle if callable(needle) else lambda x: any(needle in y for y in x)
        end, met = time.time() + timeout, None
        while True:
            if select.select([self.master], [], [], .02)[0]:
                try: self.feed(os.read(self.master, 65536))
                except OSError: raise AssertionError(self.raw[-3000:].decode("utf-8", "replace")) from None
                met = met and time.time()
            if not met and ready(self.lines()): met = time.time()
            if met and time.time() - met >= settle:
                if ready(self.lines()): return self.lines()
                met = None
            if time.time() > end: raise AssertionError(f"no {needle!r}:\n" + "\n".join(self.lines()))

    def row(self, needle):
        return next(i for i, x in enumerate(self.lines()) if needle in x)

    def mouse(self, button, row, col=6):
        self.send(f"\x1b[<{button};{col + 1};{row + 1}M\x1b[<{button};{col + 1};{row + 1}m")

    def reach(self, *texts):
        """Down until the row with the cursor has all of these."""
        for _ in range(400):
            if any("› " in x and all(t in x for t in texts) for x in self.lines()): return
            self.send("\x1b[B")
            self.until(lambda x: True, .03)
        raise AssertionError((texts, self.lines()))


def listed(count):
    return lambda x: sum(any(f in y for f in ("just now ·", "m ago ·")) for y in x) >= count and not any("reading" in y for y in x)


for ident in layers:
    if Path(f"/tmp/cinnamon-vfs.{ident}/registry.json").exists(): bash('m.vfs destroy "$1"', ident)
subprocess.run([CINNAMON, "settings", "trust", "add"], cwd=project / "deep", env=env, check=True, capture_output=True)
s = Screen(30, 100)
s.until("Ask cinnamon…", .5)
s.send("/review\r")
s.until("No subagent layers to review")
check("/review says when there's nothing to review", True)

time.sleep(.05)
live = layer("sed -i 's/^line 3$/three/' edit.txt; echo late >fresh")
snap = layer(edits, "--source", extra={"CINNAMON_AGENT_ID": "child\x1b]0;owned\x07"})
nested = layer("echo x >x", extra={"CINNAMON_VFS_ID": live})
other = tmp / "other"
other.mkdir()
elsewhere = bash("m.vfs create", cwd=other).stdout.decode().strip()
layers.append(elsewhere)
busy = layer("echo x >x")
holder = subprocess.Popen(["flock", "-o", f"/tmp/cinnamon-vfs.{busy}", "sleep", "60"], start_new_session=True)
time.sleep(.2)
(project / "clash.txt").write_bytes(lines.replace(b"line 30\n", b"mine\n"))
s.send("/review\r")
seen = s.until(listed(4))
at = {k: next(i for i, x in enumerate(seen) if k + "  " in x) for k in (live, snap, busy, nested)}
check("the list has each layer's age, owner, kind and files, and only this project's",
      "2 files · just now · live · started by hand" in seen[at[live]] and "edit.txt, fresh" in seen[at[live] + 1]
      and "19 files" in seen[at[snap]] and "snapshot · from child\\x1b]0;owned\\x07" in seen[at[snap]]
      and "busy" in seen[at[busy]] and f"made inside layer {live}" in seen[at[nested] + 1]
      and not any(elsewhere in x for x in seen), seen)
s.mouse(0, at[busy])
s.send("\r")
seen = s.until(lambda x: any("it can be reviewed when that ends" in y and "↵" not in y for y in x[at[busy] + 2:]))
check("a busy layer is shown but doesn't open", any("Review subagent layers" in x for x in seen), seen)
os.killpg(holder.pid, 9)
holder.wait()

s.mouse(0, at[snap])
s.send("\r")
s.until("[ ]")
s.send("\x1b[F")
s.until("ignored by Git")
s.send("\x1b[H")
s.until("[ ]")
s.reach("changed", "edit.txt")
s.send("\t")
s.until(lambda x: any("›" in y and "@@ line 1" in y for y in x))
s.send("y")
s.until("1 accepted")
s.send("n")
seen = s.until("1 accepted · 1 rejected")
hunk = next(i for i, x in enumerate(seen) if "›" in x and "@@ line" in x)
s.mouse(0, hunk)
seen = s.until("2 accepted · 1 rejected")
check("y and n go down the hunks, and a click ticks one", "[✓]" in seen[hunk], seen)
s.mouse(65, hunk)
s.until(lambda x: x != seen)
s.send("\x1b[H")
s.until("[ ]")
s.reach("changed", "clash.txt")
s.send("Y")
seen = s.until("4 accepted")
check("a whole file leaves out what conflicts", any("Without the 1 that conflict" in x for x in seen), seen)
s.reach("added", "odd")
s.send("Y")
s.until("5 accepted")
s.send("\r")
seen = s.until("Apply 3 files to the project?")
check("the question names what will be applied, and how much of it",
      any("edit.txt · 2 of 3 hunks" in x for x in seen) and any("clash.txt · 2 of 3 hunks" in x for x in seen)
      and any("odd\\x1b[31m\\n\\xffname" in x for x in seen), seen)
check("nothing is written before Enter", read("edit.txt") == lines and read("clash.txt") == lines.replace(b"line 30\n", b"mine\n"))
s.send("\r")
seen = s.until("/undo takes this back.")
want = lines.replace(b"line 3\n", b"three\n").replace(b"line 55\n", b"fifty-five\n")
check("the accepted hunks are in the project, and the layer is kept",
      read("edit.txt") == want and read("clash.txt") == want.replace(b"line 30\n", b"mine\n") and read("gone.txt") == b"bye\n"
      and Path(f"/tmp/cinnamon-vfs.{snap}").is_dir() and any("Applied 3 files" in x for x in seen), seen)
s.send("/undo\r")
s.until("Undo the last turn's changes to 3 files?")
s.send("\r")
s.until("Undid 3 files")
check("/undo takes a review back", read("edit.txt") == lines and read("clash.txt") == lines.replace(b"line 30\n", b"mine\n")
      and not any(p.name.startswith("odd") for p in project.iterdir()))
bash('m.vfs destroy "$1"; m.vfs destroy "$2"; m.vfs destroy "$3"', live, busy, nested)

# 3. What /undo can't take back is said before, and isn't promised after.
(project / "bulk").write_bytes(b"x\n" * 6_000_000)
bulk = layer("echo y >>bulk; sed -i 's/^line 3$/three/' edit.txt", "--source")
s.send("/review\r")
s.until(listed(2))
s.mouse(0, s.row(bulk))
s.send("\r")
s.until("so /undo can't take it back")
s.send("Y")
s.until("1 accepted")
s.send("Y")
s.until("2 accepted")
s.send("\r")
seen = s.until("Apply 2 files")
check("the question says what /undo can't take back", any("/undo can't take back 1 of these" in x for x in seen) and any("bulk · not by /undo" in x for x in seen), seen)
s.send("\r")
seen = s.until("/undo takes this back, except 1: bulk")
check("and the answer claims no more than it does", read("bulk").endswith(b"x\ny\n") and b"three" in read("edit.txt"), seen)
s.send("/undo\r")
s.until("Undo the last turn's changes to 1 file?")
s.send("\r")
s.until("Undid 1 file")
check("which /undo then shows", read("edit.txt") == lines and read("bulk").endswith(b"x\ny\n"))
bash('m.vfs destroy "$1"; rm bulk', bulk)

# A project edit between reading the diff and applying it. The files here
# were just written, and a live layer trusts only what's older than it.
time.sleep(.05)
live = layer("sed -i 's/^line 3$/three/' edit.txt; echo late >fresh")
s.send("/review\r")
s.until(listed(2))
s.mouse(0, s.row(live))
s.send("\r")
s.until("it kept no copy")
s.send("Y")
s.until("1 accepted")
s.send("Y")
s.until("2 accepted")
(project / "edit.txt").write_bytes(lines + b"mine\n")
s.send("\r")
s.until("Apply 2 files")
s.send("\r")
seen = s.until("/review shows what's left")
check("a file edited meanwhile is reported and left alone, the other applied",
      read("edit.txt") == lines + b"mine\n" and read("fresh") == b"late\n"
      and any("left alone" in x and "edit.txt" in x and "changed in the project since" in x for x in seen), seen)

# Small windows, then the only way to lose a layer.
s.send("/review\r")
s.until(listed(2))
s.resize(6, 40)
s.until("needs a larger")
s.resize(12, 40)
s.until("Review subagent layers")
s.resize(24, 60)
s.until("d del")
s.mouse(0, s.row(snap))
s.send("\r")
seen = s.until("undecided")
check("the overlay follows the window's size", all(len(x) <= 60 for x in seen) and any(x.startswith("╭") and x.endswith("╮") for x in seen), seen)
s.send("\x1b")
s.until("d del")
s.mouse(0, s.row(live))
s.send("d")
s.until(f"Destroy layer {live}?")
s.send("\x1b")
s.until("d del")
check("Esc keeps a layer", Path(f"/tmp/cinnamon-vfs.{live}").is_dir())
s.send("d")
s.until("Destroy layer")
s.send("\r")
s.until(f"Layer {live} is gone")
check("destroying one is its own, confirmed step", not Path(f"/tmp/cinnamon-vfs.{live}").exists() and Path(f"/tmp/cinnamon-vfs.{snap}").is_dir())
s.until(listed(1))
displaced(snap)
s.send("r")
s.until("set aside both.txt.cinnamon-kept-")
check("the list says which edit a killed review set aside", len(kept()) == 1 and not strays())
s.mouse(0, s.row(snap))
s.send("d")
s.until(f"Destroy layer {snap}?")
s.send("\r")
seen = s.until(f"{snap} is gone; 'both.txt.cinnamon-kept-")
check("and so does the answer to destroying it", kept()[0].read_bytes().endswith(b"mine\n") and not Path(f"/tmp/cinnamon-vfs.{snap}").exists(), seen)
check("with the last one the list is empty, not gone", any("No layers left" in x for x in seen), seen)
snap = layer("true")
s.send("\x1b")
s.until("Ask cinnamon…")
check("no control sequence from a layer reached the terminal", not any(x in s.raw for x in (b"]0;owned\x07", b"\x1b[31m\nname", "\u202e".encode())))
check("none of it asked a model", not Provider.asked)
s.send("/quit\r")
check("the session exits 0 and leaves no process on a layer", s.proc.wait(timeout=5) == 0
      and subprocess.run(["flock", "-n", f"/tmp/cinnamon-vfs.{snap}", "true"]).returncode == 0)
print(f"\n{passed} checks passed")
