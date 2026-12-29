#!/usr/bin/env python3
"""Write/update a Laravel .env file without putting secrets on the command line.

Usage:
    env_writer.py <base_file> <output_file> KEY=ENVVAR [KEY=ENVVAR ...]

Each KEY's value is read from the environment variable ENVVAR (so secrets such
as DB_PASSWORD never appear in argv/ps). Existing keys in the base file are
replaced in place; new keys are appended. Unknown/commented lines are preserved.
The output is written atomically with mode 0600.
"""
import os
import sys
import tempfile


def main(argv):
    if len(argv) < 4:
        print("usage: env_writer.py <base_file> <output_file> KEY=ENVVAR [...]", file=sys.stderr)
        return 2
    base_file, output_file = argv[1], argv[2]
    mapping = []
    for item in argv[3:]:
        if "=" not in item:
            print(f"invalid KEY=ENVVAR argument: {item}", file=sys.stderr)
            return 2
        key, env_name = item.split("=", 1)
        if env_name not in os.environ:
            print(f"environment variable not set: {env_name}", file=sys.stderr)
            return 2
        value = os.environ[env_name]
        if "\n" in value or "\r" in value:
            print(f"value for {key} contains a newline; refusing", file=sys.stderr)
            return 2
        mapping.append((key, value))
    try:
        with open(base_file, "r", encoding="utf-8") as fh:
            lines = fh.read().splitlines()
    except FileNotFoundError:
        lines = []

    seen = set()
    output = []
    keys = dict(mapping)
    for line in lines:
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and "=" in line:
            candidate = line.split("=", 1)[0].strip()
            if candidate in keys:
                if candidate in seen:
                    continue  # drop duplicate definitions
                output.append(f"{candidate}={keys[candidate]}")
                seen.add(candidate)
                continue
        output.append(line)
    for key, value in mapping:
        if key not in seen:
            output.append(f"{key}={value}")
    content = "\n".join(output).rstrip("\n") + "\n"

    out_dir = os.path.dirname(os.path.abspath(output_file)) or "."
    os.makedirs(out_dir, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".env.", dir=out_dir)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
        os.replace(tmp, output_file)
        os.chmod(output_file, 0o600)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
