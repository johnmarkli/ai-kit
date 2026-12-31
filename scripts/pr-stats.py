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
    r"|\.txt$|\.html$|(^|/)generated/|(^|/)pydantic_models/|\.min\.|(^|/)specs/|(^|/)docs/)"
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
                     "--json", "number,title,createdAt,files"],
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
    over = 100 * sum(c > 400 for c in codes) / len(rows)
    ratio = sum(t for _, _, t in rows) / max(sum(codes), 1)
    print(f"{label:<28} PRs {len(rows):4d}  median code {statistics.median(codes):4.0f}  "
          f">400 {over:3.0f}%  test/code {ratio:.2f}")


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
    for group in a.group:
        name, _, logins = group.partition("=")
        rows = [(pr, *measure(pr)) for login in logins.split(",") if login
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
