"""Unit tests for xcbuild.py: build settings like Xcode, header maps clang can read."""
import io, ipaddress, json, os, plistlib, shutil, signal, struct, subprocess, sys, tempfile, time, types, unittest
from unittest import mock
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import xcbuild as x
import xcode_version as xv

BIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bin")


def write(path, data):
    with open(path, "wb" if isinstance(data, bytes) else "w") as f:
        f.write(data)


def read(path):
    with open(path, "rb") as f:
        return f.read()


def tool(name, *args):
    """Run a stand-in from bin/ with this Python (the build sandbox has no /usr/bin/env)."""
    return subprocess.run([sys.executable, os.path.join(BIN, name)] + list(args),
                          capture_output=True, text=True)


class Settings(unittest.TestCase):
    def test_inherited_and_conditions(self):
        s = x.Settings({"sdk": "iphoneos27.0", "arch": "arm64", "config": "Release"})
        s.layer_dict({"OTHER_CFLAGS": "-DA", "OTHER_CPLUSPLUSFLAGS": "$(OTHER_CFLAGS)"})
        s.layer([("OTHER_CFLAGS", "", "$(inherited) -DB"),
                 ("OTHER_CFLAGS", "[sdk=iphonesimulator*]", "-DSIM"),
                 ("CODE", "[sdk=iphoneos*]", "dev")])
        s.layer_dict({"OTHER_CPLUSPLUSFLAGS": ["$(inherited)", "-DC"]})
        self.assertEqual(s.get("OTHER_CFLAGS"), "-DA -DB")
        self.assertEqual(s.words("OTHER_CPLUSPLUSFLAGS"), ["-DA", "-DB", "-DC"])
        self.assertEqual(s.get("CODE"), "dev")

    def test_conditional_inherits_plain_of_same_layer(self):
        # CocoaPods' expo-dev-launcher xcconfig: the Debug value adds to the plain one above it
        s = x.Settings({"sdk": "iphonesimulator27.0", "arch": "arm64", "config": "Debug"})
        s.layer_dict({"OTHER_SWIFT_FLAGS": "-D BASE"})
        s.layer([("OTHER_SWIFT_FLAGS", "", "$(inherited) -D COCOAPODS -Xcc -fmodule-map-file=a.modulemap"),
                 ("OTHER_SWIFT_FLAGS", "[config=*Debug*]", "$(inherited) -DINSPECTOR"),
                 ("ONLY_COND", "[config=*Debug*]", "$(inherited) -x")])
        self.assertEqual(s.words("OTHER_SWIFT_FLAGS"),
                         ["-D", "BASE", "-D", "COCOAPODS", "-Xcc", "-fmodule-map-file=a.modulemap", "-DINSPECTOR"])
        self.assertEqual(s.get("ONLY_COND"), " -x")

    def test_in_order_like_xcode(self):
        def one(lines):
            s = x.Settings({"sdk": "iphoneos27.0", "arch": "arm64", "config": "Debug"})
            s.layer_dict({"X": "base"})
            s.layer(lines)
            return s.get("X")
        self.assertEqual(one([("X", "", "$(inherited) a"), ("X", "", "$(inherited) b")]), "base a b")
        self.assertEqual(one([("X", "[config=Debug]", "$(inherited) d"), ("X", "", "$(inherited) a")]), "base d a")
        self.assertEqual(one([("X", "[config=Debug]", "d"), ("X", "", "a")]), "a")
        self.assertEqual(one([("X", "", "a"), ("X", "[config=Debug]", "$(inherited) d")]), "a d")
        self.assertEqual(one([("X", "", "a"), ("X", "[config=Release]", "$(inherited) r")]), "a")
        self.assertEqual(one([("X", "[config=Release]", "r")]), "base")

    def test_expansion_and_modifiers(self):
        s = x.Settings({})
        s.layer_dict({"PRODUCT_NAME": "My App-1", "ROOT": "/r", "P": "${ROOT}/$(PRODUCT_NAME:rfc1034identifier)",
                      "M": "$(PRODUCT_NAME:c99extidentifier)", "Q": "\"a b\" \"\" c"})
        self.assertEqual(s.get("P"), "/r/My-App-1")
        self.assertEqual(s.get("M"), "My_App_1")
        self.assertEqual(s.words("Q"), ["a b", "c"])

    def test_xcconfig(self):
        with tempfile.TemporaryDirectory() as d:
            write(os.path.join(d, "base.xcconfig"), "A = 1 // comment\n")
            write(os.path.join(d, "t.xcconfig"),
                  '#include "base.xcconfig"\nB = "http://x" $(A)\nC[sdk=iphoneos*] = dev\n')
            items = x.parse_xcconfig(os.path.join(d, "t.xcconfig"))
            self.assertEqual(items, [("A", "", "1"), ("B", "", '"http://x" $(A)'), ("C", "[sdk=iphoneos*]", "dev")])


class HeaderMap(unittest.TestCase):
    def lookup(self, path, key):
        d = read(path)
        magic, ver, _, soff, n, nb, _ = struct.unpack("<IHHIIII", d[:24])
        self.assertEqual(d[:4], b"pamh")  # clang reads the magic as a native uint32
        def string(o):
            e = d.index(b"\0", soff + o)
            return d[soff + o:e].decode()
        h = sum(ord(c.lower()) * 13 for c in key) & (nb - 1)
        while True:
            k, p, s = struct.unpack("<III", d[24 + 12 * h:36 + 12 * h])
            if k == 0:
                return None
            if string(k).lower() == key.lower():
                return string(p) + string(s)
            h = (h + 1) & (nb - 1)

    def test_roundtrip(self):
        with tempfile.TemporaryDirectory() as d:
            m = {"AnyMap.hpp": "/src/cpp/core/AnyMap.hpp", "React/RCTView.h": "/h/RCTView.h"}
            m.update({"f%d.h" % i: "/d/f%d.h" % i for i in range(50)})
            x.write_hmap(os.path.join(d, "t.hmap"), m)
            for k, v in m.items():
                self.assertEqual(self.lookup(os.path.join(d, "t.hmap"), k), v)
            self.assertEqual(self.lookup(os.path.join(d, "t.hmap"), "anymap.HPP"), "/src/cpp/core/AnyMap.hpp")
            self.assertIsNone(self.lookup(os.path.join(d, "t.hmap"), "missing.h"))

    def test_unchanged_not_rewritten(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "t.hmap")
            x.write_hmap(p, {"a.h": "/s/a.h"})
            os.utime(p, ns=(1, 1))
            x.write_hmap(p, {"a.h": "/s/a.h"})
            self.assertEqual(os.stat(p).st_mtime_ns, 1)
            x.write_hmap(p, {"b.h": "/s/b.h"})
            self.assertNotEqual(os.stat(p).st_mtime_ns, 1)


def macho(cputype):
    """A thin 64-bit Mach-O header, little-endian as on disk."""
    return struct.pack("<IIiIIII", 0xfeedfacf, cputype, 0, 6, 0, 0, 0) + b"\0" * 100


class Lipo(unittest.TestCase):
    def test_thin(self):
        with tempfile.TemporaryDirectory() as d:
            f, out = os.path.join(d, "bin"), os.path.join(d, "out")
            write(f, macho(0x0100000c))
            self.assertEqual(tool("lipo", "-archs", f).stdout, "arm64\n")
            self.assertEqual(tool("lipo", "-info", f).stdout, "Non-fat file: %s is architecture: arm64\n" % f)
            self.assertEqual(tool("lipo", f, "-verify_arch", "arm64").returncode, 0)
            self.assertNotEqual(tool("lipo", f, "-verify_arch", "x86_64").returncode, 0)
            self.assertEqual(tool("lipo", "-thin", "arm64", f, "-output", out).returncode, 0)
            self.assertEqual(read(out), read(f))

    def test_fat(self):
        with tempfile.TemporaryDirectory() as d:
            f, out = os.path.join(d, "fat"), os.path.join(d, "out")
            x86, arm = macho(0x01000007), macho(0x0100000c)
            hdr = struct.pack(">II", 0xcafebabe, 2)
            hdr += struct.pack(">IIIII", 0x01000007, 3, 4096, len(x86), 12)
            hdr += struct.pack(">IIIII", 0x0100000c, 0, 8192, len(arm), 12)
            write(f, hdr.ljust(4096, b"\0") + x86.ljust(4096, b"\0") + arm)
            self.assertEqual(tool("lipo", "-archs", f).stdout, "x86_64 arm64\n")
            self.assertEqual(tool("lipo", "-thin", "arm64", f, "-output", out).returncode, 0)
            self.assertEqual(read(out), arm)
            self.assertNotEqual(tool("lipo", "-thin", "armv7", f, "-output", out).returncode, 0)
            self.assertEqual(tool("lipo", f, "-verify_arch", "arm64").returncode, 0)
            self.assertEqual(tool("lipo", f, "-verify_arch", "arm64", "x86_64").returncode, 0)
            self.assertNotEqual(tool("lipo", f, "-verify_arch", "arm64", "armv7").returncode, 0)
            # CocoaPods' embed script: lipo -remove ARCH -output FILE FILE
            self.assertEqual(tool("lipo", "-remove", "x86_64", "-output", out, f).returncode, 0)
            self.assertEqual(read(out), arm)
            self.assertNotEqual(tool("lipo", "-remove", "armv7", "-output", out, f).returncode, 0)
            i386 = macho(7)
            three = struct.pack(">II", 0xcafebabe, 3)
            three += struct.pack(">IIIII", 0x01000007, 3, 4096, len(x86), 12)
            three += struct.pack(">IIIII", 0x0100000c, 0, 8192, len(arm), 12)
            three += struct.pack(">IIIII", 7, 3, 12288, len(i386), 12)
            write(f, three.ljust(4096, b"\0") + x86.ljust(4096, b"\0") + arm.ljust(4096, b"\0") + i386)
            self.assertEqual(tool("lipo", "-remove", "x86_64", "-output", f, f).returncode, 0)
            self.assertEqual(tool("lipo", "-archs", f).stdout, "arm64 i386\n")
            d2 = read(f)
            n = struct.unpack(">I", d2[4:8])[0]
            for k in range(n):
                _, _, off, size, al = struct.unpack(">IIIII", d2[8 + 20 * k:28 + 20 * k])
                self.assertEqual(off % (1 << al), 0)  # each slice at its alignment
            self.assertEqual(tool("lipo", "-thin", "i386", f, "-output", out).returncode, 0)
            self.assertEqual(read(out), i386)


def fake_sdk(root, version="27.2", build="27B52"):
    """An ios-sdk output in root (version.plist next to darwin.artifactbundle), registered
    through a link as apple-dev-setup does; returns the Developer directory through the link."""
    sdk = os.path.join(root, "store/ios-sdk")
    os.makedirs(os.path.join(sdk, "darwin.artifactbundle/Developer"))
    if version is not None:
        write(os.path.join(sdk, "version.plist"), plistlib.dumps(
            {"CFBundleShortVersionString": version, "ProductBuildVersion": build, "CFBundleVersion": "1"}))
    os.makedirs(os.path.join(root, "swift-sdks"))
    os.symlink(os.path.join(sdk, "darwin.artifactbundle"), os.path.join(root, "swift-sdks/darwin.artifactbundle"))
    return os.path.join(root, "swift-sdks/darwin.artifactbundle/Developer")


class XcodeVersion(unittest.TestCase):
    """The stand-ins report the Xcode of the SDK in use, from the version.plist that the
    ios-sdk package keeps next to darwin.artifactbundle."""

    def xcodebuild_version(self, dev):
        return subprocess.run([sys.executable, os.path.join(BIN, "xcodebuild"), "-version"],
                              env=dict(os.environ, DEVELOPER_DIR=dev), capture_output=True, text=True)

    def test_xcodebuild_version(self):
        with tempfile.TemporaryDirectory() as d:
            r = self.xcodebuild_version(fake_sdk(d))
            self.assertEqual(r.stdout, "Xcode 27.2\nBuild version 27B52\n")
            self.assertEqual(r.returncode, 0)
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(self.xcodebuild_version(fake_sdk(d, "26.0.1", "17A400")).stdout,
                             "Xcode 26.0.1\nBuild version 17A400\n")
        self.assertNotEqual(tool("xcodebuild", "build").returncode, 0)

    def test_no_version_plist(self):
        with tempfile.TemporaryDirectory() as d:
            r = self.xcodebuild_version(fake_sdk(d, version=None))
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("version.plist", r.stderr)
            self.assertEqual(r.stdout, "")

    def test_read(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(xv.read(fake_sdk(d)), xv.XcodeVersion("27.2", "27B52"))

    def test_numbers(self):
        # as Xcode's build settings: major ends in 00, minor in 0, actual has the patch digit
        for version, major, minor, actual in [("27.2", "2700", "2720", "2720"),
                                              ("27.2.1", "2700", "2720", "2721"),
                                              ("27", "2700", "2700", "2700"),
                                              ("9.4", "0900", "0940", "0940")]:
            v = xv.XcodeVersion(version, "B")
            self.assertEqual((v.major_number, v.minor_number, v.actual_number), (major, minor, actual), version)

    def test_build_settings(self):
        with tempfile.TemporaryDirectory() as d:
            b = make_build(d, {}, [])
            s = b.settings(b.targets["Lib"])
            self.assertEqual([s.get(k) for k in ("XCODE_VERSION_MAJOR", "XCODE_VERSION_MINOR",
                                                 "XCODE_VERSION_ACTUAL", "XCODE_PRODUCT_BUILD_VERSION")],
                             ["2700", "2720", "2720", "27B52"])


class ProjectCache(unittest.TestCase):
    """A project is read again by a new dump-project.rb, told by its content: installed files
    all have the same mtime."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = self.d = self.tmp.name
        self.here = os.path.join(d, "libexec")
        os.makedirs(self.here)
        self.proj = os.path.join(d, "ios", "P.xcodeproj")
        os.makedirs(self.proj)
        write(os.path.join(self.proj, "project.pbxproj"), "// project\n")
        self.ruby = os.path.join(d, "ruby")
        # a stand-in for Ruby running the reader: the project, as dumped by this reader
        write(self.ruby, "#!%s\nimport json, sys\nopen(%r, 'a').write('run\\n')\n"
                         "print(json.dumps({'name': 'P', 'targets': [], 'reader': open(sys.argv[1]).read()}))\n"
              % (sys.executable, os.path.join(d, "runs")))
        os.chmod(self.ruby, 0o755)
        self.reader("v1")

    def tearDown(self):
        self.tmp.cleanup()

    def reader(self, text):
        p = os.path.join(self.here, "dump-project.rb")
        write(p, text)
        os.utime(p, ns=(10**9, 10**9))  # as in the Nix store

    def load(self):
        b = x.Build.__new__(x.Build)
        b.derived, b.config, b.projects, b.targets = os.path.join(self.d, "build"), "Debug", [], {}
        with mock.patch.object(x, "HERE", self.here), mock.patch.object(x, "RUBY", self.ruby):
            b.load(self.proj)
        runs = os.path.join(self.d, "runs")
        return b.projects[0]["reader"], len(read(runs).splitlines()) if os.path.exists(runs) else 0

    def test_new_reader(self):
        # a cache from before readers were told apart, by a reader without dependency_file
        cdir = os.path.join(self.d, "build", "projects")
        os.makedirs(cdir)
        write(os.path.join(cdir, "P.xcodeproj.Debug.json"), '{"name": "P", "targets": [], "reader": "v0"}')
        self.assertEqual(self.load(), ("v1", 1))
        self.assertEqual(self.load(), ("v1", 1))  # same reader, same project: the cache
        self.reader("v2")
        self.assertEqual(self.load(), ("v2", 2))
        self.assertEqual(len(os.listdir(cdir)), 1)  # the other readers' caches are gone
        self.assertEqual(self.load(), ("v2", 2))
        t = time.time_ns()
        os.utime(os.path.join(self.proj, "project.pbxproj"), ns=(t + 10**9, t + 10**9))
        self.assertEqual(self.load(), ("v2", 3))

    def test_replaced_with_older_mtime(self):
        # a project.pbxproj restored from a backup or copied with its timestamp (tar, rsync -a)
        self.assertEqual(self.load(), ("v1", 1))
        pbx = os.path.join(self.proj, "project.pbxproj")
        write(pbx, "// another project\n")
        old = time.time_ns() - 3600 * 10**9
        os.utime(pbx, ns=(old, old))
        self.assertEqual(self.load(), ("v1", 2))
        self.assertEqual(self.load(), ("v1", 2))
        self.assertEqual(len(os.listdir(os.path.join(self.d, "build", "projects"))), 1)


class Supported(unittest.TestCase):
    def build(self, targets):
        b = x.Build.__new__(x.Build)
        b.targets = {t["name"]: t for t in targets}
        return b

    def test_static_bundle_app(self):
        b = self.build([{"name": "Pod", "type": "com.apple.product-type.library.static",
                         "phases": [{"isa": "PBXSourcesBuildPhase", "files": [{"path": "a.m"}]}]},
                        {"name": "App", "type": "com.apple.product-type.application",
                         "phases": [{"isa": "PBXCopyFilesBuildPhase", "files": []}]}])
        b.check_supported(["Pod", "App"])

    def test_extensions_and_copy_files(self):
        b = self.build([{"name": "Ext", "type": "com.apple.product-type.app-extension", "phases": []},
                        {"name": "App", "type": "com.apple.product-type.application",
                         "phases": [{"isa": "PBXCopyFilesBuildPhase", "name": "Embed", "files": [{"path": "x"}]}]}])
        b.check_supported(["Ext", "App"])

    def test_frameworks(self):
        b = self.build([{"name": "Pod", "type": "com.apple.product-type.framework", "phases": []},
                        {"name": "App", "type": "com.apple.product-type.application",
                         "phases": [{"isa": "PBXRezBuildPhase", "name": "Rez", "files": [{"path": "x"}]}]}])
        with self.assertRaises(SystemExit) as e:
            b.check_supported(["Pod", "App"])
        msg = str(e.exception)
        for part in ("Pod: product type com.apple.product-type.framework", "App: PBXRezBuildPhase Rez"):
            self.assertIn(part, msg)


class Simulator(unittest.TestCase):
    """--platform iphonesimulator: Xcode's settings for the simulator SDK, entitlements in the binary."""

    def test_settings(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_build(root, {"OTHER_CFLAGS[sdk=iphonesimulator*]": "-DSIM", "IPHONEOS_DEPLOYMENT_TARGET": "16.4"},
                           [], platform="iphonesimulator")
            s = b.settings(b.targets["Lib"])
            self.assertEqual((s.get("PLATFORM_NAME"), s.get("EFFECTIVE_PLATFORM_NAME")), ("iphonesimulator", "-iphonesimulator"))
            self.assertTrue(s.get("BUILT_PRODUCTS_DIR").endswith("/Debug-iphonesimulator"))
            self.assertTrue(s.get("SDK_NAME").startswith("iphonesimulator"))
            self.assertEqual(s.get("OTHER_CFLAGS"), "-DSIM")
            self.assertEqual(s.get("BUNDLE_FORMAT"), "shallow")
            self.assertEqual(b.triple(s), "arm64-apple-ios16.4-simulator")
            self.assertEqual(s.get("PLATFORM_DIR"), os.path.join(b.devdir, "Platforms/iPhoneSimulator.platform"))
            d = make_build(root, {"IPHONEOS_DEPLOYMENT_TARGET": "16.4"}, [])
            self.assertEqual(d.triple(d.settings(d.targets["Lib"])), "arm64-apple-ios16.4")

    def test_entitlements(self):
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, "src"))
            with open(os.path.join(root, "src", "App.entitlements"), "wb") as f:
                plistlib.dump({"com.apple.security.application-groups": ["group.$(PRODUCT_NAME)"]}, f)
            settings = {"CODE_SIGN_ENTITLEMENTS": "App.entitlements"}
            b = make_build(root, settings, [], platform="iphonesimulator")
            p = b.simulator_entitlements(b.settings(b.targets["Lib"]))
            self.assertEqual(plistlib.loads(read(p)), {"com.apple.security.application-groups": ["group.Lib"]})
            self.assertEqual(read(p + ".der"), x.entitlements_der({"com.apple.security.application-groups": ["group.Lib"]}))
            d = make_build(root, settings, [])
            self.assertIsNone(d.simulator_entitlements(d.settings(d.targets["Lib"])))

    def test_entitlements_der(self):
        # [APPLICATION 16] {INTEGER 1, [CONTEXT 16] {SEQUENCE {UTF8String key, value}...}}
        self.assertEqual(x.entitlements_der({"a": True}).hex(), "700d020101b00830060c01610101ff")
        # keys sorted; an array is a SEQUENCE; integers in the fewest two's-complement bytes
        self.assertEqual(x.entitlements_der({"b": ["x"], "a": 300}).hex(),
                         "7018020101b013" "30070c01610202012c" "30080c016230030c0178")
        for v, enc in ((0, "00"), (127, "7f"), (128, "0080"), (255, "00ff"), (256, "0100"),
                       (-1, "ff"), (-128, "80"), (-129, "ff7f")):
            body = x.entitlements_der({"i": v})[-len(enc) // 2:]
            self.assertEqual(body.hex(), enc, v)
            self.assertEqual(x.entitlements_der({"i": v})[-len(enc) // 2 - 1], len(enc) // 2, v)
        self.assertEqual(x.entitlements_der({"n": -1, "f": False}).hex(),
                         "7015020101b010" "30060c0166010100" "30060c016e0201ff")


class CopyFiles(unittest.TestCase):
    """Copy Files phases: an extension into the app's PlugIns, files into the products directory."""

    def test_embed_extension(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_build(root, {}, [])
            proj = b.targets["Lib"]["project"]
            app = {"name": "App", "type": "com.apple.product-type.application", "project": proj, "deps": [],
                   "headers": [], "config": {"settings": {}}, "phases": []}
            b.targets["App"] = app
            s = b.settings(app)
            bpd = s.get("BUILT_PRODUCTS_DIR")
            ext = os.path.join(bpd, "Ext.appex")
            os.makedirs(os.path.join(ext, "Headers"))
            write(os.path.join(ext, "Ext"), "exe")
            write(os.path.join(ext, "Headers", "x.h"), "")
            os.makedirs(os.path.join(root, "src"), exist_ok=True)
            write(os.path.join(root, "src", "notes.txt"), "n")
            wrap = os.path.join(bpd, s.get("WRAPPER_NAME"))
            ph = {"isa": "PBXCopyFilesBuildPhase", "name": "Embed Foundation Extensions", "dst_subfolder": 13,
                  "dst_path": "", "files": [{"built_product": "Ext.appex", "path": None,
                                             "settings": {"ATTRIBUTES": ["RemoveHeadersOnCopy"]}}]}
            with mock.patch.object(x, "log"):
                b.copy_files(app, s, ph, wrap)
                b.copy_files(app, s, ph, wrap)  # again: replaces the copy
                b.copy_files(app, s, {"isa": "PBXCopyFilesBuildPhase", "dst_subfolder": 16, "dst_path": "extra",
                                      "files": [{"path": os.path.join(root, "src", "notes.txt")}]}, wrap)
            self.assertEqual(s.get("PRODUCT_BUNDLE_PACKAGE_TYPE"), "APPL")
            self.assertEqual(read(os.path.join(wrap, "PlugIns", "Ext.appex", "Ext")), b"exe")
            self.assertFalse(os.path.exists(os.path.join(wrap, "PlugIns", "Ext.appex", "Headers")))
            self.assertEqual(read(os.path.join(bpd, "extra", "notes.txt")), b"n")
            # "copy only when installing": not in a build
            with mock.patch.object(x, "log"):
                b.copy_files(app, s, {"isa": "PBXCopyFilesBuildPhase", "dst_subfolder": 16, "dst_path": "install-only",
                                      "deployment_only": "1",
                                      "files": [{"path": os.path.join(root, "src", "notes.txt")}]}, wrap)
            self.assertFalse(os.path.exists(os.path.join(bpd, "install-only")))
            with self.assertRaises(SystemExit):  # a missing product stops the build
                with mock.patch.object(x, "log"):
                    b.copy_files(app, s, dict(ph, files=[{"built_product": "None.appex"}]), wrap)

    def test_icon_composer_icon_to_actool(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_build(root, {}, [])
            os.makedirs(os.path.join(root, "src", "app.icon"))
            b.assets, b.storyboards = [], []
            b.copy_resource(b.targets["Lib"], None, os.path.join(root, "src", "app.icon"), os.path.join(root, "out"))
            self.assertEqual(b.assets, [os.path.join(root, "src", "app.icon")])
            self.assertFalse(os.path.exists(os.path.join(root, "out", "app.icon")))

    def test_extension_settings(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_build(root, {}, [])
            t = dict(b.targets["Lib"], name="Ext", type="com.apple.product-type.app-extension")
            s = b.settings(t)
            self.assertEqual((s.get("WRAPPER_NAME"), s.get("PRODUCT_BUNDLE_PACKAGE_TYPE")), ("Ext.appex", "XPC!"))

    def test_extension_api_only_default(self):
        # Xcode's app extension product type turns APPLICATION_EXTENSION_API_ONLY on; the app
        # and other targets leave it unset, and a target's own NO wins over the default
        with tempfile.TemporaryDirectory() as root:
            b = make_build(root, {}, [])
            lib = b.targets["Lib"]
            ext = dict(lib, name="Ext", type="com.apple.product-type.app-extension")
            app = dict(lib, name="App", type="com.apple.product-type.application")
            self.assertEqual(b.settings(ext).get("APPLICATION_EXTENSION_API_ONLY"), "YES")
            self.assertNotIn("APPLICATION_EXTENSION_API_ONLY", b.settings(app).vals)
            self.assertNotIn("APPLICATION_EXTENSION_API_ONLY", b.settings(lib).vals)
            self.assertNotIn("-fapplication-extension", b.clang_flags(app, b.settings(app), "objective-c"))
            self.assertIn("-fapplication-extension", b.clang_flags(ext, b.settings(ext), "objective-c"))
            own = {k: v for k, v in ext.items() if k != "_s"}
            own.update(name="Own", config={"settings": {"APPLICATION_EXTENSION_API_ONLY": "NO"}})
            self.assertEqual(b.settings(own).get("APPLICATION_EXTENSION_API_ONLY"), "NO")


class Xcrun(unittest.TestCase):
    """xcrun [--sdk X] clang: the SDK's target and sysroot unless the command gives them. The SDK
    is --sdk, else $SDKROOT (a name or a path), else iphoneos; only --sdk sets SDKROOT."""

    def run_clang(self, *args, env=None):
        with tempfile.TemporaryDirectory() as d:
            dev = os.path.join(d, "Developer")
            os.makedirs(os.path.join(dev, "usr/bin"))
            fake = os.path.join(dev, "usr/bin/clang")
            write(fake, "#!" + sys.executable + "\nimport os, sys\n"
                        "print(' '.join(sys.argv[1:] + ['SDKROOT=' + os.environ.get('SDKROOT', '')]))\n")
            os.chmod(fake, 0o755)
            e = {k: v for k, v in os.environ.items() if k != "SDKROOT"}
            e["DEVELOPER_DIR"] = dev
            e.update({k: v.replace("DEV", dev) for k, v in (env or {}).items()})
            r = subprocess.run([sys.executable, os.path.join(BIN, "xcrun")] + list(args), env=e,
                               capture_output=True, text=True)
            return r.stdout.replace(dev, "DEV").split()

    SIM = "DEV/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk"
    DEVICE = "DEV/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"

    def test_target_and_sysroot(self):
        out = self.run_clang("--sdk", "iphonesimulator", "clang", "-c", "a.c")
        self.assertEqual(out[:4], ["-target", "arm64-apple-ios-simulator", "-isysroot", self.SIM])
        self.assertEqual(out[-1], "SDKROOT=" + self.SIM)
        self.assertNotIn("-fuse-ld=lld", out)  # no link
        out = self.run_clang("--sdk", "macosx", "clang", "-target", "x86_64-apple-macosx", "-dynamiclib", "a.c")
        self.assertEqual(out.count("-target"), 1)
        self.assertIn("x86_64-apple-macosx", out)

    def test_sdkroot_without_sdk(self):
        # a script phase's xcrun: SDKROOT is the build's SDK, a path; it stays as it is
        out = self.run_clang("clang", "-c", "a.c", env={"SDKROOT": self.SIM})
        self.assertEqual(out[:4], ["-target", "arm64-apple-ios-simulator", "-isysroot", self.SIM])
        self.assertEqual(out[-1], "SDKROOT=" + self.SIM)
        out = self.run_clang("clang", "-c", "a.c", env={"SDKROOT": "iphonesimulator"})
        self.assertEqual(out[:4], ["-target", "arm64-apple-ios-simulator", "-isysroot", self.SIM])
        self.assertEqual(out[-1], "SDKROOT=iphonesimulator")
        # --sdk wins over SDKROOT and replaces it
        out = self.run_clang("--sdk", "iphoneos", "clang", "-c", "a.c", env={"SDKROOT": self.SIM})
        self.assertEqual(out[:4], ["-target", "arm64-apple-ios", "-isysroot", self.DEVICE])
        self.assertEqual(out[-1], "SDKROOT=" + self.DEVICE)
        # neither: iphoneos, and no SDKROOT is made up
        out = self.run_clang("clang", "-c", "a.c")
        self.assertEqual(out[:4], ["-target", "arm64-apple-ios", "-isysroot", self.DEVICE])
        self.assertEqual(out[-1], "SDKROOT=")

    def test_show_sdk_path(self):
        with tempfile.TemporaryDirectory() as d:
            e = dict(os.environ, DEVELOPER_DIR=d, SDKROOT="/x/iPhoneSimulator27.0.sdk")
            r = subprocess.run([sys.executable, os.path.join(BIN, "xcrun"), "--show-sdk-path"], env=e,
                               capture_output=True, text=True)
            self.assertEqual(r.stdout, "/x/iPhoneSimulator27.0.sdk\n")
            r = subprocess.run([sys.executable, os.path.join(BIN, "xcrun"), "--show-sdk-path", "--sdk", "macosx"],
                               env=e, capture_output=True, text=True)
            self.assertEqual(r.stdout, os.path.join(d, "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk") + "\n")


class XcodebuildPackage(unittest.TestCase):
    """xcodebuild build -scheme P: only in a Swift package's directory, only its dynamic library."""

    def test_refusals(self):
        with tempfile.TemporaryDirectory() as d:
            r = subprocess.run([sys.executable, os.path.join(BIN, "xcodebuild"), "build", "-scheme", "P",
                                "-sdk", "iphonesimulator"], cwd=d, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("no Package.swift", r.stderr)
            write(os.path.join(d, "Package.swift"), "")
            r = subprocess.run([sys.executable, os.path.join(BIN, "xcodebuild"), "build", "-scheme", "P",
                                "-sdk", "watchos"], cwd=d, capture_output=True, text=True)
            self.assertIn("unsupported -sdk", r.stderr)
            r = subprocess.run([sys.executable, os.path.join(BIN, "xcodebuild"), "build", "-workspace", "W",
                                "-scheme", "P"], cwd=d, capture_output=True, text=True)
            self.assertIn("apple-dev-xcbuild", r.stderr)


class MacroPlugins(unittest.TestCase):
    """-load-plugin-executable of a macOS binary: the Linux one from the package's platform packages."""

    def test_npm_platform_package(self):
        with tempfile.TemporaryDirectory() as d:
            arch = {"x86_64": "x64", "aarch64": "arm64"}.get(os.uname().machine, os.uname().machine)
            store = os.path.join(d, "node_modules/.bun/macros@1/node_modules")
            pkg = os.path.join(store, "macros")
            os.makedirs(os.path.join(pkg, "apple"))
            write(os.path.join(pkg, "package.json"), json.dumps(
                {"name": "macros", "version": "1", "optionalDependencies": {"@x/macros-linux-" + arch: "1", "@x/macros-win32-x64": "1"}}))
            mac = os.path.join(pkg, "apple", "Macros")
            write(mac, b"\xcf\xfa\xed\xfe" + b"\0" * 60)
            lin_dir = os.path.join(d, "node_modules/.bun/@x+macros-linux-%s@1/node_modules/@x/macros-linux-%s" % (arch, arch))
            os.makedirs(lin_dir)
            lin = os.path.join(lin_dir, "Macros")
            write(lin, b"\x7fELF" + b"\0" * 60)
            os.chmod(lin, 0o755)
            write(os.path.join(lin_dir, "package.json"), json.dumps({"version": "2"}))
            os.makedirs(os.path.join(store, "@x"))
            os.symlink(lin_dir, os.path.join(store, "@x", "macros-linux-" + arch))
            x._plugins.clear()
            # another version's plugin: not used (its macros and protocol may differ)
            self.assertEqual(x.linux_macro_plugins(["-load-plugin-executable", mac + "#Macros"]),
                             ["-load-plugin-executable", mac + "#Macros"])
            write(os.path.join(lin_dir, "package.json"), json.dumps({"version": "1"}))
            x._plugins.clear()
            with mock.patch.object(x, "log"):
                out = x.linux_macro_plugins(["-DX", "-load-plugin-executable", mac + "#Macros"])
            self.assertEqual(out, ["-DX", "-load-plugin-executable",
                                   os.path.join(store, "@x", "macros-linux-" + arch, "Macros") + "#Macros"])
            # a plugin that is no macOS binary stays as it is
            self.assertEqual(x.linux_macro_plugins(["-load-plugin-executable", lin + "#M"]),
                             ["-load-plugin-executable", lin + "#M"])


class CaseAliases(unittest.TestCase):
    """<endian.h> finds the SDK's Endian.h, as on macOS's case-insensitive file system."""

    def test_aliases(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_build(root, {}, [])
            inc = os.path.join(b.sdkroot, "usr/include")
            os.makedirs(inc)
            for n in ("Endian.h", "Block.h", "block.h", "stdio.h", "MacTypes.modulemap"):
                write(os.path.join(inc, n), n)
            d = b.case_aliases()
            self.assertEqual(sorted(os.listdir(d)), ["endian.h"])
            self.assertEqual(read(os.path.join(d, "endian.h")), b"Endian.h")
            flags = b.search_flags(b.targets["Lib"], b.settings(b.targets["Lib"]))
            self.assertEqual(flags[flags.index("-idirafter") + 1], d)


    def test_framework_aliases(self):
        # <openssl/crypto.h> finds OpenSSL.framework; a lowercase framework of its own wins
        with tempfile.TemporaryDirectory() as root:
            fw = os.path.join(root, "fw")
            for n in ("OpenSSL.framework/Headers", "Lib.framework", "lib.framework"):
                os.makedirs(os.path.join(fw, n))
            b = make_build(root, {"FRAMEWORK_SEARCH_PATHS": fw}, [])
            flags = b.search_flags(b.targets["Lib"], b.settings(b.targets["Lib"]))
            d = flags[-1][2:]
            self.assertEqual(flags[-1][:2], "-F")
            self.assertEqual(os.listdir(d), ["openssl.framework"])
            self.assertTrue(os.path.isdir(os.path.join(d, "openssl.framework", "Headers")))

    def test_framework_copied_in_mid_build(self):
        # a pod's script phase copies OpenSSL.framework into its XCFrameworkIntermediates
        # directory after an earlier target was compiled with the same search paths: the
        # next target still gets its alias, even within the same file system timestamp tick
        with tempfile.TemporaryDirectory() as root:
            fw = os.path.join(root, "fw")
            os.makedirs(os.path.join(fw, "other.framework"))
            b = make_build(root, {"FRAMEWORK_SEARCH_PATHS": fw}, [])
            lib = b.targets["Lib"]
            self.assertFalse(any(f.startswith("-F") and "FrameworkCaseAliases" in f
                                 for f in b.search_flags(lib, b.settings(lib))))
            before = os.stat(fw).st_mtime_ns
            os.makedirs(os.path.join(fw, "OpenSSL.framework", "Headers"))
            os.utime(fw, ns=(before, before))  # a copy within the same timestamp tick
            later = {k: v for k, v in lib.items() if k != "_s"}
            later["name"] = "Later"
            flags = b.search_flags(later, b.settings(later))
            self.assertIn("FrameworkCaseAliases", flags[-1])
            self.assertEqual(os.listdir(flags[-1][2:]), ["openssl.framework"])


def make_app_build(root, platform, app_settings=None, ext_settings=None):
    """make_build plus an app (App) and its extension (Ext) in the same project; commands go
    to b.cmds instead of running: a link writes its executable and dependency info, rcodesign
    rewrites the app's executable as a signature would."""
    b = make_build(root, {}, [], platform=platform)
    proj = b.targets["Lib"]["project"]
    def target(name, typ, settings):
        return {"name": name, "type": typ, "project": proj, "deps": [], "headers": [],
                "config": {"settings": dict(settings or {})},
                "phases": [{"isa": "PBXSourcesBuildPhase", "files": []}, {"isa": "PBXFrameworksBuildPhase", "files": []}]}
    b.targets["App"] = target("App", "com.apple.product-type.application",
                              dict({"PRODUCT_BUNDLE_IDENTIFIER": "com.example.app"}, **(app_settings or {})))
    b.targets["Ext"] = target("Ext", "com.apple.product-type.app-extension",
                              dict({"PRODUCT_BUNDLE_IDENTIFIER": "com.example.app.Ext"}, **(ext_settings or {})))
    rt = os.path.join(b.toolchain, "usr/lib/clang/21/lib/darwin")
    os.makedirs(rt, exist_ok=True)
    for n in ("libclang_rt.ios.a", "libclang_rt.iossim.a"):
        write(os.path.join(rt, n), "rt")
    b.cmds = []
    def run(cmd, cwd=None, env=None, quiet=False):
        b.cmds.append(list(cmd))
        if cmd[0] == "clang" and "-o" in cmd:
            exe = cmd[cmd.index("-o") + 1]
            write(exe, "linked")
            obj = os.path.join(root, "in.o")  # an input written well before the step
            if not os.path.exists(obj):
                write(obj, "o")
                old = time.time_ns() - 2 * x.RACY_NS - 10**9
                os.utime(obj, ns=(old, old))
            info = cmd[cmd.index("-dependency_info") + 2]
            write(info, b"\x00lld\x00\x10" + obj.encode() + b"\x00")
        elif cmd[0] == "rcodesign":
            exe = os.path.join(cmd[-1], "App")
            with open(exe, "ab") as f:
                f.write(b"+signature")
        return ""
    b.run = run
    return b


class AppTargets(unittest.TestCase):
    """The app and its extension, for the simulator and for a device: link, Info.plist, signature."""

    def links(self, b):
        return [c for c in b.cmds if c[0] == "clang" and "-o" in c]

    def build(self, b, name):
        with mock.patch.object(x, "log"):
            b.build_target(name)

    def test_extension_link(self):
        for platform, rt in (("iphonesimulator", "libclang_rt.iossim.a"), ("iphoneos", "libclang_rt.ios.a")):
            with tempfile.TemporaryDirectory() as root:
                b = make_app_build(root, platform)
                self.build(b, "Ext")
                cmd = self.links(b)[0]
                self.assertIn("-fapplication-extension", cmd)
                i = cmd.index("_NSExtensionMain")
                self.assertEqual(cmd[i - 3:i + 1], ["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])
                self.assertTrue(any(c.endswith("/" + rt) for c in cmd), platform)
                self.assertEqual(b.settings(b.targets["Ext"]).get("APPLICATION_EXTENSION_API_ONLY"), "YES")
                b.cmds.clear()
                self.build(b, "App")
                self.assertNotIn("_NSExtensionMain", self.links(b)[0])
                self.assertNotIn("-fapplication-extension", self.links(b)[0])

    def test_entitlements_in_simulator_binaries_only(self):
        for platform in ("iphonesimulator", "iphoneos"):
            with tempfile.TemporaryDirectory() as root:
                os.makedirs(os.path.join(root, "src"))
                with open(os.path.join(root, "src", "App.entitlements"), "wb") as f:
                    plistlib.dump({"com.apple.security.application-groups": ["group.x"]}, f)
                b = make_app_build(root, platform, app_settings={"CODE_SIGN_ENTITLEMENTS": "App.entitlements"})
                self.build(b, "App")
                cmd = self.links(b)[0]
                sects = [cmd[i + 4] for i, c in enumerate(cmd) if c == "-sectcreate"]
                if platform == "iphonesimulator":
                    self.assertEqual(sects, ["__entitlements", "__ents_der"])
                    xcent = cmd[cmd.index("__entitlements") + 2]
                    self.assertEqual(plistlib.loads(read(xcent)), {"com.apple.security.application-groups": ["group.x"]})
                else:
                    self.assertEqual(sects, [])

    def test_signed_on_simulator_without_relink(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_app_build(root, "iphonesimulator")
            self.build(b, "App")
            wrap = os.path.join(b.settings(b.targets["App"]).get("BUILT_PRODUCTS_DIR"), "App.app")
            self.assertEqual([c for c in b.cmds if c[0] == "rcodesign"], [["rcodesign", "sign", wrap]])
            self.assertEqual(read(os.path.join(wrap, "App")), b"linked+signature")
            # the next build: up to date, though the signature rewrote the executable
            b2 = make_app_build(root, "iphonesimulator")
            self.build(b2, "App")
            self.assertEqual(self.links(b2), [])
            self.assertEqual(len([c for c in b2.cmds if c[0] == "rcodesign"]), 1)
            # an executable changed by something else is linked again
            write(os.path.join(wrap, "App"), "tampered")
            b3 = make_app_build(root, "iphonesimulator")
            self.build(b3, "App")
            self.assertEqual(len(self.links(b3)), 1)

    def test_no_signature_for_device(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_app_build(root, "iphoneos")
            self.build(b, "App")
            self.assertEqual([c for c in b.cmds if c[0] == "rcodesign"], [])

    def test_info_plist(self):
        for platform, name in (("iphonesimulator", "iPhoneSimulator"), ("iphoneos", "iPhoneOS")):
            with tempfile.TemporaryDirectory() as root:
                b = make_app_build(root, platform)
                for t in ("App", "Ext"):
                    self.build(b, t)
                    s = b.settings(b.targets[t])
                    d = plistlib.loads(read(os.path.join(s.get("BUILT_PRODUCTS_DIR"), s.get("WRAPPER_NAME"), "Info.plist")))
                    self.assertEqual(d["CFBundleSupportedPlatforms"], [name])
                    self.assertEqual(d["DTPlatformName"], platform)
                    self.assertEqual((d["DTXcode"], d["DTXcodeBuild"]), ("2720", "27B52"))
                    self.assertEqual(d["CFBundlePackageType"], "APPL" if t == "App" else "XPC!")

    def test_bundle_id_override_follows_into_extension(self):
        with tempfile.TemporaryDirectory() as root:
            b = make_app_build(root, "iphonesimulator")
            b.a.bundle_id = "org.other.app"
            for t in ("App", "Ext"):
                self.build(b, t)
            ids = {}
            for t in ("App", "Ext"):
                s = b.settings(b.targets[t])
                ids[t] = plistlib.loads(read(os.path.join(s.get("BUILT_PRODUCTS_DIR"), s.get("WRAPPER_NAME"), "Info.plist")))["CFBundleIdentifier"]
            self.assertEqual(ids, {"App": "org.other.app", "Ext": "org.other.app.Ext"})

    def test_actool_platform(self):
        for platform in ("iphonesimulator", "iphoneos"):
            with tempfile.TemporaryDirectory() as root:
                b = make_app_build(root, platform)
                t = b.targets["App"]
                s = b.settings(t)
                b.assets, b.storyboards = [os.path.join(root, "A.xcassets")], []
                b.compile_assets(t, s, os.path.join(root, "App.app"))
                cmd = b.cmds[0]
                self.assertEqual(cmd[cmd.index("--platform") + 1], platform)

    def test_actool_warnings_shown(self):
        # actool succeeds with a warning on stderr (AssetKit's) and one in its stdout warnings
        # section: both reach the build log's stderr, and nothing else of its output does
        with tempfile.TemporaryDirectory() as root:
            b = make_app_build(root, "iphoneos")
            del b.run  # the real run(): it shows output only when the command fails
            actool = os.path.join(b.devdir, "Platforms/iPhoneOS.platform/Developer/usr/bin/actool")
            os.makedirs(os.path.dirname(actool), exist_ok=True)
            write(actool, "#!/bin/sh\n"
                          "echo '/* com.apple.actool.document.warnings */'\n"
                          "echo '/src/A.xcassets:./Old.imageset: warning: skipped by the Linux actool: old'\n"
                          "echo '/src/app.icon: warning: icon.json: can'\\''t read the color \"cmyk:1,0,0,0\"' >&2\n"
                          "echo '/* com.apple.actool.compilation-results */'\n"
                          "echo '/out/Assets.car'\n")
            os.chmod(actool, 0o755)
            t = b.targets["App"]
            s = b.settings(t)
            b.assets, b.storyboards = [os.path.join(root, "A.xcassets")], []
            err = io.StringIO()
            with mock.patch.object(x, "VERBOSE", False), mock.patch.object(sys, "stderr", err), \
                    mock.patch.object(x, "log"):
                b.compile_assets(t, s, os.path.join(root, "App.app"))
            self.assertEqual(err.getvalue().splitlines(), [
                "/src/A.xcassets:./Old.imageset: warning: skipped by the Linux actool: old",
                '/src/app.icon: warning: icon.json: can\'t read the color "cmyk:1,0,0,0"',
            ])

    def test_swiftmodule_name(self):
        for platform, mod in (("iphonesimulator", "arm64-apple-ios-simulator.swiftmodule"),
                              ("iphoneos", "arm64-apple-ios.swiftmodule")):
            with tempfile.TemporaryDirectory() as root:
                b = make_app_build(root, platform)
                t = b.targets["Lib"]
                s = b.settings(t)
                b.steps = x.Steps(os.path.join(root, "steps.json"), "env")
                objdir = os.path.join(root, "objs")
                os.makedirs(objdir)
                with mock.patch.object(x, "log"):
                    b.compile_swift(t, s, [{"path": os.path.join(root, "a.swift")}], objdir)
                cmd = b.cmds[0]
                self.assertEqual(os.path.basename(cmd[cmd.index("-emit-module-path") + 1]), mod)
                self.assertEqual(cmd[cmd.index("-target") + 1].endswith("-simulator"), platform == "iphonesimulator")


class Ipconfig(unittest.TestCase):
    """The ipconfig stand-in that gives React Native's Debug builds their dev server host."""
    tool = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bin", "ipconfig")

    def run_tool(self, *args, host=None):
        env = {k: v for k, v in os.environ.items() if k != "APPLE_DEV_DEV_SERVER_HOST"}
        if host is not None:
            env["APPLE_DEV_DEV_SERVER_HOST"] = host
        return subprocess.run([sys.executable, self.tool] + list(args), env=env, capture_output=True, text=True)

    def test_host_override(self):
        r = self.run_tool("getifaddr", "en0", host="dev.example.net")
        self.assertEqual((r.returncode, r.stdout), (0, "dev.example.net\n"))

    def test_other_interfaces_fail(self):
        r = self.run_tool("getifaddr", "en1", host="dev.example.net")
        self.assertEqual((r.returncode, r.stdout), (1, ""))

    def test_usage(self):
        self.assertNotEqual(self.run_tool("ifcount").returncode, 0)

    def test_default_route(self):
        # With a default route: an IPv4 address. Without one (as in a build sandbox): nothing, exit 1.
        r = self.run_tool("getifaddr", "en0")
        if r.stdout:
            self.assertEqual(r.returncode, 0)
            ipaddress.IPv4Address(r.stdout.strip())
        else:
            self.assertEqual(r.returncode, 1)

    def test_no_route(self):
        unshare = shutil.which("unshare")
        if not unshare or subprocess.run([unshare, "-rn", "true"], capture_output=True).returncode != 0:
            self.skipTest("no unshare -rn here")
        env = {k: v for k, v in os.environ.items() if k != "APPLE_DEV_DEV_SERVER_HOST"}
        r = subprocess.run([unshare, "-rn", sys.executable, self.tool, "getifaddr", "en0"],
                           env=env, capture_output=True, text=True)
        self.assertEqual((r.returncode, r.stdout), (1, ""))


class Steps(unittest.TestCase):
    """Up-to-date checks: rerun on a new command, a missing output or new input content."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = self.tmp.name
        self.src, self.out = os.path.join(self.d, "a.c"), os.path.join(self.d, "a.o")
        write(self.src, "int a;\n")
        write(self.out, "obj")
        self.db = os.path.join(self.d, "steps.json")

    def tearDown(self):
        self.tmp.cleanup()

    def steps(self, env="tools"):
        return x.Steps(self.db, env)

    def recorded(self, cmd=("cc", "a.c")):
        s = self.steps()
        s.record(self.out, cmd, [self.src], time_ns_later(), [self.out])
        s.save()

    def test_unchanged(self):
        self.recorded()
        self.assertTrue(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_same_content_rewritten(self):
        self.recorded()
        write(self.src, "int a;\n")
        os.utime(self.src, ns=(1, 1))
        self.assertTrue(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_rerun(self):
        self.recorded()
        self.assertFalse(self.steps().fresh(self.out, ("cc", "-O2", "a.c"), [self.out]))
        self.assertFalse(self.steps("new tools").fresh(self.out, ("cc", "a.c"), [self.out]))
        self.assertFalse(self.steps().fresh(self.out, ("cc", "a.c"), [self.out, self.out + ".d"]))
        write(self.src, "int b;\n")
        self.assertFalse(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))
        os.remove(self.src)
        self.assertFalse(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_input_changed_during_step(self):
        s = self.steps()
        s.record(self.out, ("cc",), [self.src], 0, [self.out])  # the input is newer than the step
        self.assertFalse(s.fresh(self.out, ("cc",), [self.out]))

    def test_input_changed_just_before_step(self):
        # written within the margin before the step's start: it may have been written after
        # the start with an earlier mtime, so it is not trusted
        t = time.time_ns() - 10**9 + 123  # an mtime as a file system with ns timestamps gives
        os.utime(self.src, ns=(t, t))
        s = self.steps()
        s.record(self.out, ("cc",), [self.src], t + 5 * 10**6, [self.out])
        self.assertFalse(s.fresh(self.out, ("cc",), [self.out]))
        # unless this build wrote it (another step's output): nothing else writes those
        s = x.Steps(self.db, "tools", ours={self.src})
        s.record(self.out, ("cc",), [self.src], t + 5 * 10**6, [self.out])
        self.assertTrue(s.fresh(self.out, ("cc",), [self.out]))
        # a moment later is past the margin
        s = self.steps()
        s.record(self.out, ("cc",), [self.src], t + 10**8, [self.out])
        self.assertTrue(s.fresh(self.out, ("cc",), [self.out]))
        # but not with whole-second timestamps (a coarse file system: FAT dates in 2 s steps)
        t = (time.time_ns() // 10**9 - 5) * 10**9
        os.utime(self.src, ns=(t, t))
        s.record(self.out, ("cc",), [self.src], t + 10**9, [self.out])
        self.assertFalse(s.fresh(self.out, ("cc",), [self.out]))

    def test_mtime_margin(self):
        lag = x.CLOCK_LAG_NS
        self.assertEqual(x.mtime_margin(1000000000123456789), lag + 2)
        self.assertEqual(x.mtime_margin(1000000000120000000), lag + 2 * 10**7)  # exFAT: 10 ms
        self.assertEqual(x.mtime_margin(1000000000000000000), lag + 2 * 10**9)  # whole seconds
        self.assertEqual(x.mtime_margin(0), lag + 2 * 10**9)

    def test_declared_output_never_written(self):
        gone = os.path.join(self.d, "never.txt")
        s = self.steps()
        s.record("script", ("sh",), [self.src], time_ns_later(), [self.out, gone])
        self.assertFalse(s.fresh("script", ("sh",), [self.out, gone]))

    def test_missing_input_and_directory(self):
        s = self.steps()
        s.record(self.out, ("cc",), [os.path.join(self.d, "gone.h"), self.d], time_ns_later(), [self.out])
        self.assertFalse(s.fresh(self.out, ("cc",), [self.out]))

    def test_forget(self):
        self.recorded()
        s = self.steps()
        s.forget(self.out)
        self.assertFalse(s.fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_forget_on_disk_before_save(self):
        # a build killed while the step runs: the next one reads the record without it
        self.recorded()
        self.steps().forget(self.out)
        self.assertFalse(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))
        s = self.steps()
        s.record(self.out, ("cc", "a.c"), [self.src], time_ns_later(), [self.out])
        s.save()
        self.assertFalse(os.path.exists(self.db + ".forget"))
        self.assertTrue(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_output_written_after_record(self):
        # the step ran again but its new record was lost: the output is not the recorded one
        self.recorded()
        tmp = self.out + ".tmp"
        write(tmp, "obj")
        st = os.stat(self.out)
        os.utime(tmp, ns=(st.st_atime_ns, st.st_mtime_ns))
        os.replace(tmp, self.out)  # same bytes and mtime, new inode
        self.assertFalse(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))
        self.recorded()
        write(self.out, "objv2")
        self.assertFalse(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_old_record_without_outputs(self):
        self.recorded()
        db = json.loads(read(self.db))
        del db[self.out]["out"]
        write(self.db, json.dumps(db))
        self.assertFalse(self.steps().fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_rehashed_input_trusted_after(self):
        # an input touched with the same content is hashed once, then trusted by mtime
        self.recorded()
        time.sleep(0.05)
        t = time.time_ns() - 10**7  # after the record
        os.utime(self.src, ns=(t, t))
        s = self.steps()
        with mock.patch.object(x, "RACY_NS", 0):
            self.assertTrue(s.fresh(self.out, ("cc", "a.c"), [self.out]))
            with mock.patch.object(x, "file_digest", side_effect=AssertionError("rehashed")):
                self.assertTrue(s.fresh(self.out, ("cc", "a.c"), [self.out]))

    def test_skip_sdk(self):
        sdk = os.path.join(self.d, "sdk")
        os.mkdir(sdk)
        h = os.path.join(sdk, "UIKit.h")
        write(h, "x")
        s = self.steps()
        s.record(self.out, ("cc",), [self.src, h], time_ns_later(), [self.out], skip=(sdk + "/",))
        self.assertEqual(list(s.db[self.out]["in"]), [self.src])

    def test_forget_marks_files_only(self):
        s = self.steps()
        s.forget(self.out, "script:/t/Script-1.sh", outputs=[self.src])
        self.assertEqual(s.ours, {self.out, self.src})

    def test_prune_keeps_outputs_of_this_build(self):
        # a step renamed (its key changed, not its output): the old record goes, the file stays
        s = self.steps()
        s.record("old-name", ("sh",), [], time_ns_later(), [self.out])
        s.save()
        s = self.steps()
        s.record("new-name", ("sh", "-x"), [], time_ns_later(), [self.out])
        self.assertEqual(s.prune(), [])
        self.assertEqual(list(s.db), ["new-name"])

    def test_prune(self):
        self.recorded()
        s = self.steps()
        s.record("b.o", ("cc", "b.c"), [], time_ns_later(), ["b.o"])
        s.save()
        s = self.steps()
        self.assertTrue(s.fresh(self.out, ("cc", "a.c"), [self.out]))
        self.assertEqual(s.prune(), ["b.o"])
        self.assertEqual(list(s.db), [self.out])

    def test_remove_objects(self):
        objs = os.path.join(self.d, "obj")
        os.mkdir(objs)
        files = [os.path.join(objs, f) for f in ("b.o", "b.o.d", "b.d", "b.swiftdeps", "keep.txt")]
        for f in files:
            write(f, "")
        x.remove_objects([files[0], files[4], self.out], objs)
        self.assertEqual(os.listdir(objs), ["keep.txt"])
        self.assertTrue(os.path.exists(self.out))  # not in that directory

    def test_clean(self):
        self.recorded()
        self.steps().forget("other")
        s = x.Steps(self.db, "tools", clean=True)
        self.assertFalse(s.fresh(self.out, ("cc", "a.c"), [self.out]))
        self.assertFalse(os.path.exists(self.db) or os.path.exists(self.db + ".forget"))


def time_ns_later():
    """A step's start well after the files written now (past the timestamp margin)."""
    return x.RACY_NS + time.time_ns() + 10**9


class DepFiles(unittest.TestCase):
    def test_clang(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "a.o.d")
            write(p, "/o/a.o: /s/a.m /s/My\\ Dir/b.h \\\n  /s/c$$.h\n")
            self.assertEqual(x.read_depfile(p), ["/s/a.m", "/s/My Dir/b.h", "/s/c$.h"])
            self.assertIsNone(x.read_depfile(os.path.join(d, "none.d")))

    def test_swift_rules(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "a.d")
            write(p, "/o/a.o : /s/a.swift /m/Foo.swiftmodule\n/o/a.swiftdeps : /s/a.swift /h/x.h\n")
            self.assertEqual(x.read_depfile(p), ["/s/a.swift", "/m/Foo.swiftmodule", "/s/a.swift", "/h/x.h"])

    def test_dependency_info(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "dep.dat")
            os.mkdir(os.path.join(d, "lib"))
            write(os.path.join(d, "lib", "libC.a"), "!<arch>\n")
            # lld lists archive members (b.o of libB.a) by bare name, and inputs given by a
            # relative path as given
            write(p, b"\x00lld\x00\x10/o/a.o\x00\x11/missing.a\x00\x10/l/libB.a\x00\x10b.o\x00"
                     b"\x10lib/libC.a\x00\x40/app/App\x00")
            self.assertEqual(x.read_dependency_info(p, d), ["/o/a.o", "/l/libB.a", os.path.join(d, "lib/libC.a")])
            self.assertIsNone(x.read_dependency_info(os.path.join(d, "none.dat"), d))

    def test_xcode_bool(self):
        for v, want in (("0", False), ("1", True), (None, False), ("", False), (True, True), ("YES", True)):
            self.assertEqual(x.xcode_bool(v), want, v)

    def test_hmap_inputs(self):
        cmd = ["clang", "-iquote", "/t/gen.hmap", "-I/t/own.hmap", "-Xcc", "-I/t/all.hmap", "-I/inc"]
        self.assertEqual(x.hmap_inputs(cmd), ["/t/gen.hmap", "/t/own.hmap", "/t/all.hmap"])


class Signals(unittest.TestCase):
    def test_ignored_signal_stays_ignored(self):
        # nohup: SIGHUP ignored before the build starts
        old = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGHUP)}
        try:
            signal.signal(signal.SIGHUP, signal.SIG_IGN)
            signal.signal(signal.SIGTERM, signal.SIG_DFL)
            x.stop_on_signals()
            self.assertIs(signal.getsignal(signal.SIGHUP), signal.SIG_IGN)
            self.assertTrue(callable(signal.getsignal(signal.SIGTERM)))
            with self.assertRaises(SystemExit):
                signal.raise_signal(signal.SIGTERM)
        finally:
            for sig, h in old.items():
                signal.signal(sig, h)


class Hermesc(unittest.TestCase):
    """A pod's macOS hermesc is swapped for the npm Linux build of the same version, and the
    swap is checked again on every build."""

    MACHO = b"\xcf\xfa\xed\xfe" + b"\0" * 60

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.project(os.path.join(self.tmp.name, "app"))
        os.makedirs(os.path.dirname(self.hc))
        write(self.hc, self.MACHO)
        os.makedirs(os.path.dirname(self.lin))
        write(self.lin, "#!/bin/sh\n")
        write(os.path.join(self.pods, "Manifest.lock"), "  - hermes-engine (0.80.0):\n")
        self.version("0.80.0")

    def tearDown(self):
        self.tmp.cleanup()

    def project(self, root):
        self.ws = os.path.join(root, "ios")
        self.pods = os.path.join(self.ws, "Pods")
        self.hc = os.path.join(self.pods, "hermes-engine/destroot/bin/hermesc")
        self.npm = os.path.join(root, "node_modules/hermes-compiler")
        self.lin = os.path.join(self.npm, "hermesc/linux64-bin/hermesc")

    def version(self, v):
        write(os.path.join(self.npm, "package.json"), json.dumps({"version": v}))

    def swap(self, rn_path=None):
        b = x.Build.__new__(x.Build)
        b.ws = self.ws
        s = x.Settings({})
        s.layer_dict({"PODS_ROOT": self.pods})
        if rn_path:
            s.layer_dict({"REACT_NATIVE_PATH": rn_path})
        with mock.patch.object(x, "log"):
            b.linux_host_tools(s)

    def assertSwapped(self):
        self.assertEqual(os.readlink(self.hc), self.lin)
        self.assertTrue(os.path.exists(self.hc))
        self.assertEqual(read(self.hc + ".macos"), self.MACHO)

    def test_swap(self):
        self.swap()
        self.assertSwapped()
        self.swap()
        self.assertSwapped()

    def test_interrupted_swap(self):
        # stopped (Ctrl-C, or a signal raising SystemExit) while swapping: the next build swaps
        with mock.patch.object(x.os, "symlink", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.swap()
        self.swap()
        self.assertSwapped()

    def test_isolated_node_modules(self):
        # bun and pnpm: react-native's dependencies sit next to its real directory
        store = os.path.join(self.tmp.name, "app/node_modules/.bun/react-native@1/node_modules")
        rn = os.path.join(store, "react-native")
        os.makedirs(rn)
        shutil.move(self.npm, os.path.join(store, "hermes-compiler"))
        os.symlink(rn, os.path.join(self.tmp.name, "app/node_modules/react-native"))
        self.lin = os.path.join(store, "hermes-compiler/hermesc/linux64-bin/hermesc")
        self.swap(rn_path="../node_modules/react-native")
        self.assertSwapped()

    def test_moved_project(self):
        # the link is absolute: after the project moves it dangles until the next build
        self.swap()
        os.rename(os.path.join(self.tmp.name, "app"), os.path.join(self.tmp.name, "moved"))
        self.project(os.path.join(self.tmp.name, "moved"))
        self.assertFalse(os.path.exists(self.hc))
        self.swap()
        self.assertSwapped()

    def test_version_drift(self):
        # npm hermes-compiler upgraded without a new hermes-engine pod
        self.swap()
        self.version("0.81.0")
        with self.assertRaises(SystemExit):
            self.swap()
        self.version("0.80.0")
        self.swap()
        self.assertSwapped()


class HermesCliPath(unittest.TestCase):
    """React Native 0.88's pods set HERMES_CLI_PATH to the macOS hermesc of the npm
    hermes-compiler package; script phases get the Linux build from the same package."""

    MACHO = b"\xcf\xfa\xed\xfe" + b"\0" * 60
    FAT = b"\xca\xfe\xba\xbe\0\0\0\x02" + b"\0" * 56

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.npm = os.path.join(self.root, "node_modules/.bun/hermes-compiler@1.0/node_modules/hermes-compiler")
        self.mac = os.path.join(self.npm, "hermesc/osx-bin/hermesc")
        self.lin = os.path.join(self.npm, "hermesc/linux64-bin/hermesc")
        self.pods = os.path.join(self.root, "src/Pods")
        os.makedirs(self.pods)
        os.makedirs(os.path.dirname(self.mac))
        write(self.mac, self.MACHO)
        os.makedirs(os.path.dirname(self.lin))
        write(self.lin, '#!/bin/sh\necho "linux hermesc $*" >> "$SRCROOT/hermesc-runs"\n')
        os.chmod(self.lin, 0o755)
        # as the Pods xcconfig writes it: relative to PODS_ROOT, through ..
        self.setting = "$(PODS_ROOT)/../../node_modules/.bun/hermes-compiler@1.0/node_modules/hermes-compiler/hermesc/osx-bin/hermesc"

    def tearDown(self):
        self.tmp.cleanup()

    def env(self, value):
        b = make_build(self.root, {}, [])
        s = x.Settings({})
        s.layer_dict({"PODS_ROOT": self.pods, "HERMES_CLI_PATH": value})
        with mock.patch.object(x, "log") as log:
            env = b.script_env(None, s)
        return env, log

    def test_macos_hermesc_maps_to_the_linux_build(self):
        env, _ = self.env(self.setting)
        self.assertEqual(os.path.realpath(env["HERMES_CLI_PATH"]), os.path.realpath(self.lin))

    def test_universal_macos_hermesc(self):
        write(self.mac, self.FAT)
        env, _ = self.env(self.setting)
        self.assertEqual(os.path.realpath(env["HERMES_CLI_PATH"]), os.path.realpath(self.lin))

    def test_a_linux_hermesc_is_left_alone(self):
        env, log = self.env(self.lin)
        self.assertEqual(env["HERMES_CLI_PATH"], self.lin)
        log.assert_not_called()

    def test_another_macos_binary_is_left_alone_with_a_warning(self):
        os.remove(self.lin)
        env, log = self.env(self.setting)
        self.assertEqual(os.path.realpath(env["HERMES_CLI_PATH"]), os.path.realpath(self.mac))
        self.assertIn("HERMES_CLI_PATH", " ".join(str(c) for c in log.call_args_list))

    def test_a_missing_file_is_left_alone(self):
        env, log = self.env("/nonexistent/hermesc/osx-bin/hermesc")
        self.assertEqual(env["HERMES_CLI_PATH"], "/nonexistent/hermesc/osx-bin/hermesc")
        log.assert_not_called()

    def test_script_phase_runs_the_linux_hermesc(self):
        phases = [{"isa": "PBXShellScriptBuildPhase", "name": "Bundle", "shell": "/bin/sh",
                   "script": '"$HERMES_CLI_PATH" -emit-binary\n'}]
        b = make_build(self.root, {"PODS_ROOT": self.pods, "HERMES_CLI_PATH": self.setting}, [], phases)
        with mock.patch.object(x, "log"):
            b.build_target("Lib")
        self.assertEqual(read(os.path.join(self.root, "src/hermesc-runs")), b"linux hermesc -emit-binary\n")


def make_build(root, settings, sources, phases=(), clean=False, platform="iphoneos"):
    """A Build of one static library target, Lib, in root (src/, build/), as main() makes
    one from a workspace, without the project reader or the iOS SDK."""
    src = os.path.join(root, "src")
    b = x.Build.__new__(x.Build)
    b.a = types.SimpleNamespace(clean=clean, bundle_id=None)
    b.config, b.clean = "Debug", clean
    b.devdir = os.path.join(root, "Developer")
    b.xcode = xv.XcodeVersion("27.2", "27B52")
    b.platform = platform
    b.platform_dir = os.path.join(b.devdir, "Platforms/%s.platform" % x.PLATFORMS[platform])
    b.sdkroot = os.path.join(b.devdir, "SDKs", "%s27.0.sdk" % x.PLATFORMS[platform])
    os.makedirs(b.sdkroot, exist_ok=True)
    b.toolchain = os.path.join(b.devdir, "Toolchains/XcodeDefault.xctoolchain")
    b.toolchain_include = os.path.join(b.toolchain, "usr/include")
    b.derived = os.path.join(root, "build")
    b.build_dir = os.path.join(b.derived, "Build/Products")
    b.obj_root = os.path.join(b.derived, "Build/Intermediates.noindex")
    b.module_cache = os.path.join(b.derived, "ModuleCache.noindex")
    b.step_env = "test tools"
    b.skip = (os.path.join(b.devdir, ""),)
    proj = {"name": "P", "path": os.path.join(src, "P.xcodeproj"), "srcroot": src,
            "project": {"settings": {}}, "header_refs": [], "targets": []}
    t = {"name": "Lib", "type": "com.apple.product-type.library.static", "project": proj, "deps": [],
         "headers": [], "config": {"settings": dict(settings)},
         "phases": list(phases) + [{"isa": "PBXSourcesBuildPhase",
                                    "files": [{"path": os.path.join(src, f)} for f in sources]}]}
    b.ws = src
    b.ours = set()
    b.projects, b.targets, b.all_headers = [proj], {"Lib": t}, {}
    return b


class ScriptPhases(unittest.TestCase):
    """Script phases through the record, without a compiler: each phase has its own record."""

    def test_same_name(self):
        # unnamed phases (or phases with the same name) are up to date on their own
        with tempfile.TemporaryDirectory() as root:
            src = os.path.join(root, "src")
            os.makedirs(src)
            write(os.path.join(src, "in.txt"), "x")
            t = time.time_ns() - 5 * 10**9
            os.utime(os.path.join(src, "in.txt"), ns=(t, t))
            phases = [{"isa": "PBXShellScriptBuildPhase", "name": None, "shell": "/bin/sh",
                       "inputs": ["$(SRCROOT)/in.txt"], "outputs": ["$(DERIVED_FILE_DIR)/out%d.txt" % n],
                       "script": 'echo %d >> runs\necho %d > "$DERIVED_FILE_DIR/out%d.txt"\n' % (n, n, n)}
                      for n in (1, 2)]
            for _ in range(3):
                b = make_build(root, {}, [], phases)
                with mock.patch.object(x, "log"):
                    b.build_target("Lib")
            self.assertEqual(read(os.path.join(src, "runs")).split(), [b"1", b"2"])


@unittest.skipUnless(shutil.which("clang") and shutil.which("llvm-ar"), "needs clang and llvm-ar on PATH")
class Incremental(unittest.TestCase):
    """Builds with clang through the real compile, archive and record steps (arm64 objects,
    no SDK headers): a step is redone exactly when its inputs changed."""

    SETTINGS = {"HEADER_SEARCH_PATHS": "$(SRCROOT)/include", "GCC_PREPROCESSOR_DEFINITIONS": "VALUE=1",
                "OTHER_CFLAGS": "-isystem $(SRCROOT)/pods/Pod"}

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.src = os.path.join(self.root, "src")
        for d in ("include", "pods/Pod"):
            os.makedirs(os.path.join(self.src, d))
        self.put("include/a.h", "#define A 1\n")
        self.put("pods/Pod/pod.h", "#define POD 1\n")  # on an -isystem path
        self.put("a.c", '#include "a.h"\n#include <pod.h>\nint a(void) { return A + POD; }\n')
        self.put("b.c", "int b(void) { return VALUE; }\n")
        self.settings = dict(self.SETTINGS)
        self.sources = ["a.c", "b.c"]
        self.phases = []

    def tearDown(self):
        self.tmp.cleanup()

    def put(self, rel, text):
        """An edit made a while before the next build (one just before it may be redone)."""
        p = os.path.join(self.src, rel)
        write(p, text)
        t = time.time_ns() - 2 * x.RACY_NS
        os.utime(p, ns=(t, t))

    def build(self, clean=False):
        """Builds; returns the objects that were compiled (by name)."""
        before = {o: x.output_sig(self.obj(o)) for o in ("a.o", "b.o")}
        b = make_build(self.root, self.settings, self.sources, self.phases, clean)
        with mock.patch.object(x, "log"):
            b.build_target("Lib")
        return sorted(o for o in before if os.path.exists(self.obj(o)) and x.output_sig(self.obj(o)) != before[o])

    def temp(self, name):
        return os.path.join(self.root, "build/Build/Intermediates.noindex/P.build/Debug-iphoneos/Lib.build", name)

    def obj(self, name):
        return self.temp(os.path.join("Objects-normal/arm64", name))

    def lib(self):
        return os.path.join(self.root, "build/Build/Products/Debug-iphoneos/libLib.a")

    def members(self):
        return subprocess.run(["llvm-ar", "t", self.lib()], capture_output=True, text=True, check=True).stdout.split()

    def test_edit_then_build_at_once(self):
        # an edit made a moment before the build (not backdated) is compiled once, not again
        # by the next build
        self.build()
        write(os.path.join(self.src, "include/a.h"), "#define A 2\n")
        time.sleep(0.1)
        self.assertEqual(self.build(), ["a.o"])
        self.assertEqual(self.build(), [])

    def test_nothing_changed(self):
        self.assertEqual(self.build(), ["a.o", "b.o"])
        lib = x.output_sig(self.lib())
        self.assertEqual(self.build(), [])
        self.assertEqual(self.members(), ["a.o", "b.o"])
        # the archive read objects written just before it: this build's own, so trusted
        self.assertEqual(x.output_sig(self.lib()), lib)

    def test_header_edit(self):
        self.build()
        self.put("include/a.h", "#define A 2\n")
        self.assertEqual(self.build(), ["a.o"])
        self.put("include/a.h", "#define A 2\n")  # same content, new mtime
        self.assertEqual(self.build(), [])

    def test_isystem_header_edit(self):
        self.build()
        self.put("pods/Pod/pod.h", "#define POD 2\n")
        self.assertEqual(self.build(), ["a.o"])

    def test_define_and_flag_change(self):
        self.build()
        self.settings["GCC_PREPROCESSOR_DEFINITIONS"] = "VALUE=2"
        self.assertEqual(self.build(), ["a.o", "b.o"])
        self.settings["GCC_OPTIMIZATION_LEVEL"] = "0"
        self.assertEqual(self.build(), ["a.o", "b.o"])

    def test_clean(self):
        self.build()
        self.assertEqual(self.build(clean=True), ["a.o", "b.o"])

    def test_deleted_source(self):
        self.build()
        os.remove(os.path.join(self.src, "b.c"))
        self.sources = ["a.c"]
        self.assertEqual(self.build(), [])
        self.assertEqual(self.members(), ["a.o"])
        self.assertFalse(os.path.exists(self.obj("b.o")) or os.path.exists(self.obj("b.o.d")))
        steps = json.loads(read(self.temp("xcbuild-steps.json")))
        self.assertNotIn(self.obj("b.o"), steps)

    def killed_after_compile(self):
        """The header goes v1 -> v2, a build compiles a.o and is killed before it saves its
        record, the header goes back to v1. Returns (a clean build's a.o, the next build's)."""
        self.build()
        clean_v1 = read(self.obj("a.o"))
        self.put("include/a.h", "#define A 2\n")
        here = os.path.dirname(os.path.abspath(__file__))
        code = ("import os, sys, json; sys.path.insert(0, %r); import xcbuild as x, test_xcbuild as T\n"
                "x.Build.archive = lambda *a: os._exit(9)\n"  # killed between compile and save
                "b = T.make_build(*json.loads(sys.argv[1]))\n"
                "b.build_target('Lib')\n" % here)
        r = subprocess.run([sys.executable, "-c", code, json.dumps([self.root, self.settings, self.sources])],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 9, r.stdout + r.stderr)
        self.assertNotEqual(read(self.obj("a.o")), clean_v1)
        self.put("include/a.h", "#define A 1\n")
        return clean_v1

    def test_killed_build(self):
        clean_v1 = self.killed_after_compile()
        self.assertEqual(self.build(), ["a.o"])
        self.assertEqual(read(self.obj("a.o")), clean_v1)

    def test_killed_build_output_check_alone(self):
        clean_v1 = self.killed_after_compile()
        journal = self.temp("xcbuild-steps.json.forget")
        os.remove(journal)
        self.build()
        self.assertEqual(read(self.obj("a.o")), clean_v1)

    def test_killed_build_journal_alone(self):
        with mock.patch.object(x, "output_sig", lambda p: "same"):
            clean_v1 = self.killed_after_compile()
            self.build()
        self.assertEqual(read(self.obj("a.o")), clean_v1)

    def test_killed_build_unguarded(self):
        # the case both guard against: without them the stale object stays
        with mock.patch.object(x, "output_sig", lambda p: "same"):
            clean_v1 = self.killed_after_compile()
            os.remove(self.temp("xcbuild-steps.json.forget"))
            self.build()
        self.assertNotEqual(read(self.obj("a.o")), clean_v1)

    def test_script_output_not_written(self):
        # a declared output the script never writes: it runs every build, as in Xcode
        self.put("decl.txt", "declared")
        self.phases = [{"isa": "PBXShellScriptBuildPhase", "name": "Check", "shell": "/bin/sh",
                        "inputs": ["$(SRCROOT)/decl.txt"], "outputs": ["$(DERIVED_FILE_DIR)/never.txt"],
                        "script": "echo run >> runs\n"}]
        self.build()
        self.build()
        self.assertEqual(len(read(os.path.join(self.src, "runs")).splitlines()), 2)

    def test_script_dependency_file(self):
        runs = os.path.join(self.src, "runs")
        self.put("decl.txt", "declared")
        self.put("dep.txt", "listed in the dependency file")
        self.phases = [{"isa": "PBXShellScriptBuildPhase", "name": "Gen", "shell": "/bin/sh", "always": "0",
                        "inputs": ["$(SRCROOT)/decl.txt"], "outputs": ["$(DERIVED_FILE_DIR)/out.txt"],
                        "dependency_file": "$(DERIVED_FILE_DIR)/gen.d",
                        "script": 'echo run >> runs\ncp dep.txt "$DERIVED_FILE_DIR/out.txt"\n'
                                  'echo "$DERIVED_FILE_DIR/out.txt: dep.txt" > "$DERIVED_FILE_DIR/gen.d"\n'}]
        count = lambda: len(read(runs).splitlines())
        self.build()
        self.build()
        self.assertEqual(count(), 1)
        self.put("dep.txt", "changed")
        self.build()
        self.assertEqual(count(), 2)
        os.remove(self.temp("DerivedSources/gen.d"))
        self.build()
        self.assertEqual(count(), 3)
        self.phases[0]["always"] = "1"
        self.build()
        self.assertEqual(count(), 4)


if __name__ == "__main__":
    unittest.main(verbosity=1)
