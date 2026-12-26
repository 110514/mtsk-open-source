"""Build the public, offline-readable About snapshot from the checked-out main revision."""
import argparse
import base64
from collections import Counter
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import subprocess
import time

REPO = "cloudmantou/mtsk-open-source"
TZ = timezone(timedelta(hours=8))
LIMIT = 4 * 1024 * 1024
SWIFT_ROOTS = ("mtsk/", "WidgetShared/", "mtskWidgets/", "mtskTests/", "mtskUITests/")
AREAS = {
    "阅读": ("reader", "bookmark", "reading"),
    "听书": ("speech", "audiobook", "readaloud", "tts"),
    "书架": ("bookshelf", "shelf", "bookdetail"),
    "本地书": ("localbook", "epub"),
    "主题与界面": ("designsystem", "theme", "rootview", "hometab", "navigation", "homedock"),
    "发现与搜索": ("discover", "search"),
    "书源": ("source", "legado"),
    "备份与同步": ("backup", "cloud", "webdav"),
    "漫画": ("comic",),
    "测试": ("tests/",),
}


def run(*cmd):
    return subprocess.check_output(cmd).decode("utf-8", "replace")


def pages(endpoint, fields):
    cmd = ["gh", "api", "--paginate", f"repos/{REPO}/{endpoint}&per_page=100",
           "--jq", f".[] | [{fields}] | @json"]
    # A broken response can contain complete earlier pages. Discard that partial
    # result and retry the read once. Permission and API errors must surface.
    for attempt in range(2):
        try:
            output = subprocess.check_output(cmd, stderr=subprocess.PIPE)
            return [json.loads(row) for row in output.splitlines()]
        except subprocess.CalledProcessError as exc:
            message = (exc.stderr or b"").decode("utf-8", "replace").strip()
            if attempt or "unexpected eof" not in message.lower():
                raise RuntimeError(f"GitHub pagination failed: {message}") from exc
            time.sleep(2)


def avatar(uid):
    try:
        raw = subprocess.check_output([
            "curl", "-fsS", "--retry", "1", "--max-time", "12", "--max-filesize", "65536",
            f"https://avatars.githubusercontent.com/u/{int(uid)}?v=4&s=160",
        ])
    except subprocess.CalledProcessError:
        return None
    if len(raw) <= 65536 and raw.startswith((b"\x89PNG\r\n", b"\xff\xd8")):
        return base64.b64encode(raw).decode("ascii")
    return None


def day(epoch):
    return datetime.fromtimestamp(int(epoch), TZ).date().isoformat()


def history(revision):
    # Use only hashes and public subjects. Never publish author names or email addresses.
    log = run("git", "-c", "core.quotePath=false", "log", "--no-merges", "--format=%x1e%H%x00%ct%x00%P%x00%s",
              "--numstat", revision)
    for record in log.split("\x1e")[1:]:
        header, _, body = record.partition("\n")
        sha, stamp, parents, title = header.split("\x00", 3)
        yield sha, day(stamp), title, body if parents else ""


def swift_changes(body):
    added = removed = 0
    areas = Counter()
    for row in body.splitlines():
        if not row:
            continue
        a, d, path = row.split("\t", 2)
        path = re.sub(r"\{.*? => (.*?)\}", r"\1", path)
        if a == "-" or not path.startswith(SWIFT_ROOTS) or not path.endswith(".swift"):
            continue
        added += int(a)
        removed += int(d)
        for area, keys in AREAS.items():
            if any(k in path.lower() for k in keys):
                areas[area] += 1
                break
    return added, removed, areas


def snapshot(revision, date, authors, pulls, commits, get_avatar=avatar):
    identities = {sha: (uid, login, kind) for sha, uid, login, kind in authors}
    users = {}
    areas = {}
    calendar = {(datetime.fromisoformat(date).date() - timedelta(days=i)).isoformat(): 0
                for i in range(13, -1, -1)}

    def person(uid, login, kind):
        if kind != "User" or not uid or not login:
            return None
        if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9-]{0,38}", login):
            raise ValueError("Invalid GitHub login")
        if uid not in users:
            users[uid] = dict(id=uid, login=login, additions=0, deletions=0, commits=0,
                              merged=0, changes=[], pulls=[])
            areas[uid] = Counter()
        return users[uid]

    for sha, when, title, body in commits:
        user = person(*identities[sha])
        if user is None:
            continue
        a, d, topics = swift_changes(body)
        user["additions"] += a
        user["deletions"] += d
        user["commits"] += 1
        areas[user["id"]].update(topics)
        if when in calendar:
            calendar[when] += 1
        user["changes"].append(dict(key=sha, date=when, title=title[:160] or sha[:7]))

    # A PR can move across pages while GitHub is paginating. The API lists
    # creation time by default, not the order in which the PRs were merged.
    merged_pulls = {}
    for number, uid, login, kind, merged, sha, title in pulls:
        if merged and sha in identities:
            merged_pulls[number] = (merged, uid, login, kind, title)
    for number, (merged, uid, login, kind, title) in sorted(
            merged_pulls.items(), key=lambda pair: (pair[1][0], pair[0]), reverse=True):
        user = person(uid, login, kind)
        if user is not None:
            user["merged"] += 1
            when = datetime.fromisoformat(merged.replace("Z", "+00:00")).astimezone(TZ)
            user["pulls"].append(dict(key=str(number), date=when.date().isoformat(), title=title[:160] or f"#{number}"))

    if not users or not any(u["commits"] for u in users.values()):
        raise ValueError("Empty contribution history")
    ordered = sorted(users.values(), key=lambda u: (-u["commits"], u["login"].lower()))
    for user in ordered:
        user["areas"] = [k for k, _ in areas[user["id"]].most_common(3)]
        user["avatar"] = get_avatar(user["id"])
        for key in ("changes", "pulls"):
            user[key].sort(key=lambda r: r["date"], reverse=True)
    return dict(schema=1, revision=revision, date=date, people=ordered,
                daily=[dict(date=k, count=v) for k, v in calendar.items()])


def encode(data):
    # Bound the feed as the project grows. Totals and links to full GitHub history stay intact.
    for limit in (300, 100, 40, 10):
        for user in data["people"]:
            for field in ("changes", "pulls"):
                del user[field][limit:]
        result = json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"
        if len(result) <= LIMIT:
            return result
    raise ValueError("Snapshot too large, keeping last published version")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    revision = run("git", "rev-parse", "HEAD").strip()
    authors = pages("commits?sha=" + revision, ".sha,.author.id,.author.login,.author.type")
    if {a[0] for a in authors} != set(run("git", "rev-list", revision).splitlines()):
        raise ValueError("Incomplete commit history")
    pulls = pages("pulls?state=closed&base=main",
                  ".number,.user.id,.user.login,.user.type,.merged_at,.merge_commit_sha,.title")
    data = snapshot(revision, day(run("git", "show", "-s", "--format=%ct", revision)),
                    authors, pulls, history(revision))
    args.output.write_bytes(encode(data))
    print(f"{revision[:7]}: {len(data['people'])} contributors, "
          f"{sum(u['commits'] for u in data['people'])} commits, "
          f"{sum(u['merged'] for u in data['people'])} merged PRs")


if __name__ == "__main__":
    main()
