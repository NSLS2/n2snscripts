#!/usr/bin/env python3
"""Read one profile from the user's settings file for --profile (see
bwrap_sandbox_lib.sh, load_profile).  Standard library only; runs on
Python 3.6 (RHEL 8 platform-python) and later.

    bwrap_profile.py FILE NAME

The file is the one n2snassistant reads, ~/.config/n2snassistant.json:

    {"profiles": {"myprofile1": {"dir": "~/myproject1"},
                  "myprofile2": {"dir": "~/myproject2",
                                 "ro": ["~/myreadonlydir"],
                                 "rw": ["~/mywritabledir"]}}}

Every key of a profile is optional; "dir" must be absolute or start with ~.  A file in the older form
({"dirs": [...]} or {"cwd": "..."}) gives one profile per directory, named
after its last part.  Prints NUL-terminated fields: "dir" and the directory
(empty when the profile has none, `~` expanded), then "ro" or "rw" and a path
(as written; the launcher expands and checks it) for each extra path, and
"ok" last.  On an error it prints why on standard error and exits 1 without
the "ok"."""

import json
import os
import sys


def profiles(data):
    if not isinstance(data, dict):
        raise ValueError("not a JSON object")
    if "profiles" in data:
        found = data["profiles"]
        if not isinstance(found, dict):
            raise ValueError("'profiles' must be an object")
        return found
    dirs = data.get("dirs", [data["cwd"]] if "cwd" in data else [])
    if not isinstance(dirs, list):
        raise ValueError("'dirs' must be a list of paths")
    return {os.path.basename(d.rstrip("/")) or d: {"dir": d} for d in dirs if isinstance(d, str) and d}


def is_path(value):
    # A NUL would end the field early and could turn the rest into a field of
    # its own ("rw", a path): the output is NUL-separated.
    return isinstance(value, str) and value != "" and "\0" not in value


def fields(profile):
    if not isinstance(profile, dict):
        raise ValueError("the profile must be an object")
    directory = profile.get("dir", "")
    if directory != "" and not is_path(directory):
        raise ValueError("'dir' must be a path")
    directory = os.path.expanduser(directory)
    # A relative dir would be looked up in $CDPATH by the launcher's cd.
    if directory and not os.path.isabs(directory):
        raise ValueError("'dir' must be an absolute path or start with ~")
    out = ["dir", directory]
    for mode in ("ro", "rw"):
        paths = profile.get(mode, [])
        if not isinstance(paths, list) or not all(is_path(p) for p in paths):
            raise ValueError("'%s' must be a list of paths" % mode)
        for path in paths:
            out += [mode, path]
    return out + ["ok"]


def main(argv):
    file, name = argv
    try:
        with open(file, encoding="utf-8") as f:
            found = profiles(json.load(f))
        if name not in found:
            names = ", ".join(sorted(found)) or "none"
            raise ValueError("no profile '%s' (profiles: %s)" % (name, names))
        out = fields(found[name])
    except OSError as e:
        reason = e.strerror or str(e)
    except ValueError as e:
        reason = str(e)
    else:
        sys.stdout.write("".join(field + "\0" for field in out))
        return 0
    sys.stderr.write("Error: --profile %s: %s: %s.\n" % (name, file, reason))
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
