#!/usr/bin/env python3
"""Sign a built iOS app for ad hoc distribution on Linux, as Xcode's ad hoc export does.

  apple-dev-adhoc-sign sign APP.app --p12-file KEY.p12 [--p12-password-file FILE]
      (--profiles-dir DIR | --profile BUNDLE_ID=FILE ...)
      (--entitlements BUNDLE_ID=FILE | --no-entitlements BUNDLE_ID) ...
      --output-dir DIR [--ipa-name NAME.ipa] [--ipa-url https://.../NAME.ipa] [--title TITLE]
  apple-dev-adhoc-sign fetch-profiles --bundle-id ID ... --out DIR [--p12-file KEY.p12 ...]
      [--entitlements BUNDLE_ID=FILE ...]
  apple-dev-adhoc-sign manifest APP.app|APP.ipa --ipa-url URL --out manifest.plist
  apple-dev-adhoc-sign show APP.app

Each app and extension is signed with its own target's entitlements (the .entitlements file
Xcode would use, `$(AppIdentifierPrefix)` and other build settings expanded), plus the identity
from its provisioning profile: application-identifier, team identifier, get-task-allow (false),
and aps-environment (production) when the target asks for push. An entitlement the profile does
not allow is refused, as is a wildcard where the profile does not allow any value. Keychain
access groups are the target's list, in its order: the first one is where the app's keychain
items go, so the profile's `TEAM.*` is never signed as is.

Signs innermost first (frameworks and dylibs, then extensions, then the app), embeds each
bundle's profile as embedded.mobileprovision, checks the result, and writes the signed .app,
an .ipa and (with --ipa-url) an itms-services manifest.plist. rcodesign does the signing.
"""
import argparse
import base64
import contextlib
import dataclasses
import datetime
import hashlib
import json
import os
import plistlib
import re
import secrets
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.serialization import pkcs7, pkcs12


class SignError(Exception):
    pass


def log(msg):
    print(f"adhoc-sign: {msg}", file=sys.stderr)


EPOCH = datetime.datetime(1970, 1, 1, tzinfo=datetime.timezone.utc)


def utcnow():
    return datetime.datetime.now(datetime.timezone.utc)


def aware(t):
    return t if t.tzinfo else t.replace(tzinfo=datetime.timezone.utc)


def serial_hex(cert):
    return format(cert.serial_number, "X")


# --- provisioning profiles -------------------------------------------------------------------

@dataclasses.dataclass
class Profile:
    raw: bytes
    path: str
    plist: dict

    @classmethod
    def from_bytes(cls, raw, path=""):
        # A profile is a CMS SignedData around an XML plist; the plist is stored as is.
        try:
            start, end = raw.index(b"<?xml"), raw.rindex(b"</plist>") + len(b"</plist>")
            d = plistlib.loads(raw[start:end])
        except (ValueError, plistlib.InvalidFileException) as e:
            raise SignError(f"{path or 'profile'}: not a provisioning profile ({e})") from None
        for key in ("Entitlements", "TeamIdentifier", "DeveloperCertificates", "ExpirationDate"):
            if key not in d:
                raise SignError(f"{path or 'profile'}: no {key} in the profile")
        return cls(raw, path, d)

    @classmethod
    def load(cls, path):
        with open(path, "rb") as f:
            return cls.from_bytes(f.read(), path)

    name = property(lambda self: self.plist.get("Name", "?"))
    uuid = property(lambda self: self.plist.get("UUID", "?"))
    team = property(lambda self: self.plist["TeamIdentifier"][0])
    app_id_prefix = property(lambda self: (self.plist.get("ApplicationIdentifierPrefix") or [self.team])[0])
    entitlements = property(lambda self: self.plist["Entitlements"])
    devices = property(lambda self: self.plist.get("ProvisionedDevices", []))
    expires = property(lambda self: aware(self.plist["ExpirationDate"]))
    certificates = property(lambda self: list(self.plist["DeveloperCertificates"]))

    @property
    def kind(self):
        if self.plist.get("ProvisionsAllDevices"):
            return "enterprise"
        if self.entitlements.get("get-task-allow"):
            return "development"
        return "ad-hoc" if self.devices else "app-store"

    def describe(self):
        return f"'{self.name}' ({self.uuid}, {len(self.devices)} devices, expires {self.expires:%Y-%m-%d})"


def cert_serials(ders):
    out = []
    for d in ders:
        try:
            out.append(serial_hex(x509.load_der_x509_certificate(d)))
        except ValueError:
            out.append("?")
    return out


def check_profile(profile, cert_der, bundle_id, now=None):
    """Refuse a profile that can't sign BUNDLE_ID for ad hoc distribution with this certificate."""
    where = profile.path or profile.name
    platforms = profile.plist.get("Platform", ["iOS"])
    if "iOS" not in platforms:
        raise SignError(f"{where}: a profile for {', '.join(platforms)}, not iOS")
    if profile.kind != "ad-hoc":
        raise SignError(f"{where}: a {profile.kind} profile, not an ad hoc one")
    if profile.expires <= (now or utcnow()):
        raise SignError(f"{where}: expired on {profile.expires:%Y-%m-%d}")
    if cert_der is not None and cert_der not in profile.certificates:
        serial = serial_hex(x509.load_der_x509_certificate(cert_der))
        raise SignError(f"{where}: the signing certificate {serial} is not in this profile "
                        f"(it names {', '.join(cert_serials(profile.certificates)) or 'none'})")
    app_id = f"{profile.app_id_prefix}.{bundle_id}"
    if not pattern_match(profile.entitlements.get("application-identifier", ""), app_id):
        raise SignError(f"{where}: made for {profile.entitlements.get('application-identifier')}, "
                        f"not for {bundle_id}")


# --- entitlements ----------------------------------------------------------------------------

IDENTITY = ("application-identifier", "com.apple.developer.team-identifier")
SETTING = re.compile(r"\$\(([A-Za-z0-9_]+)\)|\$\{([A-Za-z0-9_]+)\}")


def pattern_match(pattern, value):
    """Apple's profile patterns: a trailing `*` matches any rest, anything else matches exactly."""
    if not isinstance(pattern, str) or not isinstance(value, str):
        return pattern == value
    if pattern.endswith("*"):
        return value.startswith(pattern[:-1])
    return pattern == value


def expand(value, settings, key):
    if isinstance(value, str):
        def sub(m):
            name = m.group(1) or m.group(2)
            if name not in settings:
                raise SignError(f"{key}: unknown build setting $({name}) in '{value}'")
            return settings[name]
        return SETTING.sub(sub, value)
    if isinstance(value, list):
        return [expand(v, settings, key) for v in value]
    if isinstance(value, dict):
        return {k: expand(v, settings, key) for k, v in value.items()}
    return value


def has_wildcard(value):
    if isinstance(value, str):
        return "*" in value
    if isinstance(value, list):
        return any(has_wildcard(v) for v in value)
    if isinstance(value, dict):
        return any(has_wildcard(v) for v in value.values())
    return False


def allowed(value, granted):
    """Whether the profile's GRANTED value allows the signed VALUE."""
    if granted == "*":
        return True
    if isinstance(granted, bool):
        return value is False or value == granted
    if isinstance(granted, list):
        items = value if isinstance(value, list) else [value]
        return all(any(pattern_match(g, v) for g in granted) for v in items)
    if isinstance(granted, str):
        return isinstance(value, str) and pattern_match(granted, value)
    return value == granted


def merge_entitlements(target, profile, bundle_id, settings=None):
    """The entitlements to sign BUNDLE_ID with: TARGET's, checked against PROFILE, plus its identity."""
    granted = profile.entitlements
    prefix = profile.app_id_prefix
    app_id = f"{prefix}.{bundle_id}"
    if not pattern_match(granted.get("application-identifier", ""), app_id):
        raise SignError(f"the profile {profile.describe()} is for {granted.get('application-identifier')}, "
                        f"not {bundle_id}")
    env = {
        "AppIdentifierPrefix": f"{prefix}.",
        "TeamIdentifierPrefix": f"{profile.team}.",
        "DEVELOPMENT_TEAM": profile.team,
        "PRODUCT_BUNDLE_IDENTIFIER": bundle_id,
        **(settings or {}),
    }
    identity = {
        "application-identifier": app_id,
        "com.apple.developer.team-identifier": profile.team,
        "get-task-allow": bool(granted.get("get-task-allow", False)),
    }
    out = dict(identity)
    for key, raw in target.items():
        value = expand(raw, env, key)
        if key in IDENTITY:
            if value != identity[key]:
                raise SignError(f"{bundle_id}: {key} is '{value}' in the target, '{identity[key]}' in the profile")
            continue
        if key == "get-task-allow":
            continue  # the profile decides (false for ad hoc), as Xcode's export does
        if key not in granted:
            raise SignError(f"{bundle_id}: the profile {profile.describe()} does not allow {key}")
        if granted[key] != "*" and has_wildcard(value):
            raise SignError(f"{bundle_id}: {key} has a wildcard ({value}); sign the explicit values")
        if key == "aps-environment":
            out[key] = granted[key]  # production for ad hoc; the project says development
            continue
        if not allowed(value, granted[key]):
            raise SignError(f"{bundle_id}: {key} = {value} is not allowed by the profile "
                            f"{profile.describe()}, which allows {granted[key]}")
        out[key] = value
    return out


# --- the signing identity --------------------------------------------------------------------

@dataclasses.dataclass
class Identity:
    key: object
    cert: x509.Certificate
    chain: list
    password: bytes

    @property
    def cert_der(self):
        return self.cert.public_bytes(serialization.Encoding.DER)

    @contextlib.contextmanager
    def rcodesign_p12(self):
        """A copy of the .p12 that rcodesign can read (3DES; it can't read AES), encrypted with a
        one-time password (the real one never goes to disk), in a private temporary directory
        (in $XDG_RUNTIME_DIR, a tmpfs, when there is one), removed afterwards."""
        d = tempfile.mkdtemp(prefix="adhoc-sign-", dir=runtime_dir())
        try:
            os.chmod(d, 0o700)
            once = secrets.token_urlsafe(32).encode()
            enc = (serialization.PrivateFormat.PKCS12.encryption_builder().kdf_rounds(2048)
                   .key_cert_algorithm(pkcs12.PBES.PBESv1SHA1And3KeyTripleDESCBC).hmac_hash(hashes.SHA1())
                   .build(once))
            data = pkcs12.serialize_key_and_certificates(b"adhoc-sign", self.key, self.cert, self.chain or None, enc)
            p12, pw = os.path.join(d, "key.p12"), os.path.join(d, "password")
            for path, content in ((p12, data), (pw, once)):
                fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd, "wb") as f:
                    f.write(content)
            yield p12, pw
        finally:
            shutil.rmtree(d, ignore_errors=True)


def runtime_dir():
    d = os.environ.get("XDG_RUNTIME_DIR")
    if d and os.path.isdir(d) and os.access(d, os.W_OK | os.X_OK):
        return d
    return None


def load_p12(path, password_file=None, now=None):
    password = b""
    if password_file:
        with open(password_file, "rb") as f:
            password = f.read().rstrip(b"\r\n")  # as rcodesign reads it
    with open(path, "rb") as f:
        data = f.read()
    try:
        key, cert, chain = pkcs12.load_key_and_certificates(data, password or None)
    except ValueError:
        try:
            key, cert, chain = pkcs12.load_key_and_certificates(data, password)
        except ValueError as e:
            raise SignError(f"{path}: can't open it (wrong password?): {e}") from None
    if key is None or cert is None:
        raise SignError(f"{path}: needs a private key and its certificate")
    now = now or utcnow()
    if cert.not_valid_after_utc <= now:
        raise SignError(f"{path}: the certificate {serial_hex(cert)} expired on {cert.not_valid_after_utc:%Y-%m-%d}")
    if cert.not_valid_before_utc > now:
        raise SignError(f"{path}: the certificate {serial_hex(cert)} is not valid before "
                        f"{cert.not_valid_before_utc:%Y-%m-%d}")
    return Identity(key, cert, list(chain or []), password)


# --- the app's bundles -----------------------------------------------------------------------

NESTED = ("Frameworks", "PlugIns", "Extensions", "Watch", "AppClips")
CODE_SUFFIXES = (".framework", ".appex", ".app", ".dylib")


@dataclasses.dataclass
class Bundle:
    path: str  # absolute
    kind: str  # app, appex, framework, dylib
    bundle_id: str = ""
    executable: str = ""  # absolute path of the main Mach-O

    @property
    def needs_profile(self):
        return self.kind in ("app", "appex")


def read_info(bundle):
    p = os.path.join(bundle, "Info.plist")
    if not os.path.isfile(p):
        raise SignError(f"{bundle}: no Info.plist")
    with open(p, "rb") as f:
        return plistlib.load(f)


def discover(app):
    """The code in APP, innermost first: each bundle's frameworks and dylibs, its extensions
    (with what they contain) and nested apps, then the bundle itself."""
    out = []

    def visit(path, kind):
        if kind == "dylib":
            out.append(Bundle(path, "dylib", executable=path))
            return
        for sub in NESTED:
            d = os.path.join(path, sub)
            if not os.path.isdir(d) or os.path.islink(d):
                continue
            for name in sorted(os.listdir(d)):
                child = os.path.join(d, name)
                if os.path.islink(child) or not name.endswith(CODE_SUFFIXES):
                    continue
                if name.endswith(".dylib"):
                    if os.path.isfile(child):
                        visit(child, "dylib")
                elif os.path.isdir(child):
                    visit(child, name.rsplit(".", 1)[1])
        info = read_info(path)
        exe = info.get("CFBundleExecutable")
        if not exe or not os.path.isfile(os.path.join(path, exe)):
            raise SignError(f"{path}: no executable ({exe or 'CFBundleExecutable missing'})")
        out.append(Bundle(path, kind, info.get("CFBundleIdentifier", ""), os.path.join(path, exe)))

    visit(os.path.abspath(app), "app")
    return out


MACHO_MAGICS = {b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe"}


def is_macho(path):
    with open(path, "rb") as f:
        head = f.read(8)
    if head[:4] in MACHO_MAGICS:
        return True
    # universal binaries; a Java class file has the same magic but a large version number here
    return head[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf") and 0 < int.from_bytes(head[4:8], "big") < 20


def stray_code(app, bundles):
    """Mach-O files in APP that are not one of BUNDLES' executables: code outside the folders
    discover() reads (Frameworks, PlugIns, Extensions, Watch, AppClips). rcodesign signs it with
    the bundle around it or seals it as a file, but this tool does not plan or check it."""
    known = {os.path.realpath(b.executable) for b in bundles}
    out = []
    for p, dirs, files in os.walk(app):
        dirs[:] = sorted(d for d in dirs if d != "_CodeSignature")
        for name in sorted(files):
            f = os.path.join(p, name)
            if not os.path.islink(f) and os.path.realpath(f) not in known and is_macho(f):
                out.append(os.path.relpath(f, app))
    return out


def warn_stray_code(app, bundles):
    for rel in stray_code(app, bundles):
        log(f"warning: {rel}: Mach-O code outside {', '.join(NESTED)}; it is signed or sealed with the "
            f"bundle around it, but not checked here, and iOS may refuse to load it from there")


# --- reading a signature back (Mach-O code signature, no other tools) ------------------------

@dataclasses.dataclass
class Signature:
    identifier: str
    team: str
    entitlements: dict  # None without an entitlements blob
    ent_blob: bytes  # the blobs as sealed, with their 8-byte headers; None if absent
    der_blob: bytes
    cms_certs: list  # DER certificates in the CMS signature
    special_slots: dict  # slot number -> digest
    hash_name: str = "sha256"
    hash_size: int = 32

    @property
    def der_entitlements(self):
        return self.der_blob is not None

    @property
    def cms(self):
        return bool(self.cms_certs)


HASH_TYPES = {1: "sha1", 2: "sha256", 3: "sha256", 4: "sha384"}  # 3: sha256 truncated to 20 bytes
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CSMAGIC_EMBEDDED_ENTITLEMENTS = 0xFADE7171
CSMAGIC_EMBEDDED_DER_ENTITLEMENTS = 0xFADE7172
CSMAGIC_BLOBWRAPPER = 0xFADE0B01


def macho_slices(data):
    magic = struct.unpack(">I", data[:4])[0]
    if magic in (0xCAFEBABE, 0xCAFEBABF):
        n = struct.unpack(">I", data[4:8])[0]
        size = 20 if magic == 0xCAFEBABE else 32
        out = []
        for i in range(n):
            e = data[8 + i * size: 8 + (i + 1) * size]
            off, length = (struct.unpack(">5I", e)[2:4] if magic == 0xCAFEBABE else struct.unpack(">IIQQII", e)[2:4])
            out.append((off, length))
        return out
    return [(0, len(data))]


def read_signature(path):
    """The signature of the first slice of a Mach-O file (iOS binaries have one, arm64)."""
    with open(path, "rb") as f:
        data = f.read()
    off, length = macho_slices(data)[0]
    m = data[off: off + length]
    if struct.unpack("<I", m[:4])[0] != 0xFEEDFACF:
        raise SignError(f"{path}: not a 64-bit Mach-O file")
    ncmds = struct.unpack("<I", m[16:20])[0]
    p, sig = 32, None
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", m[p:p + 8])
        if cmd == 0x1D:  # LC_CODE_SIGNATURE
            dataoff, datasize = struct.unpack("<II", m[p + 8:p + 16])
            sig = m[dataoff:dataoff + datasize]
        p += size
    if sig is None:
        raise SignError(f"{path}: not signed")
    magic, _, count = struct.unpack(">III", sig[:12])
    if magic != CSMAGIC_EMBEDDED_SIGNATURE:
        raise SignError(f"{path}: no embedded signature")
    blobs = {}
    for i in range(count):
        slot, boff = struct.unpack(">II", sig[12 + i * 8: 20 + i * 8])
        bmagic, blen = struct.unpack(">II", sig[boff:boff + 8])
        blobs[slot] = (bmagic, sig[boff:boff + blen])

    def blob(slot, want):
        return blobs[slot][1] if slot in blobs and blobs[slot][0] == want else None

    ent_blob = blob(5, CSMAGIC_EMBEDDED_ENTITLEMENTS)
    ents = plistlib.loads(ent_blob[8:]) if ent_blob else None
    cd = blob(0, CSMAGIC_CODEDIRECTORY)
    if not cd:
        raise SignError(f"{path}: no code directory")
    version, _, hash_off, ident_off, n_special = struct.unpack(">IIIII", cd[8:28])
    hash_size = cd[36]
    ident = cd[ident_off:cd.index(b"\0", ident_off)].decode()
    team = ""
    if version >= 0x20200:
        team_off = struct.unpack(">I", cd[48:52])[0]
        if team_off:
            team = cd[team_off:cd.index(b"\0", team_off)].decode()
    hash_name = HASH_TYPES.get(cd[37])
    if not hash_name:
        raise SignError(f"{path}: unknown code directory hash type {cd[37]}")
    special = {n: cd[hash_off - n * hash_size: hash_off - (n - 1) * hash_size] for n in range(1, n_special + 1)}
    cms_certs = []
    cms = blob(0x10000, CSMAGIC_BLOBWRAPPER)
    if cms and len(cms) > 8:
        try:
            cms_certs = [c.public_bytes(serialization.Encoding.DER)
                         for c in pkcs7.load_der_pkcs7_certificates(cms[8:])]
        except ValueError as e:
            raise SignError(f"{path}: unreadable CMS signature ({e})") from None
    return Signature(ident, team, ents, ent_blob, blob(7, CSMAGIC_EMBEDDED_DER_ENTITLEMENTS), cms_certs, special,
                     hash_name, hash_size)


def _der_items(data):
    out, i = [], 0
    while i < len(data):
        tag, length = data[i], data[i + 1]
        i += 2
        if length & 0x80:
            n = length & 0x7F
            length = int.from_bytes(data[i:i + n], "big")
            i += n
        out.append((tag, data[i:i + length]))
        i += length
    return out


def _der_value(tag, body):
    if tag == 0x0C:  # UTF8String
        return body.decode()
    if tag == 0x01:  # BOOLEAN
        return body != b"\0"
    if tag == 0x02:  # INTEGER
        return int.from_bytes(body, "big", signed=True)
    if tag == 0x30:  # SEQUENCE: an array
        return [_der_value(*item) for item in _der_items(body)]
    if tag == 0xB0:  # [16] SET of (key, value) SEQUENCEs: a dictionary
        out = {}
        for _, pair in _der_items(body):
            (_, key), value = _der_items(pair)
            out[key.decode()] = _der_value(*value)
        return out
    raise ValueError(f"tag {tag:#x}")


def der_entitlements(blob):
    """The entitlements of a DER entitlements blob (header, then [APPLICATION 16] { 1, dict })."""
    try:
        (tag, body), = _der_items(blob[8:])
        version, value = _der_items(body)
        if tag != 0x70 or _der_value(*version) != 1:
            raise ValueError("not version 1")
        return _der_value(*value)
    except (ValueError, IndexError, UnicodeDecodeError) as e:
        raise SignError(f"unreadable DER entitlements ({e})") from None


def code_resources(bundle):
    p = os.path.join(bundle, "_CodeSignature", "CodeResources")
    if not os.path.isfile(p):
        raise SignError(f"{bundle}: no _CodeSignature/CodeResources")
    with open(p, "rb") as f:
        raw = f.read()
    return raw, plistlib.loads(raw)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.digest()


def verify_app(app, expected=None, team=None, cert_der=None, rcodesign=None):
    """Check a signed app, every bundle and dylib in it:
    - each file its parent's CodeResources lists has that hash (a nested bundle signed after its
      parent fails here), and the parent lists each nested executable and CodeResources;
    - the executable's code directory seals its Info.plist, CodeResources and entitlements blobs;
    - the XML and DER entitlements say the same (and, with EXPECTED, a map of bundle path to
      entitlements, what was planned); apps and extensions are signed as their bundle id;
    - all are signed for one team (TEAM, or the app's), with CERT_DER in their CMS signature;
    - with RCODESIGN, `rcodesign verify` passes for each executable (code page hashes, CMS).
    Returns {bundle path: Signature}."""
    app = os.path.abspath(app)
    bundles = discover(app)
    sigs = {b.path: read_signature(b.executable) for b in bundles}
    team = team or sigs[app].team
    parents = {}
    for b in bundles:
        above = [c.path for c in bundles if c.kind != "dylib" and b.path.startswith(c.path + os.sep)]
        if above:
            parents.setdefault(max(above, key=len), []).append(b)

    def sealed(slot, data, what):
        digest = sig.special_slots.get(slot)
        if not digest or digest != hashlib.new(sig.hash_name, data).digest()[:sig.hash_size]:
            raise SignError(f"{rel}: the signature does not seal its {what}")

    for b in bundles:
        sig = sigs[b.path]
        rel = os.path.relpath(b.path, app)
        if not sig.cms:
            raise SignError(f"{rel}: no certificate signature")
        if cert_der is not None and cert_der not in sig.cms_certs:
            raise SignError(f"{rel}: the signing certificate is not in its CMS signature")
        if sig.team != team:
            raise SignError(f"{rel}: signed for team '{sig.team}', the app for '{team}'")
        if b.kind != "dylib":
            with open(os.path.join(b.path, "Info.plist"), "rb") as f:
                sealed(1, f.read(), "Info.plist")
            raw, cr = code_resources(b.path)
            sealed(3, raw, "_CodeSignature/CodeResources")
            files = cr.get("files2", {})
            for name, entry in files.items():
                if not isinstance(entry, dict) or "hash2" not in entry:
                    continue
                f = os.path.join(b.path, name)
                where = os.path.normpath(os.path.join(rel, name))
                if not os.path.exists(f):
                    if entry.get("optional"):
                        continue
                    raise SignError(f"{where}: sealed but missing")
                if sha256_file(f) != entry["hash2"]:
                    raise SignError(f"{where}: changed after its parent bundle was signed")
            for child in parents.get(b.path, []):
                need = [child.executable] + ([] if child.kind == "dylib" else
                                             [os.path.join(child.path, "_CodeSignature", "CodeResources")])
                for f in need:
                    if os.path.relpath(f, b.path) not in files:
                        raise SignError(f"{os.path.relpath(f, app)}: not sealed by {rel}")
        if sig.ent_blob is not None:
            sealed(5, sig.ent_blob, "entitlements blob")
        if sig.der_blob is not None:
            sealed(7, sig.der_blob, "DER entitlements blob")
            if der_entitlements(sig.der_blob) != sig.entitlements:
                raise SignError(f"{rel}: the DER entitlements differ from the XML ones")
        elif sig.entitlements:
            raise SignError(f"{rel}: no DER entitlements (iOS 15 and later need them)")
        if b.needs_profile and sig.identifier != b.bundle_id:
            raise SignError(f"{rel}: signed as {sig.identifier}, its bundle id is {b.bundle_id}")
        if expected is not None and b.path in expected and sig.entitlements != expected[b.path]:
            raise SignError(f"{rel}: signed entitlements {sig.entitlements} differ from {expected[b.path]}")
        if rcodesign:
            r = subprocess.run([rcodesign, "verify", b.executable], capture_output=True, text=True, check=False)
            if r.returncode != 0:
                raise SignError(f"{os.path.relpath(b.executable, app)}: rcodesign verify failed:\n{r.stdout}{r.stderr}")
    return sigs


# --- signing ---------------------------------------------------------------------------------

def parse_map(items, what):
    out = {}
    for item in items or []:
        bid, sep, value = item.partition("=")
        if not sep or not bid or not value:
            raise SignError(f"{what}: expected BUNDLE_ID=FILE, got '{item}'")
        if bid in out:
            raise SignError(f"{what}: {bid} given twice")
        out[bid] = value
    return out


def read_plist(path):
    try:
        with open(path, "rb") as f:
            return plistlib.load(f)
    except (OSError, plistlib.InvalidFileException) as e:
        raise SignError(f"{path}: {e}") from None


def plan(app, identity, profiles, entitlements, no_entitlements, settings, now=None):
    """Everything checked before anything is signed: the bundles in signing order, each app and
    extension with its profile and merged entitlements."""
    bundles = discover(app)
    ids = [b.bundle_id for b in bundles if b.needs_profile]
    for want, what in ((profiles, "profile"), (entitlements, "entitlements")):
        for bid in want:
            if bid not in ids:
                raise SignError(f"a {what} for {bid}, but the app has no such bundle (it has {', '.join(ids)})")
    for bid in no_entitlements:
        if bid not in ids:
            raise SignError(f"--no-entitlements {bid}, but the app has no such bundle (it has {', '.join(ids)})")
        if bid in entitlements:
            raise SignError(f"{bid}: both --entitlements and --no-entitlements")
    steps, teams = [], set()
    for b in bundles:
        if not b.needs_profile:
            steps.append((b, None, None))
            continue
        if b.bundle_id not in profiles:
            raise SignError(f"no profile for {b.bundle_id} ({os.path.relpath(b.path, app)})")
        if b.bundle_id not in entitlements and b.bundle_id not in no_entitlements:
            raise SignError(f"no entitlements for {b.bundle_id}: give --entitlements {b.bundle_id}=FILE "
                            f"(the target's .entitlements), or --no-entitlements {b.bundle_id}")
        prof = Profile.load(profiles[b.bundle_id])
        check_profile(prof, identity.cert_der, b.bundle_id, now)
        target = read_plist(entitlements[b.bundle_id]) if b.bundle_id in entitlements else {}
        ents = merge_entitlements(target, prof, b.bundle_id, settings)
        teams.add(prof.team)
        steps.append((b, prof, ents))
    if len(teams) > 1:
        raise SignError(f"the profiles are from different teams: {', '.join(sorted(teams))}")
    return steps, teams.pop() if teams else None


def run(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if r.returncode != 0:
        raise SignError(f"{' '.join(cmd[:2])} {cmd[-1]} failed:\n{r.stdout}{r.stderr}")


def sign_bundles(steps, team, identity, rcodesign="rcodesign"):
    with identity.rcodesign_p12() as (p12, pw):
        for b, prof, ents in steps:
            cmd = [rcodesign, "sign", "--p12-file", p12, "--p12-password-file", pw, "--timestamp-url", "none"]
            if team:
                cmd += ["--team-name", team]
            if b.kind != "dylib":
                cmd += ["--shallow"]  # nested code is already signed; seal it, don't re-sign it
            if prof is not None:
                with open(os.path.join(b.path, "embedded.mobileprovision"), "wb") as f:
                    f.write(prof.raw)
                ent_path = os.path.join(os.path.dirname(p12), "entitlements.plist")
                with open(ent_path, "wb") as f:
                    plistlib.dump(ents, f)
                cmd += ["--entitlements-xml-file", ent_path]
            run(cmd + [b.path])
            log(f"signed {b.kind:9} {b.bundle_id or os.path.basename(b.path)}")


def make_writable(path):
    for p, dirs, files in os.walk(path):
        os.chmod(p, os.stat(p).st_mode | stat.S_IWUSR | stat.S_IXUSR)
        for f in files:
            fp = os.path.join(p, f)
            if not os.path.islink(fp):
                os.chmod(fp, os.stat(fp).st_mode | stat.S_IWUSR)


ZIP_TIME = (1980, 1, 1, 0, 0, 0)


def write_ipa(app, ipa):
    """Payload/NAME.app, as Xcode zips it: modes and symlinks kept, a fixed time stamp."""
    tmp = ipa + ".part"
    base = os.path.dirname(app)
    try:
        with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as z:
            def add_dir(rel):
                zi = zipfile.ZipInfo(f"Payload/{rel}/", ZIP_TIME)
                zi.create_system = 3
                zi.external_attr = (stat.S_IFDIR | 0o755) << 16 | 0x10
                z.writestr(zi, b"")

            z.writestr(zipfile.ZipInfo("Payload/", ZIP_TIME), b"")
            for p, dirs, files in os.walk(app):
                dirs.sort()
                rel_dir = os.path.relpath(p, base)
                add_dir(rel_dir)
                for name in sorted(files) + sorted(d for d in dirs if os.path.islink(os.path.join(p, d))):
                    fp = os.path.join(p, name)
                    zi = zipfile.ZipInfo(f"Payload/{rel_dir}/{name}", ZIP_TIME)
                    zi.create_system = 3
                    st = os.lstat(fp)
                    if stat.S_ISLNK(st.st_mode):
                        zi.external_attr = (stat.S_IFLNK | 0o755) << 16
                        z.writestr(zi, os.readlink(fp))
                    else:
                        zi.external_attr = (stat.S_IFREG | (0o755 if st.st_mode & 0o111 else 0o644)) << 16
                        zi.compress_type = zipfile.ZIP_DEFLATED
                        with open(fp, "rb") as f:
                            z.writestr(zi, f.read())
                dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(p, d))]
        os.replace(tmp, ipa)
    except BaseException:
        if os.path.exists(tmp):
            os.remove(tmp)
        raise


def manifest_plist(bundle_id, version, title, ipa_url, display_image=None, full_size_image=None):
    """The itms-services manifest that installs IPA_URL from a web page (iOS requires https)."""
    for url in filter(None, (ipa_url, display_image, full_size_image)):
        if urllib.parse.urlsplit(url).scheme != "https":
            raise SignError(f"{url}: iOS installs over https only")
    quote = lambda u: urllib.parse.quote(u, safe=":/?&=%#~+,;@!$'()*[]")  # noqa: E731
    assets = [{"kind": "software-package", "url": quote(ipa_url)}]
    if display_image:
        assets.append({"kind": "display-image", "url": quote(display_image)})
    if full_size_image:
        assets.append({"kind": "full-size-image", "url": quote(full_size_image)})
    return plistlib.dumps({"items": [{"assets": assets, "metadata": {
        "bundle-identifier": bundle_id, "bundle-version": version, "kind": "software", "title": title}}]})


def app_metadata(info):
    title = info.get("CFBundleDisplayName") or info.get("CFBundleName") or info.get("CFBundleExecutable")
    return info["CFBundleIdentifier"], str(info.get("CFBundleShortVersionString", "1.0")), title


def remove(path):
    if os.path.isdir(path) and not os.path.islink(path):
        make_writable(path)
        shutil.rmtree(path)
    elif os.path.lexists(path):
        os.remove(path)


def parse_settings(items):
    out = {}
    for item in items or []:
        name, sep, value = item.partition("=")
        if not sep or not name:
            raise SignError(f"--build-setting: expected NAME=VALUE, got '{item}'")
        out[name] = value
    return out


def sign(a):
    app = os.path.abspath(a.app.rstrip("/"))
    if not app.endswith(".app") or not os.path.isdir(app):
        raise SignError(f"{a.app}: not an .app directory")
    name = os.path.basename(app)
    out = os.path.abspath(a.output_dir)
    real_app, real_out = os.path.realpath(app), os.path.realpath(out)
    if real_out == os.path.dirname(real_app) or real_out == real_app or real_out.startswith(real_app + os.sep):
        raise SignError(f"the output directory {a.output_dir} is the app's own directory or inside the app; "
                        f"choose another one (the signed app would replace or change the input)")
    ipa_name = a.ipa_name or name[:-len(".app")] + ".ipa"
    for n in (ipa_name, a.manifest_name):
        if os.sep in n or n in (".", "..", name):
            raise SignError(f"'{n}': give a file name, not a path, and not the app's name")
    if a.ipa_url:  # a bad URL fails before signing
        manifest_plist("", "", "", a.ipa_url, a.display_image_url, a.full_size_image_url)
    identity = load_p12(a.p12_file, a.p12_password_file)
    profiles = parse_map(a.profile, "--profile")
    if a.profiles_dir:  # the directory's profiles for the app's bundles; --profile wins
        known = {b.bundle_id for b in discover(app) if b.needs_profile}
        for f in sorted(os.listdir(a.profiles_dir)):
            bid = f[:-len(".mobileprovision")]
            if f.endswith(".mobileprovision") and bid in known:
                profiles.setdefault(bid, os.path.join(a.profiles_dir, f))
    entitlements = parse_map(a.entitlements, "--entitlements")
    no_entitlements = set(a.no_entitlements or [])
    settings = parse_settings(a.build_setting)
    log(f"certificate {serial_hex(identity.cert)} "
        f"({identity.cert.subject.rfc4514_string()}, until {identity.cert.not_valid_after_utc:%Y-%m-%d})")

    # Everything is checked against the input before anything is written.
    plan(app, identity, profiles, entitlements, no_entitlements, settings)
    warn_stray_code(app, discover(app))

    # The outputs are made in a staging directory and moved in at the end. Earlier outputs of the
    # same names go first, so a failed run leaves none of them (no stale .ipa beside nothing).
    os.makedirs(out, exist_ok=True)
    targets = {"app": os.path.join(out, name), "ipa": os.path.join(out, ipa_name)}
    if a.ipa_url:
        targets["manifest"] = os.path.join(out, a.manifest_name)
    for path in (*targets.values(), os.path.join(out, a.manifest_name)):
        remove(path)
    stage = tempfile.mkdtemp(prefix=".adhoc-sign-", dir=out)
    try:
        signed = os.path.join(stage, name)
        shutil.copytree(app, signed, symlinks=True)
        make_writable(signed)
        steps, team = plan(signed, identity, profiles, entitlements, no_entitlements, settings)
        for b, prof, ents in steps:
            if prof is not None:
                log(f"{b.bundle_id}: profile {prof.describe()}")
        sign_bundles(steps, team, identity, a.rcodesign)
        sigs = verify_app(signed, {b.path: ents for b, _, ents in steps}, team, identity.cert_der, a.rcodesign)
        log(f"verified {len(sigs)} signed bundles")
        write_ipa(signed, os.path.join(stage, ipa_name))
        info = read_info(signed)
        bundle_id, version, title = app_metadata(info)
        if a.ipa_url:
            with open(os.path.join(stage, a.manifest_name), "wb") as f:
                f.write(manifest_plist(bundle_id, version, a.title or title, a.ipa_url,
                                       a.display_image_url, a.full_size_image_url))
        bundles = [{"path": os.path.relpath(b.path, signed), "bundle_id": b.bundle_id, "kind": b.kind,
                    "profile": prof and {"name": prof.name, "uuid": prof.uuid, "devices": len(prof.devices),
                                         "expires": prof.expires.isoformat()},
                    "entitlements": ents} for b, prof, ents in steps]
        for path in targets.values():
            os.replace(os.path.join(stage, os.path.basename(path)), path)
    finally:
        remove(stage)
    summary = {**targets, "bundle_id": bundle_id, "version": version, "build": str(info.get("CFBundleVersion", "")),
               "team": team, "certificate_serial": serial_hex(identity.cert), "bundles": bundles}
    log(f"wrote {targets['ipa']}" + (f" and {targets['manifest']}" if a.ipa_url else ""))
    if a.json:
        print(json.dumps(summary, indent=2, default=str))
    return 0


# --- App Store Connect (read-only) -----------------------------------------------------------

ASC_API = "https://api.appstoreconnect.apple.com"


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def asc_token(env):
    key_id, issuer = env.get("ASC_KEY_ID"), env.get("ASC_ISSUER_ID")
    if not key_id or not issuer:
        raise SignError("set ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (an App Store Connect API key)")
    path = env.get("ASC_KEY_PATH") or os.path.expanduser(f"~/.appstoreconnect/AuthKey_{key_id}.p8")
    with open(path, "rb") as f:
        key = serialization.load_pem_private_key(f.read(), password=None)
    now = int(time.time())
    header = b64url(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    claims = b64url(json.dumps({"iss": issuer, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}).encode())
    r, s = decode_dss_signature(key.sign(f"{header}.{claims}".encode(), ec.ECDSA(hashes.SHA256())))
    return f"{header}.{claims}.{b64url(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"


def asc_get(path, env=None):
    """GET one App Store Connect API path. This tool only reads: it has no other method."""
    req = urllib.request.Request(ASC_API + path, method="GET",
                                 headers={"Authorization": f"Bearer {asc_token(env or os.environ)}"})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as e:
        raise SignError(f"GET {path}: HTTP {e.code} {e.read().decode(errors='replace')[:500]}") from None


def select_profile(candidates, bundle_id, cert_der=None, entitlements=None, now=None):
    """The best ad hoc profile for BUNDLE_ID among CANDIDATES: it names the certificate (if given),
    allows ENTITLEMENTS (if given), then has the most devices, then expires last, then is the newest."""
    fit, rejected = [], []
    for p in candidates:
        try:
            check_profile(p, cert_der, bundle_id, now)
            if entitlements is not None:
                merge_entitlements(entitlements, p, bundle_id)
            fit.append(p)
        except SignError as e:
            rejected.append((p.name, str(e)))
    if not fit:
        why = "; ".join(f"'{n}': {r}" for n, r in rejected) or "none found"
        raise SignError(f"{bundle_id}: no ad hoc profile fits ({why})")
    fit.sort(key=lambda p: (len(p.devices), p.expires, aware(p.plist.get("CreationDate", EPOCH)), p.uuid),
             reverse=True)
    return fit[0], rejected


def get_all(get, path):
    """Every page of a list: follows links.next, which must stay on the API host."""
    data = []
    while path:
        page = get(path)
        data += page.get("data", [])
        nxt = (page.get("links") or {}).get("next")
        if nxt and not nxt.startswith(ASC_API + "/"):
            raise SignError(f"App Store Connect sent a next page on another host: {nxt}")
        path = nxt[len(ASC_API):] if nxt else None
    return data


def fetch_profiles(bundle_ids, out_dir, cert_der=None, entitlements=None, get=None):
    """Download the ACTIVE ad hoc profile of each bundle id to OUT_DIR/<bundle id>.mobileprovision."""
    get = get or asc_get
    entitlements = entitlements or {}
    chosen = {}
    for bid in bundle_ids:
        found = [b for b in get_all(get, f"/v1/bundleIds?filter[identifier]={urllib.parse.quote(bid)}&limit=200")
                 if b["attributes"]["identifier"] == bid]
        if not found:
            raise SignError(f"{bid}: no such bundle id in App Store Connect")
        candidates = []
        for p in get_all(get, f"/v1/bundleIds/{found[0]['id']}/profiles?limit=200"):
            at = p["attributes"]
            if at.get("profileType") != "IOS_APP_ADHOC" or at.get("profileState") != "ACTIVE":
                continue
            candidates.append(Profile.from_bytes(base64.b64decode(at["profileContent"]), at.get("name", p["id"])))
        prof, rejected = select_profile(candidates, bid, cert_der, entitlements.get(bid))
        for name, why in rejected:
            log(f"{bid}: skipped '{name}': {why}")
        os.makedirs(out_dir, exist_ok=True)
        path = os.path.join(out_dir, f"{bid}.mobileprovision")
        with open(path + ".part", "wb") as f:
            f.write(prof.raw)
        os.replace(path + ".part", path)
        log(f"{bid}: {prof.describe()} -> {path}")
        chosen[bid] = prof
    return chosen


def fetch(a):
    cert_der = None
    if a.p12_file:
        cert_der = load_p12(a.p12_file, a.p12_password_file).cert_der
    elif a.certificate_file:
        with open(a.certificate_file, "rb") as f:
            data = f.read()
        cert = (x509.load_pem_x509_certificate(data) if b"-----BEGIN" in data else x509.load_der_x509_certificate(data))
        cert_der = cert.public_bytes(serialization.Encoding.DER)
    ents = {bid: read_plist(p) for bid, p in parse_map(a.entitlements, "--entitlements").items()}
    fetch_profiles(a.bundle_id, a.out, cert_der, ents)
    return 0


# --- manifest and show -----------------------------------------------------------------------

def manifest(a):
    if a.app.endswith(".ipa"):
        with zipfile.ZipFile(a.app) as z:
            names = [n for n in z.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
            if len(names) != 1:
                raise SignError(f"{a.app}: no Payload/*.app/Info.plist")
            info = plistlib.loads(z.read(names[0]))
    else:
        info = read_info(a.app)
    bundle_id, version, title = app_metadata(info)
    data = manifest_plist(bundle_id, version, a.title or title, a.ipa_url, a.display_image_url, a.full_size_image_url)
    with open(a.out, "wb") as f:
        f.write(data)
    log(f"wrote {a.out}")
    return 0


def show(a):
    app = os.path.abspath(a.app.rstrip("/"))
    sigs = verify_app(app, rcodesign=a.rcodesign)
    warn_stray_code(app, discover(app))
    for b in discover(app):
        sig = sigs[b.path]
        rel = os.path.relpath(b.path, app)
        print(f"{rel}  [{b.kind}] {sig.identifier} team {sig.team or '-'}")
        prof = os.path.join(b.path, "embedded.mobileprovision")
        if os.path.isfile(prof):
            print(f"  profile {Profile.load(prof).describe()}")
        for k, v in sorted((sig.entitlements or {}).items()):
            print(f"  {k} = {json.dumps(v)}")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="apple-dev-adhoc-sign", description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)

    def manifest_args(p, required):
        p.add_argument("--ipa-url", required=required, help="https URL the .ipa will be served from")
        p.add_argument("--title", help="title shown when installing (default: the app's display name)")
        p.add_argument("--display-image-url", help="57x57 PNG shown during the install (https)")
        p.add_argument("--full-size-image-url", help="512x512 PNG (https)")

    p = sub.add_parser("sign", help="sign an .app for ad hoc distribution; write the .app, .ipa and manifest")
    p.add_argument("app")
    p.add_argument("--p12-file", required=True, help="the distribution certificate and its private key")
    p.add_argument("--p12-password-file", help="file holding the .p12 password (a trailing newline is ignored)")
    p.add_argument("--profile", action="append", metavar="BUNDLE_ID=FILE", help="the ad hoc profile of a bundle")
    p.add_argument("--profiles-dir", help="a directory of BUNDLE_ID.mobileprovision files (see fetch-profiles)")
    p.add_argument("--entitlements", action="append", metavar="BUNDLE_ID=FILE",
                   help="the target's .entitlements file; needed for each app and extension")
    p.add_argument("--no-entitlements", action="append", metavar="BUNDLE_ID",
                   help="sign this bundle with its identity entitlements only")
    p.add_argument("--build-setting", action="append", metavar="NAME=VALUE",
                   help="a build setting the .entitlements files use, besides AppIdentifierPrefix, "
                        "TeamIdentifierPrefix, DEVELOPMENT_TEAM and PRODUCT_BUNDLE_IDENTIFIER")
    p.add_argument("--output-dir", required=True)
    p.add_argument("--ipa-name", help="default: the app's name with .ipa")
    p.add_argument("--manifest-name", default="manifest.plist")
    p.add_argument("--rcodesign", default=os.environ.get("RCODESIGN", "rcodesign"))
    p.add_argument("--json", action="store_true", help="print a JSON summary on stdout")
    manifest_args(p, False)
    p.set_defaults(fn=sign)

    p = sub.add_parser("fetch-profiles", help="download the active ad hoc profiles (App Store Connect, read-only)")
    p.add_argument("--bundle-id", action="append", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--p12-file", help="choose profiles that name this .p12's certificate")
    p.add_argument("--p12-password-file")
    p.add_argument("--certificate-file", help="or this certificate (PEM or DER)")
    p.add_argument("--entitlements", action="append", metavar="BUNDLE_ID=FILE",
                   help="choose profiles that allow these entitlements")
    p.set_defaults(fn=fetch)

    p = sub.add_parser("manifest", help="write an itms-services manifest for an .app or .ipa")
    p.add_argument("app")
    p.add_argument("--out", required=True)
    manifest_args(p, True)
    p.set_defaults(fn=manifest)

    p = sub.add_parser("show", help="verify a signed .app and print each bundle's entitlements")
    p.add_argument("app")
    p.add_argument("--rcodesign", default=os.environ.get("RCODESIGN", "rcodesign"))
    p.set_defaults(fn=show)

    a = ap.parse_args(argv)

    # SIGTERM and SIGHUP end the run through Python's exceptions, so cleanups run: the key copy
    # is removed and rcodesign is stopped (subprocess.run kills its child on an exception).
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    old_handlers = {sig: signal.signal(sig, terminate) for sig in (signal.SIGTERM, signal.SIGHUP)}
    try:
        return a.fn(a)
    except SignError as e:
        log(f"error: {e}")
        raise SystemExit(f"adhoc-sign: {e}") from None
    finally:
        for sig, handler in old_handlers.items():
            signal.signal(sig, handler)


if __name__ == "__main__":
    sys.exit(main())
