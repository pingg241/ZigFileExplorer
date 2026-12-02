"""PowerShell 把弯引号（“ ” „ 和 ‘ ’ ‚ ‛）也当成字符串的引号：写在 "..." 里的“文档”会提前结束字符串，
整个 run 脚本解析失败，一个检查都不跑。这里在 CI 一开始就把它们找出来。

用法：python ci/check-ps-quotes.py .github/workflows/windows.yml
"""
import sys

DQ = "\"“”„"
SQ = "'‘’‚‛"

bad = 0
for path in sys.argv[1:]:
    for no, line in enumerate(open(path, encoding="utf-8"), 1):
        s = line.strip()
        if s.startswith("#") or s.startswith("- name:") or s.startswith("name:"):
            continue
        quote = None  # 当前所在的 ASCII 引号
        for i, c in enumerate(line):
            if quote is None:
                if c == "#" and (i == 0 or line[i - 1] in " \t"):
                    break  # 行尾注释
                if c in ("\"", "'"):
                    quote = c
            elif c == quote:
                quote = None
            elif quote == "\"" and c in DQ[1:] or quote == "'" and c in SQ[1:]:
                print(f"{path}:{no}: 字符串里的弯引号 {c!r} 会被 PowerShell 当成引号：{s[:100]}")
                bad += 1
sys.exit(1 if bad else 0)
