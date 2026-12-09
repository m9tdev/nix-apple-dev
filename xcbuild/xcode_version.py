"""The Xcode version the stand-ins report (xcodebuild -version, XCODE_VERSION_*, DTXcode).

It is read from the SDK in use: the ios-sdk package keeps Xcode's version.plist next to
darwin.artifactbundle, so the reported version is always that of the Xcode.xip the SDK
was built from, with no copy to keep in step."""
import os, plistlib
from typing import NamedTuple

DEFAULT_DEVELOPER_DIR = os.path.expanduser("~/.swiftpm/swift-sdks/darwin.artifactbundle/Developer")


def developer_dir():
    """$DEVELOPER_DIR (build settings and script phases have it), else the registered SDK."""
    return os.environ.get("DEVELOPER_DIR") or DEFAULT_DEVELOPER_DIR


def plist_path(devdir):
    """<sdk>/version.plist for <sdk>/darwin.artifactbundle/Developer, through any links."""
    return os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(devdir))), "version.plist")


class XcodeVersion(NamedTuple):
    version: str  # "27.2" (CFBundleShortVersionString)
    build: str  # "27B52" (ProductBuildVersion)

    def _parts(self):
        n = [int(p) for p in self.version.split(".")[:3]]
        return (n + [0, 0])[:3]

    @property
    def major_number(self):
        """XCODE_VERSION_MAJOR: "2700" for 27.2."""
        return "%02d00" % self._parts()[0]

    @property
    def minor_number(self):
        """XCODE_VERSION_MINOR: "2720" for 27.2 and for 27.2.1."""
        major, minor, _ = self._parts()
        return "%02d%d0" % (major, minor)

    @property
    def actual_number(self):
        """XCODE_VERSION_ACTUAL and DTXcode: "2720" for 27.2, "2721" for 27.2.1."""
        return "%02d%d%d" % tuple(self._parts())


def read(devdir=None):
    """The Xcode version of the SDK at devdir (default: developer_dir())."""
    path = plist_path(devdir or developer_dir())
    try:
        with open(path, "rb") as f:
            p = plistlib.load(f)
        return XcodeVersion(p["CFBundleShortVersionString"], p["ProductBuildVersion"])
    except (OSError, KeyError, plistlib.InvalidFileException) as e:
        raise SystemExit("xcbuild: cannot read the Xcode version from %s (%s); the ios-sdk package"
                         " keeps it next to darwin.artifactbundle. Set up the SDK with"
                         " apple-dev-setup." % (path, e))
