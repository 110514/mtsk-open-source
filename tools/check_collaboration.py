"""Run the same build-free checks locally and on pull requests."""
import argparse
from pathlib import Path
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="HEAD", help="模块边界的比较基线，默认检查本地未提交变更")
    args = parser.parse_args()
    checks = [
        ("模块边界", "tools/check_module_boundaries.py", "--base", args.base),
        ("协作文档", "tools/check_architecture_docs.py"),
        ("主题边界", "tools/check_theme_boundaries.py"),
        ("成员初始化顺序", "tools/local_static_check.py", "--memberwise-only"),
        ("检查脚本自测", "-m", "unittest", "discover", "-s", "tools/tests"),
    ]
    failures = []
    for label, *command in checks:
        print(f"\n== {label} ==", flush=True)
        result = subprocess.run([sys.executable, "-X", "utf8", "-B", *command], cwd=ROOT)
        if result.returncode:
            failures.append(label)
    if failures:
        sys.exit("检查失败：" + "、".join(failures))
    print("\n协作检查通过。未构建 App。")


if __name__ == "__main__":
    main()
