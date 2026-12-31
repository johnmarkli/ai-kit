#!/usr/bin/env python3
"""pr-stats — PR size and test ratio for merged GitHub PRs (lines added only).

Per author group: PR count, median non-test lines added, share of PRs over 400, and
test lines per non-test line (total/total). Docs, JSON, lockfiles and generated files
don't count; tests are counted separately. Needs `gh`, authenticated for the repo.

  pr-stats.py --repo IndigoIO/project-indigo --since 2026-09-15 --until 2026-12-23 \\
    --group me=johnmarkli --group team=a,b,c,d,e [--split 2026-12-14] [--list]

--split compares PRs created before and on/after a date (e.g. a guideline change).
"""
import argparse
import json
import re
import statistics
import subprocess
import sys
import time
from datetime import date, timedelta

EXCLUDE = re.compile(
    r"((^|/)\.test_durations$|\.mdx?$|\.json$|\.lock$|lock\.ya?ml$|\.snap$|\.svg$|\.csv$"
    r"|\.txt$|\.html$|(^|/)generated/|(^|/)graphql_client/graphql_client/|(^|/)pydantic_models/|\.min\.|(^|/)specs/|(^|/)docs/)"
)
TEST = re.compile(
    r"((^|/)tests?/|(^|/)__tests__/|(^|/)test_[^/]*\.py$|_test\.(py|go|ts)$"
    r"|\.(test|spec)\.[jt]sx?$|(^|/)conftest\.py$|(^|/)fixtures?/|(^|/)testdata/)"
)


def merged_prs(repo, author, since, until):
    # A month at a time, with retries: large file listings can time out on GitHub.
    prs, start, end = [], date.fromisoformat(since), date.fromisoformat(until)
    while start <= end:
        stop = min(start + timedelta(days=30), end)
        for attempt in range(3):
            try:
                r = subprocess.run(
                    ["gh", "pr", "list", "--repo", repo, "--state", "merged",
                     "--search", f"author:{author} merged:{start}..{stop}", "--limit", "1000",
                     "--json", "number,title,createdAt,changedFiles,files"],
                    capture_output=True, text=True, timeout=180)
                if r.returncode == 0:
                    break
                err = r.stderr.strip()
            except subprocess.TimeoutExpired:
                err = "timed out"
            if attempt == 2:
                sys.exit(f"pr-stats: gh failed for {author} {start}..{stop}: {err}")
            time.sleep(5)
        prs += json.loads(r.stdout)
        start = stop + timedelta(days=1)
    for pr in prs:
        if pr["changedFiles"] > len(pr["files"]):  # gh lists at most 100 files per PR
            pages = json.loads(subprocess.run(
                ["gh", "api", "--paginate", "--slurp", f"repos/{repo}/pulls/{pr['number']}/files"],
                check=True, capture_output=True, text=True, timeout=180).stdout)
            pr["files"] = [{"path": f["filename"], "additions": f["additions"]}
                           for page in pages for f in page]
    return prs


def measure(pr):
    code = test = 0
    for f in pr["files"]:
        if EXCLUDE.search(f["path"]):
            continue
        if TEST.search(f["path"]):
            test += f["additions"]
        else:
            code += f["additions"]
    return code, test


def report(label, rows):
    if not rows:
        print(f"{label:<28} no PRs")
        return
    codes = [c for _, c, _ in rows]
    over = {n: 100 * sum(c > n for c in codes) / len(rows) for n in (250, 400)}
    tests = sum(t for _, _, t in rows)
    ratio = f"{tests / sum(codes):.2f}" if sum(codes) else "n/a"
    print(f"{label:<28} PRs {len(rows):4d}  median code {statistics.median(codes):4.0f}  "
          f">250 {over[250]:3.0f}%  >400 {over[400]:3.0f}%  test/code {ratio}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", required=True)
    ap.add_argument("--since", required=True, help="merged on/after (YYYY-MM-DD)")
    ap.add_argument("--until", required=True, help="merged on/before (YYYY-MM-DD)")
    ap.add_argument("--group", action="append", required=True, metavar="NAME=a,b",
                    help="label and comma-separated GitHub logins; repeatable")
    ap.add_argument("--split", metavar="YYYY-MM-DD", help="also compare PRs created before/after")
    ap.add_argument("--list", action="store_true", help="print each PR")
    a = ap.parse_args()
    for d in (a.since, a.until, a.split):
        if d and not re.fullmatch(r"\d{4}-\d{2}-\d{2}", d):
            ap.error(f"dates must be YYYY-MM-DD: {d}")
    for group in a.group:
        name, sep, logins = group.partition("=")
        if not (name and sep and logins.strip(",")):
            ap.error(f"--group must be NAME=login[,login...]: {group}")
        rows = [(pr, *measure(pr)) for login in dict.fromkeys(l for l in logins.split(",") if l)
                for pr in merged_prs(a.repo, login, a.since, a.until)]
        report(name, rows)
        if a.split:
            report(f"  {name} created < {a.split}", [r for r in rows if r[0]["createdAt"][:10] < a.split])
            report(f"  {name} created >= {a.split}", [r for r in rows if r[0]["createdAt"][:10] >= a.split])
        if a.list:
            for pr, c, t in sorted(rows, key=lambda r: r[0]["createdAt"]):
                print(f"    #{pr['number']}  {pr['createdAt'][:10]}  code {c:5d}  test {t:5d}  {pr['title'][:70]}")


if __name__ == "__main__":
    main()
