"""Check Swift dependency boundaries without compiling the application."""
import argparse
from collections import Counter
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
UI_IMPORT = r"\bimport\s+(?:(?:class|struct|enum|func|protocol|var|let|typealias)\s+)?(SwiftUI|UIKit)\b"
CONTAINER = r"\bDependencyContainer\b"

# A text check cannot decide whether platform integration needs a new adapter.
RULES = [
    ("M01", "error", ("mtsk/Domain/", "WidgetShared/"), UI_IMPORT,
     "领域模型与小组件数据契约不导入 UI 框架，请在展示层适配。"),
    ("M02", "error", ("mtsk/Domain/", "mtsk/Core/", "mtsk/Application/",
                      "mtsk/Infrastructure/", "WidgetShared/", "mtsk/Presentation/DesignSystem/"),
     CONTAINER, "请从装配层注入需要的值或接口，避免依赖整个应用容器。"),
    ("M03", "error", ("mtsk/Presentation/",),
     r"\b(Database|SQLite\w+Repository)\s*(?:\.\s*init\s*)?\(",
     "页面请使用已装配的数据服务，不直接创建数据库或 SQLite 仓库。"),
    ("M04", "error", ("mtsk/Presentation/Reader/Engine/",),
     r"\b(DependencyContainer|ReaderViewModel|ReaderStore|LocalBookReaderView|ReaderView)\b",
     "翻页引擎通过现有桥接层获取输入，不直接依赖阅读页面和会话。"),
    ("M05", "warning", ("mtsk/Application/",), UI_IMPORT,
     "请说明应用层引入 UI 框架的原因，并检查是否可移至平台适配器。"),
    ("M06", "warning", ("mtsk/Presentation/Shared/",), CONTAINER,
     "请核对共享控件是否可以只接收展示值和操作。"),
    ("M07", "warning", ("mtsk/Presentation/",), r"\.\s*(glassEffect)\s*\(",
     "请优先复用 AppGlass，直接使用系统玻璃时说明兼容处理。"),
]

# Preserve newlines so diagnostics point back to the original Swift source.
NON_CODE = re.compile(r'//[^\n]*|/\*.*?\*/|""".*?"""|"(?:\\.|[^"\\\n])*"', re.DOTALL)


def findings(path, source):
    code = NON_CODE.sub(lambda match: "\n" * match.group().count("\n") or " ", source)
    for rule, level, prefixes, pattern, message in RULES:
        if not path.startswith(prefixes):
            continue
        if rule == "M07" and path == "mtsk/Presentation/DesignSystem/AppGlass.swift":
            continue
        for match in re.finditer(pattern, code):
            dependency = match.group(1) if match.groups() else match.group()
            yield (rule, dependency), code.count("\n", 0, match.start()) + 1, level, message


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT).decode("utf-8")


def check(base):
    if base:
        base = git("rev-parse", "--verify", "--end-of-options", base + "^{commit}").strip()
        previous = set(git("ls-tree", "-r", "--name-only", "-z", base).split("\0"))
    paths = git("ls-files", "--cached", "--others", "--exclude-standard", "-z",
                "--", "mtsk/*.swift", "WidgetShared/*.swift")
    errors = warnings = checked = 0
    for path in sorted(set(paths.split("\0"))):
        file = ROOT / path
        if not path or not file.is_file():
            continue
        checked += 1
        matches = list(findings(path, file.read_text(encoding="utf-8")))
        if not matches:
            continue
        # Ignore existing occurrences even when edits shift the line numbers.
        existing = Counter()
        if base and path in previous:
            existing.update(item[0] for item in findings(path, git("show", f"{base}:{path}")))
        for key, line, level, message in matches:
            if existing[key]:
                existing[key] -= 1
                continue
            rule, dependency = key
            print(f"{path}:{line}: {level} {rule} ({dependency}) {message}")
            errors += level == "error"
            warnings += level == "warning"
    print(f"Swift 模块边界：{checked} 个文件，{errors} 个错误，{warnings} 个提醒")
    return errors != 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", help="仅报告相对指定 Git 提交新增的依赖")
    args = parser.parse_args()
    try:
        sys.exit(check(args.base))
    except subprocess.CalledProcessError as error:
        sys.exit(f"无法读取 Git 基线或文件。请确认提交已获取并检查仓库状态。{error}")
