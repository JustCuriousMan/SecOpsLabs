#!/usr/bin/env python3
"""Targeted edits to the packaged /etc/suricata/suricata.yaml.

Edits specific lines by their known position in the shipped configuration instead of
parsing the whole file as YAML, so every comment and the rest of the vendor defaults
survive untouched. Re-running with the same arguments is a no-op: each edit first
checks whether the file already has the wanted value.
"""
import argparse
import re
import sys


def set_first_match(lines, pattern, replacement, description):
    """Replaces the first line matching pattern, if it does not already hold the
    wanted value."""
    compiled = re.compile(pattern)
    for index, line in enumerate(lines):
        match = compiled.match(line)
        if not match:
            continue
        new_line = replacement(match)
        if new_line == line:
            print("%s: already set" % description)
        else:
            lines[index] = new_line
            print("%s: updated" % description)
        return True
    print("%s: pattern not found, left unchanged" % description, file=sys.stderr)
    return False


def set_interface(lines, interface):
    """The first `- interface:` entry under af-packet is the real capture device; the
    later `- interface: default` entries are vendor fallbacks for unlisted interfaces
    and must stay untouched."""
    pattern = r"^(\s*- interface: )(?!default$)\S+\s*$"
    return set_first_match(
        lines, pattern, lambda m: "%s%s\n" % (m.group(1), interface), "af-packet interface"
    )


def set_home_net(lines, home_net):
    pattern = r'^(\s*HOME_NET: )".*"\s*$'
    value = '"[%s]"' % home_net
    return set_first_match(
        lines, pattern, lambda m: "%s%s\n" % (m.group(1), value), "HOME_NET"
    )


def set_default_rule_path(lines, path):
    pattern = r"^(default-rule-path: ).*$"
    return set_first_match(
        lines, pattern, lambda m: "%s%s\n" % (m.group(1), path), "default-rule-path"
    )


def enable_eve_log(lines):
    """Finds the first `- eve-log:` block and forces its `enabled:` line to yes,
    regardless of the packaged default."""
    for index, line in enumerate(lines):
        if re.match(r"^\s*- eve-log:\s*$", line):
            for offset in range(index + 1, min(index + 5, len(lines))):
                candidate = lines[offset]
                match = re.match(r"^(\s*enabled: )\S+\s*$", candidate)
                if match:
                    new_line = "%syes\n" % match.group(1)
                    if candidate == new_line:
                        print("eve-log enabled: already set")
                    else:
                        lines[offset] = new_line
                        print("eve-log enabled: updated")
                    return True
            break
    print("eve-log block not found, left unchanged", file=sys.stderr)
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("config_path")
    parser.add_argument("--interface", required=True)
    parser.add_argument("--home-net", required=True)
    parser.add_argument("--default-rule-path", default="/var/lib/suricata/rules")
    args = parser.parse_args()

    with open(args.config_path, encoding="utf-8") as handle:
        lines = handle.readlines()

    ok = True
    ok &= set_interface(lines, args.interface)
    ok &= set_home_net(lines, args.home_net)
    ok &= set_default_rule_path(lines, args.default_rule_path)
    ok &= enable_eve_log(lines)

    with open(args.config_path, "w", encoding="utf-8") as handle:
        handle.writelines(lines)

    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
