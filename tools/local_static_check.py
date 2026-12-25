#!/usr/bin/env python3
"""在没有完整 Xcode 的机器上，逼近编译器能发现的错误，把 CI 往返压到最低。

只做语法 + 局部语义检查，不替代真正的 xcodebuild：
- swiftc -frontend -parse：全量语法检查（很快，661 个文件秒级）
- 成员初始化参数顺序检查：Swift 的 memberwise init 严格按属性声明顺序生成，
  调用处顺序错位会在 CI 上直接编译失败。这是本项目真实踩过的坑
  （HomeDockView 的 expandSignal 位置），纯 parse 抓不到，必须单独查。

用法：
    python3 tools/local_static_check.py            # 全量检查
    python3 tools/local_static_check.py --quick    # 只跑 parse
    python3 tools/local_static_check.py --files a.swift b.swift
退出码：0 = 通过，1 = 发现问题。
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SOURCE_DIRS = ["mtsk", "mtskWidgets", "WidgetShared"]
# 这几个目录里的文件不参与成员初始化检查：测试目标里大量用 helper 工厂函数，
# 与 app target 的实际调用点混在一起时噪音大于价值。
SKIP_DIRS = {"mtskTests", "mtskUITests"}

# Swift 属性声明：@Binding var x: T / var x: T / let x: T
PROPERTY_RE = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*"
    r"(?:public\s+|internal\s+|private\s+|fileprivate\s+)?"
    r"(?:var|let)\s+(?P<name>[A-Za-z_]\w*)\s*:",
    re.MULTILINE,
)

# 调用点：SomeType(label: value, label2: value2)
CALL_RE = re.compile(r"\b(?P<type>[A-Z]\w*)\s*\(", re.MULTILINE)


def iter_swift_files(paths: list[str]) -> list[Path]:
    if paths:
        return [Path(p).resolve() for p in paths if Path(p).suffix == ".swift"]
    files: list[Path] = []
    for directory in SOURCE_DIRS:
        root = REPO_ROOT / directory
        if not root.exists():
            continue
        files.extend(
            p for p in root.rglob("*.swift")
            if not any(part in SKIP_DIRS for part in p.parts)
        )
    return sorted(files)


def _swift_version() -> tuple[int, int]:
    """本机 swiftc 版本，用于过滤掉"旧编译器不认识新语法"造成的假阳性。"""
    try:
        out = subprocess.run(
            ["xcrun", "swiftc", "--version"],
            capture_output=True, text=True,
        ).stdout
    except OSError:
        return (0, 0)
    match = re.search(r"Swift version (\d+)\.(\d+)", out)
    if not match:
        return (0, 0)
    return (int(match.group(1)), int(match.group(2)))


# 新语法 → 最低 Swift 版本。
# 本机 CLT 通常是 Swift 5.8，而 CI 用 Xcode 27（Swift 6.4）。
# 用旧编译器解析新语法会报一堆"expected initial value after '='"之类的假错误，
# 必须按版本过滤，否则脚本会被噪音淹没，失去意义。
NEW_SYNTAX_MIN_VERSION: list[tuple[int, int, str]] = [
    (5, 9, "if let shorthand"),        # if let x {  /  guard let x else
    (5, 9, "if/switch expressions"),   # let x = if cond { ... } else { ... }
    (5, 10, "nonisolated(unsafe)"),
]


def _is_version_noise(line: str) -> bool:
    """判断一条 parse 错误是否只是"编译器太老不认识新语法"。"""
    if ": error:" not in line:
        return False
    # 新语法典型报错形态
    noise_markers = (
        "expected initial value after '='",
        "consecutive statements on a line must be separated by ';'",
        "consecutive declarations on a line must be separated by ';'",
        "expected 'var' keyword in property declaration",
        "expected 'let' keyword in property declaration",
    )
    if any(marker in line for marker in noise_markers):
        return True
    # nonisolated(unsafe) 在旧编译器下报 unknown attribute
    if "nonisolated" in line and ("unknown attribute" in line or "not available" in line):
        return True
    return False


def run_parse(files: list[Path]) -> int:
    """全量语法检查。一次喂给 swiftc，避免 661 次进程启动开销。"""
    if not files:
        print("没有找到 Swift 文件")
        return 0
    major, minor = _swift_version()
    cmd = ["xcrun", "swiftc", "-frontend", "-parse"] + [str(f) for f in files]
    print(f"[1/2] 语法检查 {len(files)} 个文件（本机 Swift {major}.{minor}）…")
    result = subprocess.run(cmd, capture_output=True, text=True)
    stderr = result.stderr or ""
    raw_errors = [line for line in stderr.splitlines() if ": error:" in line]

    # 旧编译器不认识的新语法：降级为提示，不算失败
    may_lack_syntax_support = (0, 0) < (major, minor) < (5, 10)
    noise = [line for line in raw_errors if may_lack_syntax_support and _is_version_noise(line)]
    real = [line for line in raw_errors if line not in noise]

    if noise:
        print(f"  ⚠ 跳过 {len(noise)} 条「新语法不被 Swift {major}.{minor} 支持」提示"
              f"（CI 的 Swift 6.4 支持，不影响 CI 构建）")
    if real:
        print(f"  ✗ 发现 {len(real)} 处语法错误：")
        for line in real[:40]:
            print("   ", line)
        if len(real) > 40:
            print(f"    … 还有 {len(real) - 40} 处")
        return 1
    if result.returncode != 0 and not noise:
        print(stderr.strip() or "  ✗ Swift 语法检查未能运行")
        return 1
    print("  ✓ 语法检查通过（无真实语法错误）")
    return 0


def collect_property_order(
    files: list[Path],
) -> tuple[dict[str, list[list[str]]], dict[str, Path], dict[str, int]]:
    """扫描每个 struct 的全部合法初始化参数顺序。

    返回 (类型名 -> 合法参数顺序列表, 类型名 -> 声明所在文件, 类型名 -> 出现次数)。

    关键点：
    - 必须按“精确的结构体块”提取属性和 init，不能用全文正则扫。
    - 结构体允许定义多个重载 init（含同仓 extension 里的便利 init），
      必须收集全部候选签名，避免对合法重载误报。
    - 一旦结构体本体定义了自定义 init，Swift 不再合成默认 memberwise init。
    """
    orders: dict[str, list[list[str]]] = {}
    decl_files: dict[str, Path] = {}
    decl_counts: dict[str, int] = {}
    extension_inits: dict[str, list[list[str]]] = {}
    unparsed_types: set[str] = set()

    parsed_files: list[tuple[Path, str]] = []
    for path in files:
        try:
            text = path.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        parsed_files.append((path, text))
        for type_name, body in _iter_top_level_bodies(text, keyword="extension"):
            has_init, sigs, has_unparsed = _extract_all_init_labels(body)
            if has_init:
                if has_unparsed:
                    unparsed_types.add(type_name)
                if sigs:
                    extension_inits.setdefault(type_name, []).extend(sigs)

    for path, text in parsed_files:
        for type_name, body in _iter_top_level_bodies(text, keyword="struct"):
            decl_counts[type_name] = decl_counts.get(type_name, 0) + 1
            decl_files.setdefault(type_name, path)
            if decl_counts[type_name] > 1:
                continue

            has_init, sigs, has_unparsed = _extract_all_init_labels(body)
            if has_unparsed:
                unparsed_types.add(type_name)
            candidates: list[list[str]] = []
            if has_init:
                candidates.extend(sigs)
            else:
                props = _extract_top_level_properties(body)
                if len(props) >= 2:
                    candidates.append(props)
            if type_name in extension_inits:
                candidates.extend(extension_inits[type_name])
            if candidates and type_name not in unparsed_types:
                orders[type_name] = candidates

    for type_name in unparsed_types:
        orders.pop(type_name, None)
    return orders, decl_files, decl_counts


def _extract_top_level_properties(body: str) -> list[str]:
    """提取结构体体里"直接属于该结构体"的存储属性名。

    嵌套 struct / enum / 闭包体内的属性不属于 memberwise init，
    必须排除，否则同名嵌套类型会污染顺序表。
    """
    props: list[str] = []
    depth = 0
    for line in body.splitlines():
        stripped = line.strip()
        # 深度 0 处遇到嵌套类型声明 → 跳到配平花括号为止
        if depth == 0 and re.match(
            r"(?:public\s+|internal\s+|private\s+|fileprivate\s+|package\s+)?"
            r"(?:final\s+)?(?:struct|class|enum|extension|protocol)\s+\w+",
            stripped,
        ):
            depth = _count_braces(stripped)
            if depth <= 0:
                depth = 1
            continue
        if depth == 0:
            # 局部变量声明出现在函数体内（缩进 > 0），而结构体属性缩进为 1 层。
            # 用缩进层级过滤：只取缩进恰好比结构体体多一层的行。
            m = PROPERTY_RE.match(line)
            if m:
                name = m.group("name")
                if name.startswith("_") or name in props:
                    continue
                # 计算属性（var x: T { ... }）不参与 memberwise init，排除。
                # 判据：类型后面跟着 '{' 且同行没有 '='。
                tail = line[m.end():]
                if "{" in tail and "=" not in tail.split("{")[0]:
                    continue
                props.append(name)
        else:
            depth += _count_braces(stripped)
            if depth < 0:
                depth = 0
    return props


def _count_braces(line: str) -> int:
    """统计一行里花括号的净数量（忽略字符串里的花括号）。"""
    net = 0
    in_string = False
    escaped = False
    for ch in line:
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if ch == '"':
            in_string = not in_string
            continue
        if in_string:
            continue
        if ch == "{":
            net += 1
        elif ch == "}":
            net -= 1
    return net


def _iter_top_level_bodies(text: str, keyword: str = "struct") -> list[tuple[str, str]]:
    """迭代文本中每个顶层 struct/extension 的 (名字, 块体内容)。

    只取顶层（花括号深度为 0 处声明）的块，并按花括号配平截取其体，
    避免把嵌套类型的属性或 init 算到外层头上。
    """
    results: list[tuple[str, str]] = []
    decl_re = re.compile(
        r"^(?P<indent>[ \t]*)"
        r"(?:public\s+|internal\s+|private\s+|fileprivate\s+|package\s+)?"
        r"(?:final\s+)?"
        rf"{keyword}\s+(?P<name>[A-Z]\w*)\s*(?::[^{{]*)?\{{",
        re.MULTILINE,
    )
    for match in decl_re.finditer(text):
        # 只接受缩进为 0（顶层）的声明
        if match.group("indent"):
            continue
        open_brace = text.index("{", match.start())
        depth = 0
        i = open_brace
        n = len(text)
        while i < n:
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        if depth != 0:
            continue  # 文件截断，跳过
        results.append((match.group("name"), text[open_brace + 1:i]))
    return results


def _iter_struct_bodies(text: str) -> list[tuple[str, str]]:
    return _iter_top_level_bodies(text, keyword="struct")


def _parse_init_params(body: str, open_paren_index: int) -> tuple[list[str], bool]:
    """从左括号起解析单个 init 的参数外部标签列表。

    返回 (标签列表, 是否存在无标签参数或无法可靠解析的语法)。
    """
    depth = 0
    bracket = 0   # [] <> 嵌套深度
    i = open_paren_index
    labels: list[str] = []
    n = len(body)
    while i < n:
        ch = body[i]
        if ch == "(":
            depth += 1
            i += 1
            continue
        if ch == ")":
            depth -= 1
            i += 1
            if depth == 0:
                break
            continue
        if ch == "[" or ch == "<":
            bracket += 1
            i += 1
            continue
        if ch == "]" or ch == ">":
            bracket = max(0, bracket - 1)
            i += 1
            continue
        if depth == 1 and bracket == 0:
            # 仅在参数起始位置识别形参外部标签：`label:` 或 `ext internal:` 或 `_ internal:`
            if _at_param_start(body, i):
                # 跳过属性修饰如 @escaping / @ViewBuilder
                m_attr = re.match(r"\s*(?:@\w+(?:\([^)]*\))?\s+)+", body[i:])
                if m_attr:
                    i += m_attr.end()
                    continue
                m_unnamed = re.match(r"\s*_\s+[A-Za-z_]\w*\s*:", body[i:])
                if m_unnamed:
                    return [], True
                m_named = re.match(r"\s*([A-Za-z_]\w*)(?:\s+[A-Za-z_]\w*)?\s*:", body[i:])
                if m_named:
                    labels.append(m_named.group(1))
                    i += m_named.end()
                    continue
        i += 1
    if depth != 0:
        return [], True
    return labels, False


def _extract_all_init_labels(body: str) -> tuple[bool, list[list[str]], bool]:
    """提取块体顶层全部自定义 init 的参数标签顺序列表。

    返回 (是否存在自定义 init, 解析成功的签名列表, 是否存在含无标签参数或解析不确定的 init)。
    自动跳过嵌套类型体内的 init 与 `init(from decoder:)`。
    """
    init_re = re.compile(
        r"^(?:[ \t]*)(?:@\w+(?:\([^)]*\))?\s+)*"
        r"(?:public\s+|internal\s+|private\s+|fileprivate\s+|package\s+)?"
        r"(?:convenience\s+|required\s+|override\s+)?"
        r"init[?!]?\s*(?:<[^>]+>)?\s*\("
    )
    has_any_init = False
    signatures: list[list[str]] = []
    has_unparsed = False

    depth = 0
    offset = 0
    for line in body.splitlines(keepends=True):
        stripped = line.strip()
        if depth == 0 and init_re.match(line):
            open_paren = offset + line.index("(")
            labels, unparsed = _parse_init_params(body, open_paren)
            # Decodable 的 `init(from decoder:)` 不影响普通业务初始化判断
            if labels != ["from"]:
                has_any_init = True
                if unparsed:
                    has_unparsed = True
                elif len(labels) >= 2:
                    signatures.append(labels)
        depth += _count_braces(stripped)
        if depth < 0:
            depth = 0
        offset += len(line)
    return has_any_init, signatures, has_unparsed


def check_memberwise_calls(
    files: list[Path],
    orders: dict[str, list[list[str]]],
    decl_files: dict[str, Path],
    decl_counts: dict[str, int],
) -> int:
    """检查具名成员初始化调用的标签顺序是否与声明一致。

    Swift 的 memberwise init 参数顺序 = 属性声明顺序；自定义 init 则按其签名集合。
    顺序错位会在编译期报 "incorrect argument labels in call"，
    这是本项目反复踩的坑，纯 parse 抓不到，必须单独查。

    降噪策略（宁可漏报，绝不误报）：
    - 类型名在全项目必须唯一。同名类型（不同文件各定义一份）直接跳过，
      因为无法确定调用点用的是哪一个。
    - 仅当调用标签全部属于某个合法 init 签名且交集 >= 2 时才判定；
      只要匹配任意一个合法重载签名的顺序即通过。
    """
    if not orders:
        print("[2/2] 成员初始化检查：没收集到可检查的类型")
        return 0
    problems: list[str] = []
    checked = 0
    for path in files:
        try:
            text = path.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for call in CALL_RE.finditer(text):
            type_name = call.group("type")
            candidates = orders.get(type_name)
            if not candidates:
                continue
            # 同名类型定义在多处 → 无法确定是哪个，跳过（避免误报）
            if decl_counts.get(type_name, 0) > 1:
                continue
            labels = _extract_labels(text, call.end() - 1)
            if len(labels) < 2:
                continue
            compatible = [
                cand for cand in candidates
                if len(cand) >= 2 and all(l in cand for l in labels)
            ]
            if not compatible:
                continue
            checked += 1
            matched = any(
                labels == [l for l in cand if l in labels]
                for cand in compatible
            )
            if not matched:
                expected_known = [l for l in compatible[0] if l in labels]
                line_no = text[:call.start()].count("\n") + 1
                try:
                    rel = path.relative_to(REPO_ROOT).as_posix()
                except ValueError:
                    rel = path.as_posix()
                problems.append(
                    f"{rel}:{line_no}: "
                    f"{type_name} 初始化标签顺序与声明不符\n"
                    f"      期望顺序: {' -> '.join(expected_known)}\n"
                    f"      实际调用: {' -> '.join(labels)}"
                )
    print(f"[2/2] 成员初始化检查：比对 {checked} 处调用")
    if problems:
        print(f"  ✗ 发现 {len(problems)} 处顺序问题：")
        for p in problems[:20]:
            print("   ", p)
        if len(problems) > 20:
            print(f"    … 还有 {len(problems) - 20} 处")
        return 1
    print("  ✓ 未发现顺序问题")
    return 0


def _extract_labels(text: str, start: int) -> list[str]:
    """从 start 处开始提取"本层"的实参标签。

    start 必须指向调用的**左括号**。本层 = 深度恰好为 1，
    即最外层调用自身的实参；嵌套调用（如 Foo(a: Bar(b: 1))）里的
    标签属于 Bar，不算 Foo 的。

    难点是方括号：`book: [:]` 这种空数组字面量、`[String: String]` 类型注解里
    都有冒号但不是标签。'[' 按配平方式整段跳过 —— 不能用 find(']')，
    否则 `[:]` 会让深度错位，导致后续真正的参数被误判成嵌套层。
    """
    depth = 0      # 圆括号深度
    square = 0     # 方括号深度
    i = start
    labels: list[str] = []
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "(":
            depth += 1
            i += 1
            continue
        if ch == ")":
            depth -= 1
            i += 1
            if depth == 0:
                break
            continue
        if ch == "[":
            square += 1
            i += 1
            while i < n and square > 0:
                if text[i] == "[":
                    square += 1
                elif text[i] == "]":
                    square -= 1
                i += 1
            continue
        if depth == 1:
            # 只在"参数起始位置"认标签：紧跟 '(' 或 ',' 之后。
            # 这样三元运算符 `a ? b : c` 里的冒号不会被误当成标签分隔符
            # （如 title: issue.message.isEmpty ? issue.title : issue.message）。
            m = re.match(r"\s*([A-Za-z_]\w*)\s*:", text[i:])
            if m and _at_param_start(text, i):
                labels.append(m.group(1))
                i += m.end()
                continue
        i += 1
    return labels


def _at_param_start(text: str, pos: int) -> bool:
    """pos 处是否处于实参起始位置（前面是 '(' 或 ','，中间只有空白/换行）。"""
    j = pos - 1
    while j >= 0 and text[j] in " \t\n\r":
        j -= 1
    if j < 0:
        return True
    return text[j] in "(,"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--quick", action="store_true", help="只跑语法检查")
    parser.add_argument("--memberwise-only", action="store_true", help="仅跑跨平台成员初始化顺序检查（无需 swiftc）")
    parser.add_argument("--files", nargs="*", default=None, help="只检查指定文件")
    args = parser.parse_args()

    files = iter_swift_files(args.files or [])
    if not files:
        print("没有找到待检查的 Swift 文件")
        return 0

    rc = 0
    if not args.memberwise_only:
        rc = run_parse(files)
        if rc != 0 or args.quick:
            return rc

    orders, decl_files, decl_counts = collect_property_order(files)
    rc2 = check_memberwise_calls(files, orders, decl_files, decl_counts)
    return rc or rc2


if __name__ == "__main__":
    sys.exit(main())
