#!/usr/bin/env python3
"""Render a lab manifest template to stdout.

Template language (deliberately tiny, so manifests stay plain YAML you can read):

  __NAME__              replaced with the environment variable NAME. Every placeholder
                        must be set (an empty string is allowed); unset ones are an error.

  <yaml line>  #@if FLAG
                        keep this line only when FLAG is true (true/1/yes/on, case-insensitive).
  <yaml line>  #@if !FLAG
                        keep this line only when FLAG is false.

  #@if FLAG             keep the lines up to the matching #@endif (or #@else) only when FLAG
  ...                   is true. Blocks nest. The directive lines themselves are dropped.
  #@else
  ...
  #@endif

  FLAG may also be NAME=value or NAME!=value (string comparison), e.g.  #@if NIXL_PROFILE=ib

  - __NAME__   #@split  a list-item line with exactly one placeholder: NAME is split like a shell
                        command line (quotes respected) and the line is repeated once per word, each
                        word as a double-quoted YAML string. Empty NAME = the line disappears. E.g.
                        VLLM_EXTRA_ARGS='--max-model-len 8192 --kv-transfer-config \'{"a":1}\''

Usage: render.py TEMPLATE [TEMPLATE...]      (multiple templates are joined with '---')
       render.py --vars TEMPLATE...          (list the variables the templates use)
Exit 2 with a list of the missing variables if any placeholder is unset.
"""
import json
import os
import re
import shlex
import sys

PLACEHOLDER = re.compile(r"__([A-Z][A-Z0-9_]*)__")
DIRECTIVE = re.compile(r"^\s*#@(if|else|endif)\b\s*(.*?)\s*$")
TRAILING_IF = re.compile(r"\s+#@if\s+(\S+)\s*$")
TRAILING_SPLIT = re.compile(r"\s+#@split\s*$")
TRUE = {"true", "1", "yes", "on"}


def truthy(cond: str, path: str, lineno: int) -> bool:
    neg = cond.startswith("!")
    cond = cond[1:] if neg else cond
    if "!=" in cond:
        name, want = cond.split("!=", 1)
        res = os.environ.get(name, "") != want
    elif "=" in cond:
        name, want = cond.split("=", 1)
        res = os.environ.get(name, "") == want
    else:
        name = cond
        res = os.environ.get(name, "").strip().lower() in TRUE
    if not re.fullmatch(r"[A-Z][A-Z0-9_]*", name):
        sys.exit(f"{path}:{lineno}: bad #@if condition '{cond}'")
    return res != neg


def conditions(path: str, lines):
    """Apply #@if blocks and trailing #@if markers; yield the kept lines."""
    stack = []  # each entry: [parent_active, this_branch_active, seen_else]
    active = True
    for n, line in enumerate(lines, 1):
        m = DIRECTIVE.match(line)
        if m:
            kind, cond = m.groups()
            if kind == "if":
                if not cond:
                    sys.exit(f"{path}:{n}: '#@if' needs a condition")
                branch = truthy(cond, path, n)
                stack.append([active, branch, False])
                active = active and branch
            elif kind == "else":
                if not stack or stack[-1][2]:
                    sys.exit(f"{path}:{n}: unexpected '#@else'")
                stack[-1][2] = True
                stack[-1][1] = not stack[-1][1]
                active = stack[-1][0] and stack[-1][1]
            else:
                if not stack:
                    sys.exit(f"{path}:{n}: unexpected '#@endif'")
                active = stack.pop()[0]
            continue
        if not active:
            continue
        t = TRAILING_IF.search(line)
        if t:
            if not truthy(t.group(1), path, n):
                continue
            line = line[: t.start()] + "\n"
        yield n, line
    if stack:
        sys.exit(f"{path}: {len(stack)} '#@if' block(s) not closed with '#@endif'")


def main(argv):
    list_vars = bool(argv) and argv[0] == "--vars"
    paths = argv[1:] if list_vars else argv
    if not paths:
        sys.exit(__doc__)

    if list_vars:
        names = set()
        for p in paths:
            text = open(p, encoding="utf-8").read()
            code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#") or l.lstrip().startswith("#@"))
            names.update(PLACEHOLDER.findall(code))
            names.update(re.findall(r"#@if\s+!?([A-Z][A-Z0-9_]*)", text))
        print("\n".join(sorted(names)))
        return 0

    out, missing = [], {}
    for p in paths:
        with open(p, encoding="utf-8") as f:
            lines = f.readlines()
        doc = []
        for n, line in conditions(p, lines):
            if line.lstrip().startswith("#"):  # comments may mention __PLACEHOLDERS__ as docs
                doc.append(line)
                continue
            sp = TRAILING_SPLIT.search(line)
            if sp:
                line = line[: sp.start()]
                names = PLACEHOLDER.findall(line)
                if len(names) != 1:
                    sys.exit(f"{p}:{n}: '#@split' needs exactly one placeholder on the line")
                if names[0] not in os.environ:
                    missing.setdefault(names[0], f"{os.path.relpath(p)}:{n}")
                    continue
                for word in shlex.split(os.environ[names[0]]):
                    doc.append(line.replace(f"__{names[0]}__", json.dumps(word)) + "\n")
                continue

            def sub(m):
                name = m.group(1)
                if name not in os.environ:
                    missing.setdefault(name, f"{os.path.relpath(p)}:{n}")
                    return m.group(0)
                return os.environ[name]
            doc.append(PLACEHOLDER.sub(sub, line))
        out.append("".join(doc).rstrip("\n") + "\n")

    if missing:
        for name, where in sorted(missing.items()):
            print(f"render: __{name}__ is not set (first used at {where})", file=sys.stderr)
        return 2
    sys.stdout.write("---\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
