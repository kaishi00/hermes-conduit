"""Regression coverage for scripts/check-weak-imports.py (back-deployed Date guard)."""

import os
import textwrap
import unittest

from _util import load_module

check_weak_imports = load_module("check_weak_imports", "check-weak-imports.py")

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


class TargetTests(unittest.TestCase):
    def test_every_shipped_target_in_the_project_compiles_date_order(self):
        with open(os.path.join(REPO_ROOT, "project.yml"), encoding="utf-8") as handle:
            project = handle.read()
        self.assertEqual(check_weak_imports.target_problems(project), [])
        names = set(check_weak_imports.shipped_targets(project))
        self.assertEqual(names, {
            "Conduit", "ConduitNotificationService", "ConduitLocationPush", "ConduitWidgets",
            "ConduitShareExtension", "ConduitWatch", "ConduitWatchWidgets",
        })
        self.assertNotIn("ConduitTests", names)

    def test_no_targets_found_fails(self):
        self.assertEqual(len(check_weak_imports.target_problems("name: X\n")), 1)

    def test_targets_key_with_a_comment_is_read(self):
        project = "targets: # the products\n  App:\n    type: application\n    sources:\n      - path: App\n"
        problems = check_weak_imports.target_problems(project)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("target App", problems[0])

    def test_a_target_without_it_is_reported(self):
        project = textwrap.dedent("""
        targets:
          App:
            type: application
            sources:
              - path: App
              - path: Shared
          Ext:
            type: app-extension
            sources:
              - path: Ext
              - path: Shared/Widgets
          Fixed:
            type: app-extension
            sources:
              - path: Fixed
              - path: Shared/DateOrder
          Excluded:
            type: app-extension
            sources:
              - path: Excluded
              - path: Shared
                excludes:
                  - "Widgets/**"
                  - "DateOrder/**"
          Commented:  # a note on the target
            type: app-extension
            sources:
              - path: Commented
              - path: Shared
                excludes:  # why these go
                  - "Widgets/**"
                  - DateOrder
          KeptExcludes:
            type: app-extension
            sources:
              - path: KeptExcludes
              - path: Shared
                excludes:
                  - "Widgets/**"
          Tests:
            type: bundle.unit-test
            sources:
              - path: Tests
        """)
        problems = check_weak_imports.target_problems(project)
        self.assertEqual([p.split("target ")[1].split(" ")[0] for p in problems],
                         ["Commented", "Excluded", "Ext"], problems)


class BinaryTests(unittest.TestCase):
    def test_a_weak_import_is_reported(self):
        out = ("                 (undefined) weak external _$s10Foundation4DateV2leoiySbAC_ACtFZ"
               " (from Foundation)\n")
        problems = check_weak_imports.weak_import_problems("Conduit.app/Conduit", out)
        self.assertEqual(len(problems), 1)
        self.assertIn("Date.<=", problems[0])

    def test_local_thunks_and_other_imports_pass(self):
        out = textwrap.dedent("""\
            0000000100001000 (__TEXT,__text) weak external _$s10Foundation4DateV2leoiySbAC_ACtFZTwb
                             (undefined) external _$s10Foundation4DateV2ltoiySbAC_ACtFZ (from Foundation)
                             (undefined) weak external _$s7SwiftUI4ViewPAAE14navigationZoomQrvg (from SwiftUI)
            """)
        self.assertEqual(check_weak_imports.weak_import_problems("x", out), [])

    def test_an_undefined_thunk_of_a_banned_symbol_is_reported(self):
        out = ("                 (undefined) weak external _$s10Foundation4DateV2geoiySbAC_ACtFZTwb"
               " (from Foundation)\n")
        self.assertEqual(len(check_weak_imports.weak_import_problems("x", out)), 1)

    def test_a_strong_activitykit_link_is_reported(self):
        out = textwrap.dedent("""\
            Load command 12
                      cmd LC_LOAD_DYLIB
                  cmdsize 88
                     name /System/Library/Frameworks/ActivityKit.framework/ActivityKit (offset 24)
            """)
        problems = check_weak_imports.strong_link_problems("Conduit.app/Conduit.debug.dylib", out)
        self.assertEqual(len(problems), 1)
        self.assertIn("ActivityKit strongly", problems[0])
        self.assertIn("1877", problems[0])

    def test_a_strong_imageplayground_link_is_reported(self):
        out = textwrap.dedent("""\
            Load command 12
                      cmd LC_LOAD_DYLIB
                  cmdsize 96
                     name /System/Library/Frameworks/ImagePlayground.framework/ImagePlayground (offset 24)
            """)
        problems = check_weak_imports.strong_link_problems("x", out)
        self.assertEqual(len(problems), 1)
        self.assertIn("ImagePlayground strongly", problems[0])

    def test_weak_links_and_other_frameworks_pass(self):
        out = textwrap.dedent("""\
            Load command 12
                      cmd LC_LOAD_WEAK_DYLIB
                  cmdsize 88
                     name /System/Library/Frameworks/ActivityKit.framework/ActivityKit (offset 24)
            Load command 13
                      cmd LC_LOAD_WEAK_DYLIB
                  cmdsize 96
                     name /System/Library/Frameworks/ImagePlayground.framework/ImagePlayground (offset 24)
            Load command 14
                      cmd LC_LOAD_DYLIB
                  cmdsize 80
                     name /System/Library/Frameworks/SwiftUI.framework/SwiftUI (offset 24)
            Load command 15
                      cmd LC_RPATH
                  cmdsize 32
                     path @executable_path/Frameworks (offset 12)
            """)
        self.assertEqual(check_weak_imports.strong_link_problems("x", out), [])

    def test_test_bundles_and_runners_are_skipped(self):
        import tempfile
        with tempfile.TemporaryDirectory() as products:
            for rel in ("Conduit.app/Conduit", "Conduit.app/Conduit.debug.dylib",
                        "Conduit.app/PlugIns/ConduitWidgets.appex/ConduitWidgets",
                        "Conduit.app/Frameworks/Fat64.framework/Fat64",
                        "Conduit.app/PlugIns/ConduitTests.xctest/ConduitTests",
                        "ConduitUITests-Runner.app/ConduitUITests-Runner",
                        "Conduit.app/Info.plist"):
                path = os.path.join(products, rel)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "wb") as handle:
                    magic = b"\xca\xfe\xba\xbf" if "Fat64" in rel else b"\xcf\xfa\xed\xfe"
                    handle.write(b"<?xml" if rel.endswith(".plist") else magic + b"....")
            found = sorted(os.path.relpath(p, products)
                           for p in check_weak_imports.binaries_under(products))
        self.assertEqual(found, ["Conduit.app/Conduit", "Conduit.app/Conduit.debug.dylib",
                                 "Conduit.app/Frameworks/Fat64.framework/Fat64",
                                 "Conduit.app/PlugIns/ConduitWidgets.appex/ConduitWidgets"])


CONTACTSUI_TBD = """--- !tapi-tbd
tbd-version:     4
targets:         [ x86_64-macos, x86_64-maccatalyst, arm64-macos, arm64-maccatalyst,
                   arm64e-macos, arm64e-maccatalyst ]
install-name:    '/System/Library/Frameworks/ContactsUI.framework/Versions/A/ContactsUI'
current-version: 1
reexported-libraries:
  - targets:         [ arm64-maccatalyst, x86_64-maccatalyst, arm64e-maccatalyst ]
    libraries:       [ '/System/Library/PrivateFrameworks/ContactsUICore.framework/Versions/A/ContactsUICore' ]
exports:
  - targets:         [ x86_64-macos, arm64-macos, arm64e-macos ]
    symbols:         [ _MacOnly ]
    objc-classes:    [ CNContactPicker ]
  - targets:         [ x86_64-maccatalyst, x86_64-macos ]
    symbols:         [ _IntelOnly ]
  - targets:         [ x86_64-maccatalyst, arm64-maccatalyst, arm64e-maccatalyst ]
    symbols:         [ '_$s10ContactsUI18ContactAccessButtonVMn', _CNContactPickerVersion,
                       _Wrapped ]
    objc-classes:    [ CNContactPickerViewController ]
...
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-maccatalyst ]
install-name:    '/System/Library/PrivateFrameworks/ContactsUICore.framework/Versions/A/ContactsUICore'
exports:
  - targets:         [ arm64-maccatalyst ]
    symbols:         [ _FromCore ]
...
"""

SWIFTUI_TBD_V5 = """{
  "tapi_tbd_version": 5,
  "main_library": {
    "target_info": [{"target": "arm64-macos"}, {"target": "arm64-maccatalyst"}],
    "install_names": [{"name": "/System/Library/Frameworks/SwiftUI.framework/Versions/A/SwiftUI"}],
    "reexported_libraries": [{"names": ["/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore"]}],
    "exported_symbols": [
      {"targets": ["arm64-maccatalyst"], "data": {"global": ["_$s7SwiftUI4ViewMp"], "objc_class": ["SwiftUIHost"]}},
      {"targets": ["arm64-macos"], "data": {"global": ["_$s7SwiftUI8MacThingMn"]}},
      {"targets": ["x86_64-maccatalyst"], "data": {"global": ["_$s7SwiftUI10IntelThingMn"]}}
    ]
  }
}"""

SWIFTUICORE_TBD_V5 = """{
  "tapi_tbd_version": 5,
  "main_library": {
    "target_info": [{"target": "arm64-macos"}, {"target": "arm64-maccatalyst"}],
    "install_names": [{"name": "/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore"}],
    "exported_symbols": [{"data": {"global": ["_$s7SwiftUI4TextVMn"]}}]
  }
}"""

WEBKIT_TBD = """--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-macos, arm64-maccatalyst ]
install-name:    '/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit'
exports:
  - targets:         [ arm64-maccatalyst ]
    symbols:         [ '$ld$previous$/System/iOSSupport/usr/lib/swift/libswiftWebKit.dylib$$6$14.0$18.4$_$s6WebKit9evaluateyyF$',
                       '$ld$previous$/System/iOSSupport/usr/lib/swift/libswiftWebKit.dylib$$2$14.0$18.4$_$s6WebKit7iOSOnlyyyF$',
                       '_$s6WebKit9evaluateyyF' ]
...
"""

SDK = "/SDK"
SDK_FILES = {
    SDK + "/System/Library/Frameworks/WebKit.framework/WebKit.tbd": WEBKIT_TBD,
    SDK + "/System/Library/Frameworks/ContactsUI.framework/ContactsUI.tbd": CONTACTSUI_TBD,
    SDK + "/System/Library/Frameworks/SwiftUI.framework/SwiftUI.tbd": SWIFTUI_TBD_V5,
    SDK + "/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore.tbd": SWIFTUICORE_TBD_V5,
    SDK + "/System/iOSSupport/System/Library/Frameworks/UIKit.framework/UIKit.tbd": (
        "--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-maccatalyst ]\n"
        "install-name: '/System/iOSSupport/System/Library/Frameworks/UIKit.framework/Versions/A/UIKit'\n"
        "exports:\n  - targets: [ arm64-maccatalyst ]\n    symbols: [ _UIApplicationMain ]\n...\n"),
    SDK + "/usr/lib/libSystem.B.tbd": (
        "--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos ]\n"
        "install-name: '/usr/lib/libSystem.B.dylib'\n"
        "exports:\n  - targets: [ arm64-macos ]\n    symbols: [ _malloc ]\n...\n"),
}


def otool_loads(*loads, platform="7"):
    out = ["Load command 0", "      cmd LC_BUILD_VERSION", "  cmdsize 32", f" platform {platform}"]
    for index, (command, name) in enumerate(loads, 1):
        out += [f"Load command {index}", f"      cmd {command}", "  cmdsize 88",
                f"     name {name} (offset 24)"]
    return "\n".join(out) + "\n"


def nm_line(symbol, library, weak=False):
    return f"                 (undefined) {'weak ' if weak else ''}external {symbol} (from {library})"


LOADS = (
    ("LC_LOAD_DYLIB", "/System/Library/Frameworks/ContactsUI.framework/ContactsUI"),
    ("LC_LOAD_DYLIB", "/System/Library/Frameworks/SwiftUI.framework/SwiftUI"),
    ("LC_LOAD_DYLIB", "/System/Library/Frameworks/UIKit.framework/UIKit"),
    ("LC_LOAD_DYLIB", "/usr/lib/libSystem.B.dylib"),
    ("LC_LOAD_DYLIB", "@rpath/WebRTC.framework/WebRTC"),
)


class MacLaunchTests(unittest.TestCase):
    def mac(self):
        return check_weak_imports.MacLibraries(SDK, read=SDK_FILES.get)

    def test_tbd_v4_reads_maccatalyst_exports_and_reexports(self):
        libraries = check_weak_imports.parse_tbd(CONTACTSUI_TBD)
        symbols, reexports = libraries["/System/Library/Frameworks/ContactsUI.framework/Versions/A/ContactsUI"]
        self.assertIn("_$s10ContactsUI18ContactAccessButtonVMn", symbols)
        self.assertIn("_Wrapped", symbols)  # the list wraps a line
        self.assertIn("_OBJC_CLASS_$_CNContactPickerViewController", symbols)
        self.assertIn("_OBJC_METACLASS_$_CNContactPickerViewController", symbols)
        self.assertIn("_MacOnly", symbols)  # zippered: one binary for both
        self.assertIn("_OBJC_CLASS_$_CNContactPicker", symbols)
        self.assertNotIn("_IntelOnly", symbols)  # not on Apple silicon
        self.assertEqual(reexports, ["/System/Library/PrivateFrameworks/ContactsUICore.framework/Versions/A/ContactsUICore"])

    def test_every_import_macos_has_passes(self):
        nm = "\n".join([
            nm_line("_$s10ContactsUI18ContactAccessButtonVMn", "ContactsUI"),
            nm_line("_FromCore", "ContactsUI"),                      # re-exported, inlined document
            nm_line("_OBJC_CLASS_$_CNContactPickerViewController", "ContactsUI"),
            nm_line("_$s7SwiftUI4ViewMp", "SwiftUI"),
            nm_line("_$s7SwiftUI4TextVMn", "SwiftUI"),               # re-exported, its own tbd
            nm_line("_OBJC_METACLASS_$_SwiftUIHost", "SwiftUI"),
            nm_line("_UIApplicationMain", "UIKit"),                  # System/iOSSupport
            nm_line("_malloc", "libSystem"),                         # macOS-only targets
            nm_line("_RTCAnything", "WebRTC"),                       # shipped in the app
            nm_line("_$s10ContactsUI0A17AccessPickerMissing", "ContactsUI", weak=True),
        ])
        self.assertEqual(check_weak_imports.mac_launch_problems("x", nm, otool_loads(*LOADS), self.mac()), [])

    def test_a_strong_import_macos_lacks_is_reported(self):
        nm = "\n".join([
            nm_line("_$s7SwiftUI4ViewP10ContactsUIE19contactAccessPicker", "ContactsUI"),
            nm_line("_$s7SwiftUI10IntelThingMn", "SwiftUI"),         # exported on Intel only
            nm_line("_$s7SwiftUI8MacThingMn", "SwiftUI"),            # macOS side of a zippered library
            nm_line("_$s7SwiftUI4ViewMp", "SwiftUI"),
        ])
        problems = check_weak_imports.mac_launch_problems(
            "Conduit.app/Conduit.debug.dylib", nm, otool_loads(*LOADS), self.mac())
        self.assertEqual(len(problems), 2, problems)
        self.assertIn("from ContactsUI strongly", problems[0])
        self.assertIn("contactAccessPicker", problems[0])
        self.assertIn("from SwiftUI strongly", problems[1])
        self.assertIn("IntelThingMn", problems[1])
        self.assertNotIn("MacThingMn", problems[1])

    def test_a_library_macos_lacks_must_load_weak(self):
        missing = "/System/Library/Frameworks/ActivityKit.framework/ActivityKit"
        strong = check_weak_imports.mac_launch_problems(
            "x", nm_line("_x", "ActivityKit"), otool_loads(("LC_LOAD_DYLIB", missing)), self.mac())
        self.assertEqual(len(strong), 1, strong)
        self.assertIn("ActivityKit strongly", strong[0])
        weak = check_weak_imports.mac_launch_problems(
            "x", nm_line("_x", "ActivityKit", weak=True), otool_loads(("LC_LOAD_WEAK_DYLIB", missing)), self.mac())
        self.assertEqual(weak, [])

    def test_a_library_known_only_by_moved_symbols_is_read(self):
        swift_webkit = "/usr/lib/swift/libswiftWebKit.dylib"
        loads = otool_loads(("LC_LOAD_DYLIB", swift_webkit))
        ok = check_weak_imports.mac_launch_problems(
            "x", nm_line("_$s6WebKit9evaluateyyF", "libswiftWebKit"), loads, self.mac())
        self.assertEqual(ok, [])
        missing = check_weak_imports.mac_launch_problems(
            "x", nm_line("_$s6WebKit7iOSOnlyyyF", "libswiftWebKit"), loads, self.mac())
        self.assertEqual(len(missing), 1, missing)  # moved on iOS (platform 2) only
        self.assertIn("iOSOnly", missing[0])

    def test_a_reexport_cycle_gives_each_library_its_whole_closure(self):
        def tbd(name, symbol, reexport):
            return ("--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-maccatalyst ]\n"
                    f"install-name: '/usr/lib/{name}.dylib'\n"
                    f"reexported-libraries:\n  - targets: [ arm64-maccatalyst ]\n    libraries: [ '/usr/lib/{reexport}.dylib' ]\n"
                    f"exports:\n  - targets: [ arm64-maccatalyst ]\n    symbols: [ {symbol} ]\n...\n")
        files = {SDK + "/usr/lib/libA.tbd": tbd("libA", "_a", "libB"),
                 SDK + "/usr/lib/libB.tbd": tbd("libB", "_b", "libA")}
        mac = check_weak_imports.MacLibraries(SDK, read=files.get)
        self.assertEqual(mac.symbols("/usr/lib/libA.dylib"), {"_a", "_b"})
        self.assertEqual(mac.symbols("/usr/lib/libB.dylib"), {"_a", "_b"})

    def test_moved_names_count_whatever_the_reexport_order(self):
        # A re-exports a library with no tbd (B, whose symbols moved into C)
        # and C, in both orders.
        def files(order):
            libraries = ", ".join(f"'/usr/lib/{n}.dylib'" for n in order)
            return {
                SDK + "/usr/lib/libA.tbd": (
                    "--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-maccatalyst ]\n"
                    "install-name: '/usr/lib/libA.dylib'\n"
                    f"reexported-libraries:\n  - targets: [ arm64-maccatalyst ]\n    libraries: [ {libraries} ]\n"
                    "exports:\n  - targets: [ arm64-maccatalyst ]\n    symbols: [ _a ]\n...\n"),
                SDK + "/usr/lib/libC.tbd": (
                    "--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-maccatalyst ]\n"
                    "install-name: '/usr/lib/libC.dylib'\n"
                    "exports:\n  - targets: [ arm64-maccatalyst ]\n"
                    "    symbols: [ '$ld$previous$/usr/lib/libB.dylib$$6$14.0$18.4$_moved$', _c ]\n...\n"),
            }
        for order in (["libB", "libC"], ["libC", "libB"]):
            mac = check_weak_imports.MacLibraries(SDK, read=files(order).get)
            self.assertIn("_moved", mac.symbols("/usr/lib/libA.dylib"), order)
            self.assertEqual(mac.symbols("/usr/lib/libB.dylib"), {"_moved"}, order)

    @staticmethod
    def _doc(name, symbols, reexports=()):
        text = ("--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-maccatalyst ]\n"
                f"install-name: '/usr/lib/{name}.dylib'\n")
        if reexports:
            libraries = ", ".join(f"'/usr/lib/{n}.dylib'" for n in reexports)
            text += f"reexported-libraries:\n  - targets: [ arm64-maccatalyst ]\n    libraries: [ {libraries} ]\n"
        return text + f"exports:\n  - targets: [ arm64-maccatalyst ]\n    symbols: [ {symbols} ]\n...\n"

    def test_moved_names_read_before_and_after_the_library_is_looked_up(self):
        # #4443: libB has no tbd; libC lists the names that moved from it.
        files = {
            SDK + "/usr/lib/libA.tbd": self._doc("libA", "_a", ["libB", "libC"]),
            SDK + "/usr/lib/libC.tbd": self._doc("libC", "'$ld$previous$/usr/lib/libB.dylib$$6$14.0$18.4$_moved$', _c"),
        }
        mac = check_weak_imports.MacLibraries(SDK, read=files.get)
        self.assertIsNone(mac.symbols("/usr/lib/libB.dylib"))  # nothing read lists it yet
        self.assertIn("_moved", mac.symbols("/usr/lib/libA.dylib"))
        self.assertEqual(mac.symbols("/usr/lib/libB.dylib"), {"_moved"})

    def test_a_library_registered_after_it_was_cached_as_absent_counts(self):
        # #4443: libB has no tbd of its own, but libD's tbd carries a document
        # for it that re-exports libE. Looked up first, then reached late in
        # libA's walk (after libB was popped), its re-exports still count.
        files = {
            SDK + "/usr/lib/libA.tbd": self._doc("libA", "_a", ["libD", "libB"]),
            SDK + "/usr/lib/libD.tbd": self._doc("libD", "_d") + self._doc("libB", "_b", ["libE"]),
            SDK + "/usr/lib/libE.tbd": self._doc("libE", "_e"),
        }
        mac = check_weak_imports.MacLibraries(SDK, read=files.get)
        self.assertIsNone(mac.symbols("/usr/lib/libB.dylib"))
        self.assertEqual(mac.symbols("/usr/lib/libA.dylib"), {"_a", "_b", "_d", "_e"})
        self.assertEqual(mac.symbols("/usr/lib/libB.dylib"), {"_b", "_e"})
        fresh = check_weak_imports.MacLibraries(SDK, read=files.get)
        self.assertEqual(fresh.symbols("/usr/lib/libA.dylib"), {"_a", "_b", "_d", "_e"})

    def test_a_library_found_late_drops_only_the_closures_that_read_it(self):
        # #4510: when libB, cached as absent, turns up in libD's tbd, the
        # closure that read libB is made again and libF's, which never
        # reached libB, is kept.
        files = {
            SDK + "/usr/lib/libA.tbd": self._doc("libA", "_a", ["libB"]),
            SDK + "/usr/lib/libD.tbd": self._doc("libD", "_d") + self._doc("libB", "_b"),
            SDK + "/usr/lib/libF.tbd": self._doc("libF", "_f"),
        }
        mac = check_weak_imports.MacLibraries(SDK, read=files.get)
        self.assertEqual(mac.symbols("/usr/lib/libA.dylib"), {"_a"})
        kept = mac.symbols("/usr/lib/libF.dylib")
        mac.symbols("/usr/lib/libD.dylib")  # registers libB
        self.assertNotIn("/usr/lib/libA.dylib", mac.exports)
        self.assertIs(mac.exports["/usr/lib/libF.dylib"], kept)
        self.assertEqual(mac.symbols("/usr/lib/libA.dylib"), {"_a", "_b"})

    def test_a_library_known_by_a_later_loads_moved_names_needs_no_weak_link(self):
        # #4443: loads [B, C], where only C lists B's moved names.
        files = {SDK + "/usr/lib/libC.tbd": self._doc(
            "libC", "'$ld$previous$/usr/lib/libB.dylib$$6$14.0$18.4$_moved$', _c")}
        mac = check_weak_imports.MacLibraries(SDK, read=files.get)
        loads = otool_loads(("LC_LOAD_DYLIB", "/usr/lib/libB.dylib"), ("LC_LOAD_DYLIB", "/usr/lib/libC.dylib"))
        nm = "\n".join([nm_line("_moved", "libB"), nm_line("_c", "libC")])
        self.assertEqual(check_weak_imports.mac_launch_problems("x", nm, loads, mac), [])

    def test_a_library_looked_up_before_its_moved_names_are_read_is_found_after(self):
        mac = self.mac()
        swift_webkit = "/System/iOSSupport/usr/lib/swift/libswiftWebKit.dylib"
        self.assertIsNotNone(mac.symbols(swift_webkit))  # through the libswift heuristic
        self.assertIn("_$s6WebKit9evaluateyyF", mac.symbols("/usr/lib/swift/libswiftWebKit.dylib"))

    def test_watch_binaries_are_skipped(self):
        nm = nm_line("_$s7SwiftUI10IntelThingMn", "SwiftUI")
        for platform in ("4", "9", "WATCHOS"):
            self.assertEqual(check_weak_imports.mac_launch_problems(
                "x", nm, otool_loads(*LOADS, platform=platform), self.mac()), [])

    def test_contactsui_is_weak_linked_in_the_app(self):
        with open(os.path.join(REPO_ROOT, "project.yml"), encoding="utf-8") as handle:
            project = handle.read()
        self.assertRegex(project, r"- sdk: ContactsUI\.framework\n\s+weak: true")
        self.assertIn("ContactsUI", check_weak_imports.WEAK_FRAMEWORKS)


class MainTests(unittest.TestCase):
    def test_a_binary_nm_cant_read_fails_the_check(self):
        import subprocess
        import sys
        import tempfile
        from unittest import mock
        with tempfile.TemporaryDirectory() as products:
            path = os.path.join(products, "Conduit.app", "Conduit")
            os.makedirs(os.path.dirname(path))
            with open(path, "wb") as handle:
                handle.write(b"\xcf\xfa\xed\xfe....")
            failed = subprocess.CompletedProcess([], 1, stdout="", stderr="truncated file")
            with mock.patch.object(check_weak_imports.subprocess, "run", return_value=failed), \
                 mock.patch.object(sys, "argv", ["check", "binaries", "--products", products]), \
                 mock.patch("builtins.print") as printed:
                self.assertEqual(check_weak_imports.main(), 1)
        output = " ".join(str(call.args[0]) for call in printed.call_args_list)
        self.assertIn("Conduit.app/Conduit: nm failed", output)


    def test_a_strong_framework_load_fails_the_binaries_check(self):
        import subprocess
        import sys
        import tempfile
        from unittest import mock
        otool = ("Load command 12\n          cmd LC_LOAD_DYLIB\n      cmdsize 88\n"
                 "         name /System/Library/Frameworks/ActivityKit.framework/ActivityKit (offset 24)\n")

        def run(args, **kwargs):
            return subprocess.CompletedProcess(args, 0, stdout=otool if "otool" in args else "", stderr="")

        with tempfile.TemporaryDirectory() as products:
            path = os.path.join(products, "Conduit.app", "Conduit")
            os.makedirs(os.path.dirname(path))
            with open(path, "wb") as handle:
                handle.write(b"\xcf\xfa\xed\xfe....")
            with mock.patch.object(check_weak_imports.subprocess, "run", side_effect=run) as ran, \
                 mock.patch.object(sys, "argv", ["check", "binaries", "--products", products]), \
                 mock.patch("builtins.print") as printed:
                self.assertEqual(check_weak_imports.main(), 1)
        self.assertTrue(any("otool" in call.args[0] for call in ran.call_args_list))
        output = " ".join(str(call.args[0]) for call in printed.call_args_list)
        self.assertIn("Conduit.app/Conduit: links ActivityKit strongly", output)

if __name__ == "__main__":
    unittest.main()
