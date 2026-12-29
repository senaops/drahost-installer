#!/usr/bin/env python3
"""Small JSON helper used by DraHost Installer (no jq dependency required).

Commands:
  validate <file>                 -> exit 0/1
  get <file> <path> [default]     -> print scalar/compact JSON, exit 1 if missing
  len <file> <path>               -> print length of list/dict/string
  keys <file> <path>              -> print newline separated keys
  type <file> <path>              -> print JSON type name
Paths use dot notation, e.g. "result.0.id", "meta.version". Root path is "".
"""
import json
import sys


def fail(msg, code=1):
    print(msg, file=sys.stderr)
    sys.exit(code)


def load(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError:
        fail(f"JSON file not found: {path}")
    except json.JSONDecodeError as exc:
        fail(f"Invalid JSON in {path}: {exc}")


def lookup(data, path):
    if path in ("", "."):
        return data
    current = data
    for part in path.split("."):
        if isinstance(current, list):
            try:
                idx = int(part)
            except ValueError:
                raise KeyError(path)
            if idx < 0 or idx >= len(current):
                raise KeyError(path)
            current = current[idx]
        elif isinstance(current, dict):
            if part not in current:
                raise KeyError(path)
            current = current[part]
        else:
            raise KeyError(path)
    return current


def main(argv):
    if len(argv) < 3:
        fail("usage: json_helper.py <validate|get|len|keys|type> <file> [path] [default]")
    cmd, path = argv[1], argv[2]
    if cmd == "validate":
        load(path)
        return 0
    data = load(path)
    arg_path = argv[3] if len(argv) > 3 else ""
    default = argv[4] if len(argv) > 4 else None
    try:
        value = lookup(data, arg_path)
    except KeyError:
        if default is not None:
            print(default)
            return 0
        return 1
    if cmd == "get":
        if value is None:
            if default is not None:
                print(default)
            return 0
        if isinstance(value, bool):
            print("true" if value else "false")
        elif isinstance(value, (dict, list)):
            print(json.dumps(value, separators=(",", ":"), ensure_ascii=False))
        else:
            print(value)
        return 0
    if cmd == "len":
        if isinstance(value, (list, dict, str)):
            print(len(value))
            return 0
        return 1
    if cmd == "keys":
        if isinstance(value, dict):
            for key in value.keys():
                print(key)
            return 0
        return 1
    if cmd == "type":
        if value is None:
            print("null")
        elif isinstance(value, bool):
            print("boolean")
        elif isinstance(value, (int, float)):
            print("number")
        elif isinstance(value, str):
            print("string")
        elif isinstance(value, list):
            print("array")
        else:
            print("object")
        return 0
    fail(f"unknown command: {cmd}")
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
