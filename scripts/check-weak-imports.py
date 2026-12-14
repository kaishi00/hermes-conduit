#!/usr/bin/env python3
"""Keep Foundation's back-deployed Date comparisons out of shipped builds,
and the frameworks some supported OS lacks weak-linked.

The iOS and watchOS 27.2 SDKs mark Foundation's `Date.<=` and `Date.>=`
`@backDeployed(before: 27.2)`, so a build made with them weak-imports both and
calls Foundation's copy on 27.2 and later. Foundation in the early 27.2 betas
doesn't export them, and TestFlight builds 250 to 252 jumped to a null pointer
at launch there (2026-11-05). Shared/DateOrder/DateOrder.swift declares both in
each target, so a comparison of two Dates never reaches Foundation's.

Two checks:

  targets   (Linux) every application and app extension in project.yml
            compiles Shared/DateOrder, through `Shared` or the folder itself,
            and no `excludes:` of that source leaves it out.
  binaries  (macOS) no Mach-O under a products folder (the app, its .debug.dylib
            in a Debug build, every .appex and framework; not test bundles or
            UI test runners) weak-imports a symbol in BANNED. Reads
            `nm -m`: an undefined weak external whose name starts with a
            banned symbol (its thunks included) fails; a
            Debug build's own thunks for them (`...FZTwb`, defined in
            __TEXT) are the app's code, not imports, and pass.
            Also reads `otool -l`: a Mach-O that loads a framework in
            WEAK_FRAMEWORKS must load it weak (LC_LOAD_WEAK_DYLIB), or dyld
            stops the app at launch where the framework is missing.
            And every iPhone or iPad Mach-O must launch on a Mac (Apple
            silicon runs it as "Designed for iPad"): each symbol it imports
            strongly from a system library must be one the macOS SDK's
            library exports on Apple silicon (its arm64 or arm64e maccatalyst
            or macos targets: a zippered library is one binary, whatever its
            tbd lists for each; System/iOSSupport first, re-exports
            followed, and a library with no tbd of its own known by the
            `$ld$previous$` names of the one its symbols moved to), and a
            system library macOS lacks must load weak.
            Otherwise dyld stops it at launch with "Symbol not found" (builds
            297-300: ContactsUI's contactAccessPicker, strong once iOS 18
            became the floor). Reads the newest macOS SDK only, so it can't
            see a symbol an older macOS lacks.

Usage: check-weak-imports.py targets [--repo-root DIR]
       check-weak-imports.py binaries --products DIR [--mac-sdk DIR]
"""

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys

DATE_ORDER = "Shared/DateOrder"
DATE_ORDER_FILE = DATE_ORDER + "/DateOrder.swift"
SHIPPED_TYPES = {"application", "app-extension"}

# Back-deployed API that an OS in the field may lack although it passes the
# availability check (an early beta of the version it was back-deployed to).
BANNED = {
    "_$s10Foundation4DateV2leoiySbAC_ACtFZ": "Date.<=, back-deployed before iOS/watchOS 27.2",
    "_$s10Foundation4DateV2geoiySbAC_ACtFZ": "Date.>=, back-deployed before iOS/watchOS 27.2",
}

# Frameworks a supported OS lacks, so a strong link stops Conduit at launch
# there; project.yml weak-links each (`sdk: ... weak: true`).
WEAK_FRAMEWORKS = {
    "ActivityKit": "macOS 14 has none for iPhone and iPad apps (issue 1877)",
    "ImagePlayground": "iOS 18.0 has none (it came with 18.1)",
    "ContactsUI": "macOS's lacks contactAccessPicker, strong since the iOS 18 floor, "
                  "and builds 297-300 didn't launch on a Mac",
}

MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",  # 32-bit
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",  # 64-bit
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",  # universal
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",  # universal, 64-bit offsets
}


def shipped_targets(project_yml):
    """{target name: [(source path, [its excludes])]} for every application and
    app extension. Reads project.yml's shape (two-space indents), not YAML."""
    targets = {}
    in_targets = False
    name = None
    kinds = {}
    in_excludes = False
    for line in project_yml.splitlines():
        # A comment after a key (`excludes:  # why`) is no part of it.
        line = re.sub(r"(^|\s+)#.*$", "", line).rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            in_targets = line == "targets:"
            name = None
            continue
        if not in_targets:
            continue
        if indent == 2 and line.endswith(":"):
            name = line.strip()[:-1]
            targets[name] = []
            continue
        if name is None:
            continue
        match = re.match(r"^\s{4}type:\s*(\S+)", line)
        if match:
            kinds[name] = match.group(1)
            continue
        match = re.match(r"^\s{6}- path:\s*(\S+)", line)
        if match:
            targets[name].append((match.group(1).strip("\"'").rstrip("/"), []))
            in_excludes = False
            continue
        if targets[name] and re.match(r"^\s{8}excludes:$", line):
            in_excludes = True
            continue
        match = re.match(r"^\s{10}-\s*(\S+)", line)
        if in_excludes and match:
            targets[name][-1][1].append(match.group(1).strip("\"'"))
            continue
        if indent <= 8:
            in_excludes = False
    return {n: sources for n, sources in targets.items() if kinds.get(n) in SHIPPED_TYPES}


def compiles_date_order(sources):
    """Whether a target's sources reach Shared/DateOrder/DateOrder.swift and
    no excludes pattern of that source drops it."""
    for path, excludes in sources:
        if path == DATE_ORDER_FILE:
            return True
        if DATE_ORDER_FILE.startswith(path + "/"):
            rest = DATE_ORDER_FILE[len(path) + 1:]
            # A pattern drops the file, or a folder it's in (`DateOrder`).
            if not any(fnmatch.fnmatch(rest, pattern) or rest.startswith(pattern.rstrip("/") + "/")
                       for pattern in excludes):
                return True
    return False


def target_problems(project_yml):
    targets = shipped_targets(project_yml)
    if not targets:
        return ["project.yml: no application or app extension targets found; the check can't read it"]
    problems = []
    for name, sources in sorted(targets.items()):
        if not compiles_date_order(sources):
            problems.append(
                f"project.yml: target {name} doesn't compile {DATE_ORDER_FILE}: "
                f"add `- path: {DATE_ORDER}` to its sources (or drop the excludes that leave it out)")
    return problems


def weak_import_problems(binary, nm_output):
    problems = []
    for line in nm_output.splitlines():
        # Only what dyld must find in another image: an undefined symbol.
        if "weak external" not in line or "(undefined)" not in line:
            continue
        for symbol, what in BANNED.items():
            if symbol in line:
                problems.append(f"{binary}: weak-imports {symbol} ({what})")
    return problems


def strong_link_problems(binary, otool_output):
    """Problems for each WEAK_FRAMEWORKS framework `otool -l` shows loaded by
    a plain LC_LOAD_DYLIB (or a re-export or upward load) instead of
    LC_LOAD_WEAK_DYLIB."""
    problems = []
    command = None
    for line in otool_output.splitlines():
        words = line.split()
        if len(words) >= 2 and words[0] == "cmd":
            command = words[1]
        elif len(words) >= 2 and words[0] == "name" and command and command.startswith("LC_") and "DYLIB" in command:
            framework = os.path.basename(words[1])
            if framework in WEAK_FRAMEWORKS and command != "LC_LOAD_WEAK_DYLIB":
                problems.append(f"{binary}: links {framework} strongly ({command}); "
                                f"{WEAK_FRAMEWORKS[framework]}, so it must be weak")
    return problems


# --- Launching on a Mac -------------------------------------------------------

# LC_BUILD_VERSION platforms that run on a Mac as "Designed for iPad": iOS and
# its simulator (the smoke build). watchOS binaries never do.
IOS_PLATFORMS = {"2", "7", "IOS", "IOSSIMULATOR"}

UNDEFINED = re.compile(r"\(undefined\)(?: \[[^\]]*\])* (weak )?external (\S+) \(from ([^)]+)\)")
LIST_ITEM = re.compile(r"'(?:[^']|'')*'|\"(?:[^\"\\]|\\.)*\"|[^,\s\[\]]+")

# tbd v4 keys whose names a library exports, and the symbol each name stands for.
TBD_V4_KINDS = {
    "symbols": "{}", "weak-symbols": "{}", "thread-local-symbols": "{}",
    "objc-classes": None, "objc-eh-types": "_OBJC_EHTYPE_$_{}", "objc-ivars": "_OBJC_IVAR_$_{}",
}
TBD_V5_KINDS = {
    "global": "{}", "weak": "{}", "thread_local": "{}",
    "objc_class": None, "objc_eh_type": "_OBJC_EHTYPE_$_{}", "objc_ivar": "_OBJC_IVAR_$_{}",
}


def _names(kind_format, name):
    if kind_format is None:  # an Objective-C class exports both
        return ["_OBJC_CLASS_$_" + name, "_OBJC_METACLASS_$_" + name]
    return [kind_format.format(name)]


def _unquote(item):
    if item.startswith("'"):
        return item[1:-1].replace("''", "'")
    if item.startswith('"'):
        return json.loads(item)
    return item


def _scalar(value):
    value = value.strip()
    return _unquote(value) if value[:1] in ("'", '"') else value


def _yaml_entries(document):
    """(indent, starts an item, key, value) for each `key: value` line of a tbd
    v4 document, a flow list `[ ... ]` joined across the lines it wraps (a
    framework's symbols run to tens of thousands of lines, so its depth is
    counted line by line, never over the whole list again)."""
    pending = None
    depth = 0
    for raw in document.splitlines():
        if pending is not None:
            pending[3].append(raw.strip())
            depth += raw.count("[") - raw.count("]")
            if depth <= 0:
                yield (pending[0], pending[1], pending[2], " ".join(pending[3]))
                pending = None
            continue
        match = re.match(r"^(\s*)(- )?([A-Za-z][\w-]*):\s*(.*)$", raw)
        if not match:
            continue
        indent = len(match.group(1)) + (2 if match.group(2) else 0)
        value = match.group(4).strip()
        depth = value.count("[") - value.count("]")
        if value.startswith("[") and depth > 0:
            pending = [indent, bool(match.group(2)), match.group(3), [value]]
            continue
        yield (indent, bool(match.group(2)), match.group(3), value)


def _flow_list(value):
    return [_unquote(item) for item in LIST_ITEM.findall(value.strip().strip("[]"))]


def _targets_allowed(targets):
    """Whether names listed for `targets` are in the library an iPhone or iPad
    app loads on an Apple silicon Mac: an arm64 or arm64e maccatalyst target,
    or a macos one, since a zippered library is one binary for both and dyld
    finds what either lists (only linking honors the split)."""
    return any(t.split("-", 1)[0] in ("arm64", "arm64e") and t.endswith(("-maccatalyst", "-macos"))
               for t in targets)


def parse_tbd_v4(text):
    """{install name: (exported symbols, re-exported install names)} for each
    document of a tbd v4 file."""
    libraries = {}
    for document in re.split(r"^---.*$", text, flags=re.M):
        install_name = None
        section = None
        item_targets = None
        symbols = set()
        reexports = []
        for indent, item, key, value in _yaml_entries(document):
            if indent == 0:
                section = key
                item_targets = None
                if key == "install-name":
                    install_name = _scalar(value)
                continue
            if section not in ("exports", "reexports", "reexported-libraries"):
                continue
            if key == "targets":
                item_targets = _flow_list(value)
                continue
            if item_targets is None or not _targets_allowed(item_targets):
                continue
            if section == "reexported-libraries":
                if key == "libraries":
                    reexports += _flow_list(value)
            elif key in TBD_V4_KINDS:
                for name in _flow_list(value):
                    symbols.update(_names(TBD_V4_KINDS[key], name))
        if install_name:
            libraries[install_name] = (symbols, reexports)
    return libraries


def parse_tbd_v5(text):
    """The same for a tbd v5 (JSON) file."""
    data = json.loads(text)
    libraries = {}
    for library in [data.get("main_library", {})] + data.get("libraries", []):
        names = [n.get("name") for n in library.get("install_names", []) if n.get("name")]
        if not names:
            continue
        library_targets = [t.get("target", "") for t in library.get("target_info", [])]
        symbols = set()
        reexports = []

        def allowed(entry):
            return _targets_allowed(entry.get("targets", library_targets))

        for section in ("exported_symbols", "reexported_symbols"):
            for entry in library.get(section, []):
                if not allowed(entry):
                    continue
                for part in ("data", "text"):
                    for kind, names_ in entry.get(part, {}).items():
                        if kind in TBD_V5_KINDS:
                            for name in names_:
                                symbols.update(_names(TBD_V5_KINDS[kind], name))
        for entry in library.get("reexported_libraries", []):
            if allowed(entry):
                reexports += entry.get("names", [])
        for name in names:
            libraries[name] = (symbols, reexports)
    return libraries


def parse_tbd(text):
    return parse_tbd_v5(text) if text.lstrip().startswith("{") else parse_tbd_v4(text)


# `$ld$previous$<install name>$<compat>$<platform>$<from>$<to>$<symbol>$`: a
# symbol that moved into this library and, for a binary built for an older
# OS, still lives in the library it names (libswiftWebKit's moved into
# WebKit, and the SDK has no tbd of its own for it). Platforms 1 (macOS) and
# 6 (Mac Catalyst) are a Mac's.
PREVIOUS = "$ld$previous$"
MAC_PLATFORMS = {"1", "6"}


def moved_symbols(symbols):
    """{install name: symbols} from a library's `$ld$previous$` names."""
    moved = {}
    for name in symbols:
        if not name.startswith(PREVIOUS):
            continue
        parts = name[len(PREVIOUS):].split("$", 5)
        if len(parts) < 6 or parts[2] not in MAC_PLATFORMS:
            continue
        symbol = parts[5][:-1] if parts[5].endswith("$") else parts[5]
        if symbol:
            moved.setdefault(parts[0], set()).add(symbol)
    return moved


class MacLibraries:
    """What macOS's system libraries export to iPhone and iPad apps, read from
    the macOS SDK's .tbd files the way dyld finds the libraries: an iOS
    library's System/iOSSupport copy first, then the zippered one."""

    def __init__(self, sdk, read=None):
        self.sdk = sdk
        self.read = read or self._read_file
        self.parsed = {}      # install name -> (symbols, reexports)
        self.moved = {}       # install name -> symbols other libraries say moved from it
        self.exports = {}     # install name -> every symbol, re-exports followed
        self.reached = {}     # install name -> the libraries its closure read

    @staticmethod
    def _read_file(path):
        try:
            with open(path, encoding="utf-8") as handle:
                return handle.read()
        except OSError:
            return None

    def _candidates(self, install_name):
        stem = install_name
        if stem.endswith(".dylib"):
            stem = stem[: -len(".dylib")]
        tbd = stem + ".tbd"
        if install_name.startswith("/System/iOSSupport/"):
            return [self.sdk + tbd]
        return [self.sdk + "/System/iOSSupport" + tbd, self.sdk + tbd]

    def _load(self, install_name):
        """Read the library's own tbd once (registering every document in it
        and the `$ld$previous$` names it lists) and return it, or None when
        the SDK has no tbd for it."""
        if install_name in self.parsed:
            return self.parsed[install_name]
        self.parsed[install_name] = None
        for path in self._candidates(install_name):
            text = self.read(path)
            if text is None:
                continue
            documents = parse_tbd(text)
            for name, library in documents.items():
                if self.parsed.get(name) is None and name != install_name:
                    if name in self.parsed:
                        self._forget(name)  # it was cached as absent
                    self.parsed[name] = library
                for moved_from, symbols in moved_symbols(library[0]).items():
                    known = self.moved.setdefault(moved_from, set())
                    if not symbols <= known:
                        known |= symbols
                        self.exports.clear()  # a closure read before may now be short
            # A macOS framework's tbd names its Versions/A binary; the iOS
            # name is the same library.
            main = next(iter(documents.values()), None)
            if main is not None:
                self.parsed[install_name] = main
                return main
        # No tbd of its own: a library whose symbols moved into another one,
        # as Swift overlays moved into their frameworks (libswiftWebKit into
        # WebKit), is known by the `$ld$previous$` names that one lists.
        base = os.path.basename(install_name).split(".")[0]
        if base.startswith("libswift") and len(base) > len("libswift"):
            framework = base[len("libswift"):]
            self._load(f"/System/Library/Frameworks/{framework}.framework/{framework}")
        return None

    def _forget(self, name):
        """Drop the closures that read ``name`` while it was cached as
        absent; the rest still hold."""
        for key in [key for key, reached in self.reached.items() if name in reached]:
            self.exports.pop(key, None)
            del self.reached[key]

    def _library(self, install_name):
        """(symbols, re-exports) for the library: its tbd, or else the
        symbols other libraries read so far say moved from it; None if
        neither. Not cached, so names read later count."""
        library = self._load(install_name)
        if library is not None:
            return library
        found = set()
        for name in (install_name, "/System/iOSSupport" + install_name):
            found |= self.moved.get(name, set())
        return (found, []) if found else None

    def symbols(self, install_name):
        """Every symbol the library exports, or None where macOS lacks it.
        Every library the re-exports reach is read before any closure is
        made, so neither the order of re-exports nor a cycle among them
        leaves a library's moved names or another's symbols out."""
        if install_name in self.exports:
            return self.exports[install_name]
        # Walked again until nothing new is reached: a tbd read late in one
        # walk can register a library popped earlier, whose re-exports then
        # need following.
        reached = None
        while True:
            walked = []
            pending = [install_name]
            while pending:
                name = pending.pop()
                if name in walked:
                    continue
                walked.append(name)
                library = self._load(name)
                if library is not None:
                    pending += library[1]
            if walked == reached:
                break
            reached = walked
        self.reached[install_name] = set(reached)
        if self._library(install_name) is None:
            self.exports[install_name] = None
            return None
        found = set()
        for name in reached:
            library = self._library(name)
            if library is not None:
                found |= library[0]
        self.exports[install_name] = found
        return found


def loaded_libraries(otool_output):
    """[(load command, install name)] and the LC_BUILD_VERSION platform from
    `otool -l`."""
    loads = []
    platform = None
    command = None
    for line in otool_output.splitlines():
        words = line.split()
        if len(words) >= 2 and words[0] == "cmd":
            command = words[1]
        elif len(words) >= 2 and words[0] == "name" and command and "DYLIB" in command and command != "LC_ID_DYLIB":
            loads.append((command, words[1]))
        elif len(words) >= 2 and words[0] == "platform" and command == "LC_BUILD_VERSION":
            platform = words[1]
    return loads, platform


def short_name(install_name):
    """How `nm -m` names a library in `(from ...)`: UIKit, libSystem."""
    return os.path.basename(install_name).split(".")[0]


def mac_launch_problems(binary, nm_output, otool_output, mac, limit=25):
    """Problems for each strong import a Mac can't satisfy, in an iPhone or
    iPad Mach-O."""
    loads, platform = loaded_libraries(otool_output)
    if platform is not None and platform not in IOS_PLATFORMS:
        return []
    system = {}
    problems = []
    loads = [(command, name) for command, name in loads if name.startswith("/")]  # not @rpath
    for _, install_name in loads:
        # Every load is read first: a later one can list the names a library
        # with no tbd of its own exports (`$ld$previous$`).
        system[short_name(install_name)] = install_name
        mac.symbols(install_name)
    for command, install_name in loads:
        if mac.symbols(install_name) is None and command != "LC_LOAD_WEAK_DYLIB":
            problems.append(f"{binary}: links {install_name} strongly ({command}), and macOS has "
                            f"none for iPhone and iPad apps, so it must be weak (weak: true in project.yml)")
    missing = {}
    for line in nm_output.splitlines():
        match = UNDEFINED.search(line)
        if not match or match.group(1):
            continue
        symbol, library = match.group(2), match.group(3)
        install_name = system.get(library)
        if install_name is None:
            continue
        exported = mac.symbols(install_name)
        if exported is not None and symbol not in exported:
            missing.setdefault(library, set()).add(symbol)
    for library, symbols in sorted(missing.items()):
        listed = sorted(symbols)
        shown = ", ".join(listed[:limit]) + (f" and {len(listed) - limit} more" if len(listed) > limit else "")
        problems.append(f"{binary}: imports {len(listed)} symbol(s) from {library} strongly that macOS's "
                        f"{library} doesn't export to iPhone and iPad apps, so it won't launch on a Mac: "
                        f"{shown}. Weak-link {library} (weak: true in project.yml, and WEAK_FRAMEWORKS)")
    return problems


def is_macho(path):
    try:
        with open(path, "rb") as handle:
            return handle.read(4) in MACHO_MAGICS
    except OSError:
        return False


def binaries_under(products):
    for root, dirs, files in os.walk(products):
        # Test bundles and UI test runners don't ship (a test bundle that
        # imports the app's internals uses Foundation's comparisons).
        dirs[:] = [d for d in dirs if not d.endswith(".xctest") and not d.endswith("-Runner.app")]
        for file in files:
            path = os.path.join(root, file)
            if not os.path.islink(path) and is_macho(path):
                yield path


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="mode", required=True)
    targets = sub.add_parser("targets")
    targets.add_argument("--repo-root", default=".")
    binaries = sub.add_parser("binaries")
    binaries.add_argument("--products", required=True)
    binaries.add_argument("--mac-sdk", help="the macOS SDK to read (default: xcrun's)")
    args = parser.parse_args()

    if args.mode == "targets":
        with open(os.path.join(args.repo_root, "project.yml"), encoding="utf-8") as handle:
            problems = target_problems(handle.read())
        checked = "shipped targets"
    else:
        problems = []
        count = 0
        sdk = args.mac_sdk
        if not sdk:
            found = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], capture_output=True, text=True)
            sdk = found.stdout.strip() if found.returncode == 0 else ""
        mac = MacLibraries(sdk) if sdk and os.path.isdir(sdk) else None
        if mac is None:
            problems.append(f"no macOS SDK ({sdk or 'xcrun found none'}), so launching on a Mac wasn't checked")
        for path in binaries_under(args.products):
            count += 1
            nm = subprocess.run(["xcrun", "nm", "-m", path], capture_output=True, text=True)
            if nm.returncode != 0:
                # A binary nm can't read is one the check didn't look at.
                problems.append(f"{os.path.relpath(path, args.products)}: nm failed "
                                f"(exit {nm.returncode}): {nm.stderr.strip()}")
                continue
            problems += weak_import_problems(os.path.relpath(path, args.products), nm.stdout)
            otool = subprocess.run(["xcrun", "otool", "-l", path], capture_output=True, text=True)
            if otool.returncode != 0:
                problems.append(f"{os.path.relpath(path, args.products)}: otool failed "
                                f"(exit {otool.returncode}): {otool.stderr.strip()}")
                continue
            problems += strong_link_problems(os.path.relpath(path, args.products), otool.stdout)
            if mac is not None:
                problems += mac_launch_problems(os.path.relpath(path, args.products), nm.stdout, otool.stdout, mac)
        if count == 0:
            print(f"::error::no Mach-O files under {args.products}")
            return 1
        checked = f"{count} Mach-O files"

    for problem in problems:
        print(f"::error::{problem}")
    if problems:
        print("Foundation's back-deployed Date comparisons crash on early 27.2 betas "
              "(see Shared/DateOrder/DateOrder.swift), and a strongly linked framework "
              "or symbol an OS lacks stops Conduit at launch there, a Mac included "
              "(project.yml weak: true).")
        return 1
    print(f"check-weak-imports: {checked} OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
