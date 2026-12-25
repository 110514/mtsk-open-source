"""Validate the contributor entry points and repository-local documentation links."""
from html import unescape
from pathlib import Path, PurePosixPath
import posixpath
import re
import subprocess
import sys
from urllib.parse import unquote


ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ".github/pull_request_template.md"
ENTRY_LINKS = {
    "README.md": {"CONTRIBUTING.md", "AGENTS.md"},
    "CONTRIBUTING.md": {"AGENTS.md", TEMPLATE},
    "AGENTS.md": {
        "docs/App整体架构与开发规范.md", "docs/模块职责与依赖关系.md",
        "docs/公共组件与服务复用清单.md", "docs/iOS原生UI与动画开发规范.md",
        "docs/阅读器模块化实施方案.md", "docs/全项目模块化重构计划.md",
        "docs/测试与回归验证规范.md", "docs/主题架构与开发规范.md",
        "docs/主题广场与主题包V2实施计划.md",
    },
}

# Match the single-line Markdown links, reference definitions and HTML images
# used in this repository. Examples in code spans and fenced blocks are inert.
LINK = re.compile(
    r'(?:\]\(\s*|^ {0,3}\[[^]]+\]:\s*)(?:<([^>]+)>|((?:[^()\s]|\([^()]*\))+))'
    r'|<(?:img|a)\s+[^>]*?\b(?:href|src)\s*=\s*["\x27]([^"\x27]+)["\x27]', re.I)
FENCE = re.compile(r"^ {0,3}(```+|~~~+)")


def local_links(path, text):
    fence = None
    text = re.sub(r"<!--.*?-->", lambda m: "\n" * m.group().count("\n"), text, flags=re.S)
    for line_no, line in enumerate(text.splitlines(), 1):
        if fence:
            if re.fullmatch(r" {0,3}" + fence + fence[0] + r"*\s*", line):
                fence = None
            continue
        opening = FENCE.match(line)
        if opening:
            fence = opening[1]
            continue
        line = re.sub(r"(`+).*?\1", "", line)
        for match in LINK.finditer(line):
            href = unescape(next(group for group in match.groups() if group))
            target = unquote(re.split(r"[?#]", href, maxsplit=1)[0])
            if not target or target.startswith("//"):
                continue
            if re.match(r"^(?:https?|mailto|tel|data):", target, re.I):
                continue
            yield line_no, posixpath.normpath(posixpath.join(posixpath.dirname(path), target))
    if fence:
        raise ValueError("代码围栏未闭合")


def check():
    # Git names preserve case even on case-insensitive local file systems.
    tracked = subprocess.check_output(["git", "ls-files", "-z"], cwd=ROOT).decode().split("\0")
    files = {name for name in tracked if name and (ROOT / name).is_file()}
    targets = files | {str(parent) for name in files for parent in PurePosixPath(name).parents}
    docs = {name for name in files if name.endswith(".md")
            and ("/" not in name or name.startswith("docs/") or name == TEMPLATE)}
    errors = []
    for missing in sorted((set(ENTRY_LINKS) | {TEMPLATE}) - docs):
        errors.append(f"{missing}: 缺少协作入口")
    count = 0
    for path in sorted(docs):
        text = (ROOT / path).read_text(encoding="utf-8-sig")
        if not text.strip():
            errors.append(f"{path}: 文档为空")
        linked = set()
        try:
            for line, target in local_links(path, text):
                count += 1
                linked.add(target)
                if target not in targets:
                    errors.append(f"{path}:{line}: 链接无效 {target}，请检查大小写、路径及 Git 跟踪状态")
        except ValueError as error:
            errors.append(f"{path}: {error}")
        for missing in sorted(ENTRY_LINKS.get(path, set()) - linked):
            errors.append(f"{path}: 缺少指向 {missing} 的协作入口链接")
    for error in errors:
        print(error)
    print(f"协作文档：{len(docs)} 个文件，{count} 个本地链接，{len(errors)} 个错误")
    return bool(errors)


if __name__ == "__main__":
    sys.exit(check())
