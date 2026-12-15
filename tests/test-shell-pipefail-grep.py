#!/usr/bin/env python3
"""Reject `cmd | grep -q` pipelines in bash scripts that enable pipefail.

`grep -q`, `-m` and `-L` may exit before reading all input. The producer can
then die from SIGPIPE, and pipefail turns that into a failed pipeline even
though grep matched (ShellCheck 0.12 SC2337). CI's packaged ShellCheck predates
that check, so this scan keeps the rule independent of the ShellCheck version.
Feed grep with `<<<"$var"` or `< <(cmd)` instead.
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PIPE_TO_GREP = re.compile(r"(?<!\|)\|(?!\|)\s*grep\b(?P<args>[^|;&<>]*)")
EARLY_EXIT_LONG = ("--quiet", "--silent", "--max-count", "--files-without-match")


def early_exit_grep(line: str) -> bool:
    code = line.split("#", 1)[0] if line.lstrip().startswith("#") else line
    for match in PIPE_TO_GREP.finditer(code):
        for token in match.group("args").split():
            if token == "--":
                break
            if token.startswith(EARLY_EXIT_LONG):
                return True
            short = re.fullmatch(r"-([A-Za-z]+)\d*", token)
            if short and re.search(r"[qmL]", short.group(1)):
                return True
            if not token.startswith("-"):
                break
    return False


def bash_scripts() -> list[Path]:
    tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files"], check=True,
                             capture_output=True, text=True).stdout.split()
    out = []
    for rel in tracked:
        path = ROOT / rel
        if not path.is_file():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        first = text.split("\n", 1)[0]
        if (rel.endswith(".sh") or "bash" in first) and "pipefail" in text:
            out.append(path)
    return out


def self_check() -> None:
    bad = [
        "readelf -h \"$f\" | grep -q 'Machine:.*AArch64' || die x",
        "printf '%s\\n' \"$out\" | grep -Fq -- \"--target\" || die x",
        "  | grep -Fq \"/armbian/.tmp\" \\",
        "if ! grep -E '^B' \"$LOG\" | grep -qv ': CPU$'; then",
        "cmd | grep --quiet foo",
        "cmd | grep -m1 foo",
    ]
    good = [
        "grep -q 'Machine:.*AArch64' < <(readelf -h \"$f\") || die x",
        "grep -Fq -- \"--target\" <<<\"$out\" || die x",
        "cmd | grep foo > out.txt",
        "cmd || grep -q foo file",
        "# readelf -h x | grep -q y",
        "cmd | grep -E 'a|b' | sort",
    ]
    for line in bad:
        assert early_exit_grep(line), f"detector missed: {line}"
    for line in good:
        assert not early_exit_grep(line), f"detector false positive: {line}"
    print("PASS: detector flags early-exit grep pipelines and accepts redirected input")


def main() -> int:
    self_check()
    findings = []
    for path in bash_scripts():
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if early_exit_grep(line):
                findings.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
    if findings:
        print("FAIL: pipefail scripts pipe into an early-exit grep (use <<< or < <(...)):")
        print("\n".join(findings))
        return 1
    print("PASS: no pipefail bash script pipes into grep -q/-m/-L")
    return 0


if __name__ == "__main__":
    sys.exit(main())
