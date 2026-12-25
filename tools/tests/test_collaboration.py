"""Exercise the checks on isolated Git snapshots without touching the app."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))
from check_architecture_docs import ENTRY_LINKS, local_links
from check_module_boundaries import findings
from check_pr_body import validate_pr_body
import local_static_check


class BoundaryRules(unittest.TestCase):
    def test_layers(self):
        for path, code, expected in [
            ("mtsk/Domain/Book.swift", "@preconcurrency import UIKit", "M01"),
            ("WidgetShared/Model.swift", "import struct SwiftUI.Color", "M01"),
            ("mtsk/Core/A.swift", "var app: DependencyContainer", "M02"),
            ("mtsk/Presentation/B.swift", "let db = Database.init()", "M03"),
            ("mtsk/Presentation/Reader/Engine/C.swift", "var store: ReaderStore", "M04"),
            ("mtsk/Application/A.swift", "import SwiftUI", "M05"),
            ("mtsk/Presentation/Shared/A.swift", "let c: DependencyContainer", "M06"),
            ("mtsk/Presentation/A.swift", "label.glassEffect()", "M07"),
        ]:
            with self.subTest(path=path, code=code):
                self.assertEqual([item[0][0] for item in findings(path, code)], [expected])

    def test_comments_literals_and_allowed_owners(self):
        source = '// import UIKit\n/*\nimport SwiftUI\n*/\nlet s = "DependencyContainer"\nimport UIKit'
        self.assertEqual([item[1] for item in findings("mtsk/Domain/A.swift", source)], [6])
        self.assertFalse(list(findings("mtsk/App/RootView.swift", "let c: DependencyContainer")))
        self.assertFalse(list(findings("mtsk/Presentation/DesignSystem/AppGlass.swift", ".glassEffect()")))

    def test_relative_links(self):
        text = """[文件](../a%20b.swift#L9) [外链](https://example.org) [标题](#title)
<img src="images/test.png"> [示例](<目录/有 空格.md>)
~~~swift
[example](ignore.md)
~~~
<!-- [hidden](ignore.md) -->
[source]: ../test.swift
"""
        self.assertEqual(list(local_links("docs/test.md", text)), [
            (1, "a b.swift"), (2, "docs/images/test.png"), (2, "docs/目录/有 空格.md"), (7, "test.swift")
        ])
        with self.assertRaises(ValueError):
            list(local_links("test.md", "~~~swift\n"))


class RepositoryChecks(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        (self.root / "tools").mkdir()
        for script in ("check_module_boundaries.py", "check_architecture_docs.py"):
            shutil.copyfile(TOOLS / script, self.root / "tools" / script)
        self.git("init", "-q")

    def git(self, *args):
        return subprocess.check_output(["git", "-c", "core.autocrlf=false", *args],
                                       cwd=self.root).decode().strip()

    def write(self, path, contents):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(contents, encoding="utf-8")

    def run_check(self, script, *args, success=True):
        result = subprocess.run([sys.executable, "-X", "utf8", "-B", "tools/" + script, *args],
                                cwd=self.root, capture_output=True, encoding="utf-8")
        self.assertEqual(result.returncode, 0 if success else 1, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def test_delta_includes_new_files_and_extra_occurrences(self):
        path = "mtsk/Domain/A.swift"
        script = "check_module_boundaries.py"
        self.write(path, "import UIKit\n")
        self.git("add", path)
        baseline = self.git("write-tree")
        # Make a local base commit without using the developer's identity or hooks.
        commit = self.git("-c", "user.name=Fixture", "-c", "user.email=test@example.org",
                          "commit-tree", baseline, "-m", "Fixture")
        self.write(path, "// shifted\nimport UIKit\n")
        self.write("mtsk/Application/B.swift", "import UIKit\n")
        self.assertIn("warning M05", self.run_check(script, "--base", commit))
        self.write(path, "import UIKit\nimport UIKit\n")
        self.write("mtsk/Domain/C.swift", "import SwiftUI\n")
        output = self.run_check(script, "--base", commit, success=False)
        self.assertIn("A.swift:2: error M01", output)
        self.assertIn("C.swift:1: error M01", output)
        self.run_check(script, "--base", "missing-base", success=False)

    def test_docs_require_tracked_files_exact_case_and_entry_points(self):
        for path, links in ENTRY_LINKS.items():
            for target in links:
                if target not in ENTRY_LINKS:
                    self.write(target, "OK\n")
            self.write(path, "\n".join(f"[link]({target})" for target in sorted(links)))
        self.git("add", ".")
        script = "check_architecture_docs.py"
        self.run_check(script)
        self.write("docs/example.md", "[a](../readme.md) [b](../private.txt)")
        self.write("private.txt", "local")
        self.git("add", "docs/example.md")
        (self.root / "CONTRIBUTING.md").unlink()
        self.write("AGENTS.md", "No links")
        output = self.run_check(script, success=False)
        for expected in ("readme.md", "private.txt", "CONTRIBUTING.md", "docs/模块职责与依赖关系.md"):
            self.assertIn(expected, output)

    def test_runner_reports_other_checks_after_failure(self):
        shutil.copyfile(TOOLS / "check_collaboration.py", self.root / "tools/check_collaboration.py")
        self.write("tools/check_theme_boundaries.py", "print('theme check reached')")
        self.write("tools/local_static_check.py", "print('memberwise check reached')")
        self.write("tools/tests/test_example.py", "import unittest")
        output = self.run_check("check_collaboration.py", "--base", "missing-base", success=False)
        self.assertIn("theme check reached", output)
        self.assertIn("memberwise check reached", output)
        self.assertIn("检查失败：模块边界、协作文档", output)

    def test_memberwise_overloaded_inits_and_wrong_order(self):
        good_file = self.root / "mtsk/Demo.swift"
        self.write("mtsk/Demo.swift", """struct Overlay {
    let title: String
    let subtitle: String
    let count: Int

    init(title: String, subtitle: String, count: Int) {
        self.title = title
        self.subtitle = subtitle
        self.count = count
    }

    init(title: String, count: Int, subtitle: String = "") {
        self.init(title: title, subtitle: subtitle, count: count)
    }
}

struct PlainModel {
    let first: String
    let second: Int
}

func ok() {
    _ = Overlay(title: "a", subtitle: "b", count: 1)
    _ = Overlay(title: "a", count: 1, subtitle: "b")
    _ = PlainModel(first: "x", second: 2)
}
""")
        orders, decl_files, decl_counts = local_static_check.collect_property_order([good_file])
        self.assertEqual(local_static_check.check_memberwise_calls([good_file], orders, decl_files, decl_counts), 0)

        bad_file = self.root / "mtsk/BadCall.swift"
        self.write("mtsk/BadCall.swift", 'let m = PlainModel(second: 2, first: "x")\n')
        orders2, decl_files2, decl_counts2 = local_static_check.collect_property_order([good_file, bad_file])
        self.assertEqual(
            local_static_check.check_memberwise_calls([good_file, bad_file], orders2, decl_files2, decl_counts2),
            1,
        )

    def test_pr_body_validation_rules(self):
        valid_body = """## 用户目标与范围
- **关联 Issue**：无
- **解决的问题 / 目标**：说明目标，示例代码里的 `【占位符】` 不应误报。

## 影响与复用
- **涉及模块与文件**：`tools/`

## 验证证据
| 检查项 | 环境与命令 | 实际结果 |
| --- | --- | --- |
| 静态检查 | python | 通过 |

## 未验证项与评审重点
- **未验证项**：无
"""
        self.assertEqual(validate_pr_body(valid_body), [])
        self.assertTrue(validate_pr_body(""))
        self.assertTrue(validate_pr_body("> 提交前请删除本提示\n" + valid_body))
        self.assertTrue(validate_pr_body(valid_body + "\n- **补充**：【待填写】"))
        self.assertTrue(validate_pr_body("## 用户目标与范围\n只有一节"))
        self.assertEqual(validate_pr_body("## 用户目标与范围\n草稿", is_draft=True), [])
