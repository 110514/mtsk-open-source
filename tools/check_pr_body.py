"""Validate pull request description against .github/pull_request_template.md."""
import argparse
import os
from pathlib import Path
import re
import sys


REQUIRED_SECTIONS = (
    "## 用户目标与范围",
    "## 影响与复用",
    "## 验证证据",
    "## 未验证项与评审重点",
)
TEMPLATE_HINT = "提交前请删除本提示"
PLACEHOLDER_RE = re.compile(r"【[^】]+】")
FENCE_RE = re.compile(r"^\s*(```+|~~~+)")


def strip_fenced_and_inline_code(text: str) -> str:
    """Ignore code blocks and inline code spans so doc examples mentioning placeholders do not false-positive."""
    lines = []
    fence = None
    for line in text.splitlines():
        if fence:
            if re.fullmatch(r"\s*" + re.escape(fence[0]) + r"{" + str(len(fence)) + r",}\s*", line):
                fence = None
            continue
        match = FENCE_RE.match(line)
        if match:
            fence = match.group(1)
            continue
        lines.append(re.sub(r"(`+).*?\1", "", line))
    return "\n".join(lines)


def validate_pr_body(body: str, is_draft: bool = False) -> list[str]:
    cleaned = body.strip()
    if not cleaned:
        return ["PR 正文为空，请按 .github/pull_request_template.md 完整填写。"]

    prose = strip_fenced_and_inline_code(cleaned)
    errors: list[str] = []
    if TEMPLATE_HINT in prose:
        errors.append("PR 正文仍保留模板顶部填写提示（“提交前请删除本提示”），请删除。")

    placeholders = PLACEHOLDER_RE.findall(prose)
    if placeholders:
        preview = "、".join(placeholders[:3])
        errors.append(f"PR 正文残留未替换占位符：{preview}")

    missing_sections = [
        section for section in REQUIRED_SECTIONS
        if not re.search(r"^\s*" + re.escape(section) + r"\s*$", prose, re.MULTILINE)
    ]
    if missing_sections:
        errors.append("PR 正文缺少必填章节：" + "、".join(missing_sections))

    if is_draft and errors:
        return []
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--file", type=Path, help="从文件读取 PR 正文（默认读取环境变量 PR_BODY）")
    parser.add_argument("--draft", action="store_true", help="按草稿 PR 处理（仅提醒不阻断）")
    args = parser.parse_args()

    body = args.file.read_text(encoding="utf-8") if args.file else os.environ.get("PR_BODY", "")
    is_draft = args.draft or os.environ.get("PR_IS_DRAFT", "").lower() == "true"

    raw_errors = validate_pr_body(body, is_draft=False)
    if raw_errors:
        if is_draft:
            print("草稿 PR 提醒（转为 Ready for review 前请补全）：")
            for err in raw_errors:
                print(f"  - {err}")
            return 0
        for err in raw_errors:
            print(f"error: {err}")
        return 1

    print("PR 正文模板检查通过。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
