#!/usr/bin/env python3
"""stack_registry -- the ONE answer to "which repos are in our stack", read by every audit that asks.

THE FAILURE IT EXISTS FOR. A set of repos run as one system grows its own hand-kept lists: a prose
list nobody parses, an audit's literal REPOS tuple, a sweep's checkout list, a walk over every local
clone. They disagree, a repo created tomorrow is in none of them, and a dead one stays in the clone
walks forever. One JSON file is the list; this module validates and serves it; every audit that
means "the stack" reads it. An invalid file is refused WHOLE -- a consumer gets exit 2 /
RegistryError, never a partial list that reads as "fewer repos, all clean".

THE FILE. {"owner": <GitHub owner>, "vocab": {...}, "repos": [...]}. Nothing about a particular
stack lives in this module: the hosts, the home hosts, the non-repo consumers and the watch tags are
the file's own `vocab` (all optional lists of names; an absent list allows nothing):

  vocab.hosts        where a row may say it runs
  vocab.home_hosts   the subset of hosts on premises: a row running on one must say homelab: true
  vocab.consumers    users of a repo that are not repos (a CLI, a desktop app, a person)
  vocab.tags         extra audits a row may opt into via `watch`; a tag named `doc-rot` sweeps a
                     checkout, so a row carrying it must name one

THE ENTRY. repo (GitHub name), checkout (a bare local directory name, or null), in_stack, status
(active | out-of-stack | archived), role, reason (required unless active: a row out of the stack
without the WHY is the hand-kept-list problem again), archived_on (required when archived), watch.
`renovate` (optional, active rows only): "none -- <reason>" opts a repo out of Renovate on purpose.
THE MAP, required on every row not archived: kind, hosts, homelab, uses ([repo, how] edges to other
live rows); optional consumers ([consumer, via]).
`parked` (optional, non-archived rows): [{surfaces, since, reason}] -- a scheduled surface switched
OFF ON PURPOSE and revivable. A surface is `scheduler:<id>` (Cloud Scheduler), `job:<name>` (Cloud
Run job) or `workflow:<file>` (GitHub Actions). An audit of those surfaces reads parks() and prints a
parked surface as an info line carrying the reason, never a finding, and re-arms by itself when the
entry is deleted. An unreadable registry parks NOTHING, so a paused surface reads red, never fine.

WHERE THE FILE IS: the `path=` argument, else `--registry PATH` on the command line, else the
STACK_REGISTRY environment variable. With none of them every accessor raises RegistryError: a module
that guessed a path would serve the wrong stack, or an empty one, as if it were the list.

Usage: stack_registry.py [--registry PATH] --list [--tag T] [--checkouts] [--all]   (exit 2 if invalid)
       stack_registry.py [--registry PATH] --parked     every declared park as a JSON list
       stack_registry.py --selftest
"""
from __future__ import annotations

import contextlib
import dataclasses
import io
import datetime as dt
import json
import os
import pathlib
import re
import sys
import tempfile

PATH_ENV = "STACK_REGISTRY"
STATUSES = ("active", "out-of-stack", "archived")
KINDS = ("service", "lib", "ci", "docs", "wip", "superseded", "profile")
HOWS = ("lib", "ci", "deploys", "data", "observes", "docs")
VOCAB_KEYS = ("hosts", "home_hosts", "consumers", "tags")
CHECKOUT_TAG = "doc-rot"  # a watch tag that sweeps a checkout: its rows must name one
PARK_SURFACE = re.compile(r"^(scheduler|job|workflow):[A-Za-z0-9][A-Za-z0-9._-]*$")
RENOVATE_OPTOUT = re.compile(r"^none\s*(?:-+|—|–|:)\s*[^\s\-—–:]")


class RegistryError(Exception):
    """The registry could not be read or is invalid. Consumers treat this as 'could not look'."""


@dataclasses.dataclass(frozen=True)
class Repo:
    repo: str
    checkout: str | None
    in_stack: bool
    status: str
    role: str
    reason: str
    archived_on: str | None
    watch: tuple[str, ...]
    kind: str | None = None
    hosts: tuple[str, ...] = ()
    homelab: bool = False
    uses: tuple[tuple[str, str], ...] = ()
    consumers: tuple[tuple[str, str], ...] = ()
    renovate: str | None = None
    parked: tuple[tuple[str, str, str], ...] = ()  # (surface, since, reason)


def default_path() -> pathlib.Path:
    """The registry the environment names, or RegistryError (never a guessed path)."""
    raw = os.environ.get(PATH_ENV, "").strip()
    if not raw:
        raise RegistryError(f"no stack registry named: pass path= / --registry, or set {PATH_ENV}")
    return pathlib.Path(raw)


def _vocab(doc: dict, name: str) -> dict[str, tuple[str, ...]]:
    raw = doc.get("vocab", {})
    if not isinstance(raw, dict) or set(raw) - set(VOCAB_KEYS):
        raise RegistryError(f"{name}: vocab is an object with keys drawn from {VOCAB_KEYS}")
    out: dict[str, tuple[str, ...]] = {}
    for k in VOCAB_KEYS:
        v = raw.get(k, [])
        if not isinstance(v, list) or not all(isinstance(x, str) and x.strip() for x in v) or len(set(v)) != len(v):
            raise RegistryError(f"{name}: vocab.{k} is a list of distinct names")
        out[k] = tuple(v)
    if set(out["home_hosts"]) - set(out["hosts"]):
        raise RegistryError(f"{name}: vocab.home_hosts must be drawn from vocab.hosts")
    return out


def _parked(r: dict, status: str, where: str) -> tuple[tuple[str, str, str], ...]:
    """Optional [{surfaces, since, reason}] -> (surface, since, reason) rows, one per surface."""
    raw = r.get("parked")
    if raw is None:
        return ()
    if status == "archived":
        raise RegistryError(f"{where}: a park on an archived repo parks nothing")
    if not isinstance(raw, list) or not raw:
        raise RegistryError(f"{where}: parked is a non-empty list of {{surfaces, since, reason}}")
    out: list[tuple[str, str, str]] = []
    for p in raw:
        if not isinstance(p, dict) or not isinstance(p.get("reason"), str) or not p["reason"].strip():
            raise RegistryError(f"{where}: a park needs its reason (it is printed where the finding was)")
        since = p.get("since")
        try:
            day = dt.date.fromisoformat(since) if isinstance(since, str) else None
        except ValueError:
            day = None
        if day is None or day > dt.date.today() + dt.timedelta(days=1):
            raise RegistryError(f"{where}: a park's since is a YYYY-MM-DD date, not in the future")
        surfaces = p.get("surfaces")
        if not isinstance(surfaces, list) or not surfaces or not all(
                isinstance(x, str) and PARK_SURFACE.match(x) for x in surfaces):
            raise RegistryError(f"{where}: a park's surfaces are scheduler:<id> / job:<name> / workflow:<file>")
        out += [(x, since, p["reason"].strip()) for x in surfaces]
    if len({x for x, _, _ in out}) != len(out):
        raise RegistryError(f"{where}: a surface is parked twice")
    return tuple(out)


def _consumers(r: dict, where: str, allowed: tuple[str, ...]) -> tuple[tuple[str, str], ...]:
    """Optional [consumer, via] rows: who outside the repo set runs this, and through what."""
    c = r.get("consumers", [])
    if not isinstance(c, list) or not all(
            isinstance(e, list) and len(e) == 2 and e[0] in allowed and isinstance(e[1], str) and e[1].strip()
            for e in c):
        raise RegistryError(f"{where}: consumers is a list of [consumer, via] with consumer in {allowed}")
    return tuple((e[0], e[1]) for e in c)


def _map_fields(r: dict, status: str, where: str, vocab: dict[str, tuple[str, ...]]) -> tuple:
    """(kind, hosts, homelab, uses, consumers) -- the first four required on every row not archived."""
    if status == "archived":
        return None, (), False, (), ()
    hosts_ok, home = vocab["hosts"], vocab["home_hosts"]
    kind, hosts, homelab, uses = r.get("kind"), r.get("hosts"), r.get("homelab"), r.get("uses")
    if kind not in KINDS:
        raise RegistryError(f"{where}: kind must be one of {KINDS}")
    if not isinstance(hosts, list) or not all(isinstance(h, str) for h in hosts) \
            or not all(h in hosts_ok for h in hosts) or len(set(hosts)) != len(hosts):
        raise RegistryError(f"{where}: hosts must be a list drawn from vocab.hosts {hosts_ok}")
    if kind == "service" and not hosts:
        raise RegistryError(f"{where}: a service runs somewhere -- hosts is empty")
    if not isinstance(homelab, bool) or (set(hosts) & set(home) and not homelab):
        raise RegistryError(f"{where}: homelab is a bool, and true for anything running on a home host")
    if not isinstance(uses, list) or not all(
            isinstance(e, list) and len(e) == 2 and isinstance(e[0], str) and e[1] in HOWS for e in uses):
        raise RegistryError(f"{where}: uses is a list of [repo, how] with how in {HOWS}")
    if len({tuple(e) for e in uses}) != len(uses):
        raise RegistryError(f"{where}: uses lists the same [repo, how] twice")
    return kind, tuple(hosts), homelab, tuple((e[0], e[1]) for e in uses), _consumers(r, where, vocab["consumers"])


def _read(path: pathlib.Path | None) -> tuple[pathlib.Path, dict]:
    path = path or default_path()
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise RegistryError(f"{path.name} unreadable: {type(exc).__name__}: {exc}"[:200]) from exc
    if not isinstance(doc, dict) or not isinstance(doc.get("repos"), list) or not doc.get("owner"):
        raise RegistryError(f"{path.name}: not an object with owner + a repos list")
    return path, doc


def vocabulary(path: pathlib.Path | None = None) -> dict[str, tuple[str, ...]]:
    """The file's validated vocab: {hosts, home_hosts, consumers, tags} -> names (load() validates rows too)."""
    load(path)
    p, doc = _read(path)
    return _vocab(doc, p.name)


def load(path: pathlib.Path | None = None) -> tuple[str, list[Repo]]:
    """(owner, repos) or RegistryError naming the first problem."""
    path, doc = _read(path)
    vocab = _vocab(doc, path.name)
    tags = vocab["tags"]
    out: list[Repo] = []
    seen: set[str] = set()
    for i, r in enumerate(doc["repos"]):
        where = f"{path.name} entry {i}"
        if not isinstance(r, dict) or not isinstance(r.get("repo"), str) or not r["repo"]:
            raise RegistryError(f"{where}: no repo name")
        name, where = r["repo"], f"{path.name} {r['repo']}"
        if name.lower() in seen:
            raise RegistryError(f"{where}: listed twice")
        seen.add(name.lower())
        status, in_stack = r.get("status"), r.get("in_stack")
        if status not in STATUSES or not isinstance(in_stack, bool):
            raise RegistryError(f"{where}: status must be one of {STATUSES} and in_stack a bool")
        if in_stack != (status == "active"):
            raise RegistryError(f"{where}: in_stack is true exactly when status is active")
        reason = r.get("reason") or ""
        if status != "active" and not str(reason).strip():
            raise RegistryError(f"{where}: a {status} repo needs its reason (the evidence)")
        if status == "archived" and not r.get("archived_on"):
            raise RegistryError(f"{where}: an archived repo needs archived_on")
        watch = r.get("watch") or []
        if not isinstance(watch, list) or set(watch) - set(tags):
            raise RegistryError(f"{where}: watch must be a list drawn from vocab.tags {tags}")
        if watch and status != "active":
            raise RegistryError(f"{where}: only an active repo is watched")
        co = r.get("checkout")
        if co is not None and (not isinstance(co, str) or not co or "/" in co or "\\" in co):
            raise RegistryError(f"{where}: checkout is a bare directory name or null")
        if CHECKOUT_TAG in watch and not co:
            raise RegistryError(f"{where}: {CHECKOUT_TAG} sweeps a checkout, and this repo names none")
        reno = r.get("renovate")
        if reno is not None and (not isinstance(reno, str) or not RENOVATE_OPTOUT.match(reno)):
            raise RegistryError(f"{where}: renovate is an opt-out, \"none -- <reason>\"")
        if reno is not None and status != "active":
            raise RegistryError(f"{where}: a renovate opt-out on a {status} repo opts out of nothing")
        out.append(Repo(name, co, in_stack, status, str(r.get("role") or ""), str(reason),
                        r.get("archived_on"), tuple(watch), *_map_fields(r, status, where, vocab),
                        renovate=reno, parked=_parked(r, status, where)))
    if not any(x.in_stack for x in out):
        raise RegistryError(f"{path.name}: no repo is in the stack")
    live = {x.repo for x in out if x.status != "archived"}
    for x in out:
        for target, _how in x.uses:
            if target not in live or target == x.repo:
                raise RegistryError(f"{path.name} {x.repo}: uses {target!r}, which is not another live repo here")
    return str(doc["owner"]), out


def stack(tag: str | None = None, *, include_out: bool = False, path: pathlib.Path | None = None) -> list[Repo]:
    """In-stack repos (optionally only those carrying `tag`); include_out adds the alive out-of-stack ones."""
    _, repos = load(path)
    if tag is not None and tag not in vocabulary(path)["tags"]:
        raise RegistryError(f"unknown watch tag {tag!r}")
    keep = [r for r in repos if r.in_stack or (include_out and r.status == "out-of-stack")]
    return [r for r in keep if tag is None or tag in r.watch]


def slugs(tag: str | None = None, *, include_out: bool = False, path: pathlib.Path | None = None) -> list[str]:
    owner, _ = load(path)
    return [f"{owner}/{r.repo}" for r in stack(tag, include_out=include_out, path=path)]


def archived_slugs(path: pathlib.Path | None = None) -> set[str]:
    """Lower-cased owner/name of every row the registry calls archived.

    For audits that DISCOVER repos by walking local clones: a clone outlives its repo, and an
    archived repo's workflow files and Renovate config can never be deleted, so without this every
    archived repo is a permanent finding. Trust it only if something checks the registry against
    GitHub's own isArchived, both ways."""
    owner, repos = load(path)
    return {f"{owner}/{r.repo}".lower() for r in repos if r.status == "archived"}


def renovate_optouts(path: pathlib.Path | None = None) -> dict[str, str]:
    """{lower-cased owner/name: reason} for every active row that opts out of Renovate on purpose."""
    owner, repos = load(path)
    return {f"{owner}/{r.repo}".lower(): str(r.renovate) for r in repos if r.in_stack and r.renovate}


def parks(path: pathlib.Path | None = None) -> dict[tuple[str, str], dict[str, str]]:
    """{(lower-cased owner/name, surface): {repo, since, reason}} for every declared park.

    Raises RegistryError like every accessor here; a consumer that cannot read it parks NOTHING."""
    owner, repos = load(path)
    return {(f"{owner}/{r.repo}".lower(), s): {"repo": f"{owner}/{r.repo}", "since": since, "reason": why}
            for r in repos for s, since, why in r.parked}


def selftest() -> int:
    fails: list[str] = []

    def check(name: str, cond: bool) -> None:
        if not cond:
            fails.append(name)

    vocab = {"hosts": ["box", "lab", "cloud"], "home_hosts": ["box", "lab"], "consumers": ["cli"],
             "tags": ["doc-rot"]}
    good = {"repo": "a", "checkout": "a", "in_stack": True, "status": "active", "role": "r", "watch": [],
            "kind": "lib", "hosts": [], "homelab": True, "uses": []}
    cases = {
        "kind must": [{**good, "kind": "thing"}],
        "hosts must": [{**good, "hosts": ["mars"]}],
        "hosts must be": [{**good, "hosts": [{}]}],
        "[consumer, via]": [{**good, "consumers": [["cli", " "]]}],
        "consumer in": [{**good, "consumers": [["robot", "x"]]}],
        "same [repo, how] twice": [good, {**good, "repo": "b", "uses": [["a", "lib"], ["a", "lib"]]}],
        "runs somewhere": [{**good, "kind": "service"}],
        "true for anything": [{**good, "kind": "service", "hosts": ["box"], "homelab": False}],
        "[repo, how]": [{**good, "uses": [["a", "borrows"]]}],
        "not another live repo": [{**good, "uses": [["ghost", "lib"]]}],
        "not another live": [{**good, "uses": [["a", "lib"]]}],
        "listed twice": [good, {**good}],
        "status": [{**good, "status": "alive"}],
        "exactly when": [good, {**good, "repo": "b", "status": "out-of-stack", "in_stack": True, "reason": "x"}],
        "reason": [good, {**good, "repo": "b", "status": "out-of-stack", "in_stack": False, "reason": " "}],
        "archived_on": [good, {**good, "repo": "b", "status": "archived", "in_stack": False, "reason": "x"}],
        "watch": [{**good, "watch": ["nope"]}],
        "only an active": [good, {**good, "repo": "b", "status": "out-of-stack", "in_stack": False,
                                  "reason": "x", "watch": ["doc-rot"]}],
        "names none": [{**good, "checkout": None, "watch": ["doc-rot"]}],
        "bare directory": [{**good, "checkout": "../x"}],
        "renovate is an opt-out": [{**good, "renovate": "none"}],
        "renovate is an opt-out,": [{**good, "renovate": True}],
        "renovate is an opt-out, ": [{**good, "renovate": "none -- "}],
        "opts out of nothing": [good, {**good, "repo": "b", "status": "out-of-stack", "in_stack": False,
                                       "reason": "x", "renovate": "none -- dead"}],
        "no repo is in": [{**good, "status": "out-of-stack", "in_stack": False, "reason": "x"}],
        "non-empty list": [{**good, "parked": []}],
        "needs its reason (it": [{**good, "parked": [{"surfaces": ["job:j"], "since": "2026-01-01", "reason": " "}]}],
        "not in the future": [{**good, "parked": [{"surfaces": ["job:j"], "since": "2999-01-01", "reason": "x"}]}],
        "a YYYY-MM-DD date": [{**good, "parked": [{"surfaces": ["job:j"], "since": "11/20", "reason": "x"}]}],
        "scheduler:<id>": [{**good, "parked": [{"surfaces": ["cron:x"], "since": "2026-01-01", "reason": "x"}]}],
        "scheduler:<id> ": [{**good, "parked": [{"surfaces": [], "since": "2026-01-01", "reason": "x"}]}],
        "parked twice": [{**good, "parked": [{"surfaces": ["job:j"], "since": "2026-01-01", "reason": "x"},
                                             {"surfaces": ["job:j"], "since": "2026-01-02", "reason": "y"}]}],
        "parks nothing": [good, {**good, "repo": "b", "status": "archived", "in_stack": False, "reason": "x",
                                 "archived_on": "2026-01-01",
                                 "parked": [{"surfaces": ["job:j"], "since": "2026-01-01", "reason": "x"}]}],
    }
    vocab_cases = {
        "keys drawn from": {**vocab, "planets": []},
        "vocab.hosts is a list": {**vocab, "hosts": "box"},
        "vocab.tags is a list of distinct": {**vocab, "tags": ["t", "t"]},
        "home_hosts must be drawn": {**vocab, "home_hosts": ["moon"]},
    }
    saved = os.environ.pop(PATH_ENV, None)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            p = pathlib.Path(tmp, "r.json")

            def write(rows: list, v: dict | None = None, owner: str = "o") -> None:
                p.write_text(json.dumps({"owner": owner, "vocab": vocab if v is None else v, "repos": rows}),
                             encoding="utf-8")

            for want, rows in cases.items():
                write(rows)
                try:
                    load(p)
                    fails.append(f"{want}: accepted")
                except RegistryError as exc:
                    check(f"{want}: refused for the wrong reason ({exc})", want in str(exc))
            for want, v in vocab_cases.items():
                write([good], v)
                try:
                    load(p)
                    fails.append(f"vocab {want}: accepted")
                except RegistryError as exc:
                    check(f"vocab {want}: refused for the wrong reason ({exc})", want in str(exc))
            # no vocab at all allows no host: a lib on no host loads, a host is refused
            p.write_text(json.dumps({"owner": "o", "repos": [good]}), encoding="utf-8")
            check("no vocab: a row on no host loads", len(load(p)[1]) == 1)
            p.write_text(json.dumps({"owner": "o", "repos": [{**good, "hosts": ["box"]}]}), encoding="utf-8")
            try:
                load(p)
                fails.append("no vocab: a host was accepted")
            except RegistryError:
                pass
            p.write_text("{torn", encoding="utf-8")
            for label, target in (("torn file", p), ("missing file", pathlib.Path(tmp, "missing.json"))):
                try:
                    load(target)
                    fails.append(f"{label} accepted")
                except RegistryError:
                    pass
            # no path anywhere is refused, never a guess
            try:
                load()
                fails.append("no path and no env accepted")
            except RegistryError as exc:
                check(f"no path names the env ({exc})", PATH_ENV in str(exc))
            write([good, {**good, "repo": "b", "checkout": None, "status": "out-of-stack", "in_stack": False,
                          "reason": "x"}])
            check("slugs", slugs(path=p) == ["o/a"] and slugs(include_out=True, path=p) == ["o/a", "o/b"])
            os.environ[PATH_ENV] = str(p)
            check("the env names the default", slugs() == ["o/a"] and default_path() == p)
            check("vocabulary served", vocabulary()["hosts"] == ("box", "lab", "cloud"))
            del os.environ[PATH_ENV]
            write([{**good, "renovate": "none — docs only"}, {**good, "repo": "B"}], owner="O")
            check("renovate_optouts: lower-cased slug -> reason, opted-out rows only",
                  renovate_optouts(p) == {"o/a": "none — docs only"})
            write([{**good, "repo": "A", "parked": [
                {"surfaces": ["scheduler:s1", "workflow:w.yml"], "since": "2026-11-20", "reason": " ban "}]}], owner="O")
            check("parks: lower-cased slug + surface -> repo, since, stripped reason; one row per surface",
                  parks(p) == {("o/a", "scheduler:s1"): {"repo": "O/A", "since": "2026-11-20", "reason": "ban"},
                               ("o/a", "workflow:w.yml"): {"repo": "O/A", "since": "2026-11-20", "reason": "ban"}})
            try:
                stack("nope", path=p)
                fails.append("unknown tag accepted")
            except RegistryError:
                pass
            write([good, {**good, "repo": "b", "status": "archived", "in_stack": False, "reason": "x",
                          "archived_on": "2026-01-01"}])
            check("archived_slugs", archived_slugs(p) == {"o/b"})
            with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
                rc_ok = main(["--registry", str(p), "--list"]) == 0 and main(["--list"]) == 2
            rc_ok = rc_ok and out.getvalue().split() == ["a"]
            check("CLI: --registry serves, no registry is exit 2", rc_ok)
    finally:
        if saved is not None:
            os.environ[PATH_ENV] = saved

    for f in fails:
        print(f"FAIL {f}")
    print(f"stack_registry selftest: {'FAIL' if fails else 'OK'} ({len(fails)} failed)")
    return 1 if fails else 0


def main(argv: list[str]) -> int:
    if "--selftest" in argv:
        return selftest()
    path = None
    if "--registry" in argv:
        i = argv.index("--registry")
        if i + 1 >= len(argv):
            print("stack_registry: --registry needs a path", file=sys.stderr)
            return 2
        path = pathlib.Path(argv[i + 1])
    if "--parked" in argv:  # JSON for the PowerShell audits; exit 2 = could not read, park NOTHING
        try:
            pk = parks(path)
        except RegistryError as exc:
            print(f"stack registry INVALID: {exc}", file=sys.stderr)
            return 2
        print(json.dumps([{"slug": v["repo"], "surface": s, "since": v["since"], "reason": v["reason"]}
                          for (_, s), v in sorted(pk.items())]))
        return 0
    if "--list" not in argv:
        print(chr(10).join(x.strip() for x in (__doc__ or "").strip().splitlines()[-3:]), file=sys.stderr)
        return 2
    tag = argv[argv.index("--tag") + 1] if "--tag" in argv and argv.index("--tag") + 1 < len(argv) else None
    try:
        repos = stack(tag, include_out="--all" in argv, path=path)
    except RegistryError as exc:
        print(f"stack registry INVALID: {exc}", file=sys.stderr)
        return 2
    for r in repos:
        if "--checkouts" in argv:
            if not r.checkout:
                print(f"stack registry: {r.repo} has no checkout", file=sys.stderr)
                return 2
            print(r.checkout)
        else:
            print(r.repo)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
