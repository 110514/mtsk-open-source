import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from generate_contributors import encode, history, pages, snapshot, swift_changes


class ContributorGeneratorTests(unittest.TestCase):
    def test_scope_and_renames(self):
        changes = "\n".join([
            "7\t2\tmtsk/{Old.swift => Reader.swift}", "1\t1\tmtskTests/Test.swift",
            "1\t0\tWidgetShared/Settings.swift", "3\t1\tmtskWidgets/Widget.swift",
            "0\t1\tmtskUITests/Home.swift", "90\t1\tVendor/Big.swift",
            "2\t2\tmtsk/Resources/paper.jpg", "-\t-\tmtsk/binary.swift"
        ])
        self.assertEqual(swift_changes(changes)[:2], (12, 5))

    def test_initial_import_and_subject(self):
        records = "\x1eroot\x001766448000\x00\x00init\n500\t0\tmtsk/Main.swift\n"
        with patch("generate_contributors.run", return_value=records):
            self.assertEqual(next(history("main"))[3], "")

    def test_authors_not_mergers(self):
        authors = [["first", 17, "author", "User"], ["second", 17, "author", "User"],
                   ["merge", 22, "maintainer", "User"], ["bot", 33, "test[bot]", "Bot"],
                   ["unknown", None, None, None]]
        pulls = [[n, 9, "proposer", "User", merged, sha, "PR"] for n, merged, sha in [
            (1, "2026-12-25T18:00:00Z", "merge"), (2, None, "merge"), (3, "2026-12-25T18:00:00Z", "unmerged")
        ]]
        commits = [(k, d, "Title", "40\t12\tmtsk/Reader.swift") for k, d in [
            ("first", "2026-12-01"), ("second", "2026-12-26"),
            ("bot", "2026-12-26"), ("unknown", "2026-12-26")
        ]]
        raw = snapshot("merge", "2026-12-26", authors, pulls, commits, lambda _: None)
        data = json.loads(encode(raw))
        author, proposer = data["people"]
        self.assertEqual((author["commits"], author["additions"], author["deletions"]), (2, 80, 24))
        self.assertEqual((proposer["merged"], proposer["commits"]), (1, 0))
        self.assertEqual(proposer["pulls"][0]["date"], "2026-12-26")
        self.assertEqual(len(data["daily"]), 14)
        self.assertEqual(sum(d["count"] for d in data["daily"]), 1)
        self.assertEqual(data["daily"][-1]["count"], 1)

    def test_truncated_page_retries_without_appending_partial_results(self):
        failed = subprocess.CalledProcessError(1, "gh", output=b"[1]\n", stderr=b"unexpected EOF")
        with patch("generate_contributors.time.sleep"), patch(
                "generate_contributors.subprocess.check_output", side_effect=[failed, b"[1]\n[2]\n"]):
            self.assertEqual(pages("pulls?state=closed", ".number"), [[1], [2]])
        denied = subprocess.CalledProcessError(1, "gh", stderr=b"HTTP 403")
        with patch("generate_contributors.subprocess.check_output", side_effect=denied) as fetch:
            with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
                pages("pulls?state=closed", ".number")
            fetch.assert_called_once()

    def test_paginated_pulls_are_unique_and_ordered_by_merge_time(self):
        head = [["sha", 1, "user", "User"]]
        later = [2, 1, "user", "User", "2026-12-25T12:00:00Z", "sha", "later"]
        earlier = [9, 1, "user", "User", "2026-12-25T09:00:00Z", "sha", "first"]
        data = snapshot("sha", "2026-12-25", head, [earlier, later, later],
                        [("sha", "2026-12-25", "test", "")], lambda _: None)
        self.assertEqual(data["people"][0]["merged"], 2)
        self.assertEqual([r["key"] for r in data["people"][0]["pulls"]], ["2", "9"])

    def test_history_limit_keeps_totals(self):
        commits = [(str(n), "2026-12-25", "body", "") for n in range(302)]
        authors = [[row[0], 1, "user", "User"] for row in commits]
        feed = snapshot("head", "2026-12-25", authors, [], commits, lambda _: None)
        user = json.loads(encode(feed))["people"][0]
        self.assertEqual(user["commits"], 302)
        self.assertEqual(len(user["changes"]), 300)

    def test_incomplete_or_empty_input_cannot_replace_good_data(self):
        with self.assertRaises(ValueError):
            snapshot("head", "2026-12-25", [], [], [])
        with self.assertRaises(KeyError):
            snapshot("head", "2026-12-25", [], [], [("absent", "2026-12-25", "title", "")])
