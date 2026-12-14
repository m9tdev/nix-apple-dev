"""Tests for adhoc_sign.py: entitlements merge, profile checks, nested signing, the IPA and manifest.

Run: python3 test_adhoc_sign.py (needs `cryptography`; the signing tests also need rcodesign,
clang and ld64.lld on PATH and are skipped without them, unless ADHOC_SIGN_REQUIRE_TOOLS=1).
"""
import datetime
import hashlib
import io
import os
import plistlib
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import zipfile
from unittest import mock

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.serialization import pkcs7, pkcs12
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import adhoc_sign as s  # noqa: E402

TEAM = "ABCDE12345"
NOW = datetime.datetime.now(datetime.timezone.utc)
TOOLS = all(shutil.which(t) for t in ("rcodesign", "clang", "ld64.lld"))
REQUIRE_TOOLS = os.environ.get("ADHOC_SIGN_REQUIRE_TOOLS") == "1"


def needs_tools(cls):
    if TOOLS or REQUIRE_TOOLS:
        return cls
    return unittest.skip("rcodesign, clang or ld64.lld not on PATH")(cls)


def make_cert(cn, team=TEAM, days=30, start_days=-1):
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn),
                      x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME, team)])
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(NOW + datetime.timedelta(days=start_days))
            .not_valid_after(NOW + datetime.timedelta(days=days))
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CODE_SIGNING]), critical=True)
            .sign(key, hashes.SHA256()))
    return key, cert


SIGNER_KEY, SIGNER_CERT = make_cert("iPhone Distribution: Test Team (ABCDE12345)")
OTHER_KEY, OTHER_CERT = make_cert("iPhone Distribution: Other (ABCDE12345)")
PROFILE_CA_KEY, PROFILE_CA_CERT = make_cert("Test Provisioning Profile Signing")


def der(cert):
    return cert.public_bytes(serialization.Encoding.DER)


def p12_bytes(key, cert, password, legacy=True):
    if legacy:
        enc = (serialization.PrivateFormat.PKCS12.encryption_builder().kdf_rounds(2048)
               .key_cert_algorithm(pkcs12.PBES.PBESv1SHA1And3KeyTripleDESCBC).hmac_hash(hashes.SHA1())
               .build(password))
    else:
        enc = serialization.BestAvailableEncryption(password)  # AES-256, which rcodesign can't read
    return pkcs12.serialize_key_and_certificates(b"test", key, cert, None, enc)


def profile_entitlements(bundle_id, push=True, groups=("group.dev.example.app",), keychain=True):
    e = {
        "application-identifier": f"{TEAM}.{bundle_id}",
        "com.apple.developer.team-identifier": TEAM,
        "get-task-allow": False,
    }
    if keychain:
        e["keychain-access-groups"] = [f"{TEAM}.*", "com.apple.token"]
    if groups:
        e["com.apple.security.application-groups"] = list(groups)
    if push:
        e["aps-environment"] = "production"
    return e


def make_profile(bundle_id=None, entitlements=None, certs=None, devices=("00008110-000A11112222801E",),
                 days=300, name=None, get_task_allow=None, all_devices=False, team=TEAM, platform="iOS"):
    """A provisioning profile as Apple sends it: a CMS SignedData around the XML plist."""
    entitlements = dict(entitlements if entitlements is not None else profile_entitlements(bundle_id))
    if get_task_allow is not None:
        entitlements["get-task-allow"] = get_task_allow
    d = {
        "AppIDName": "Test",
        "ApplicationIdentifierPrefix": [team],
        "CreationDate": NOW - datetime.timedelta(days=1),
        "DeveloperCertificates": [der(c) for c in (certs if certs is not None else [SIGNER_CERT])],
        "Entitlements": entitlements,
        "ExpirationDate": NOW + datetime.timedelta(days=days),
        "Name": name or f"Test AdHoc {bundle_id}",
        "Platform": [platform],
        "TeamIdentifier": [team],
        "TeamName": "Test Team",
        "TimeToLive": 365,
        "UUID": hashlib.md5((name or str(bundle_id)).encode() + os.urandom(8)).hexdigest(),
        "Version": 1,
    }
    if all_devices:
        d["ProvisionsAllDevices"] = True
    elif devices:
        d["ProvisionedDevices"] = list(devices)
    body = plistlib.dumps(d)
    return (pkcs7.PKCS7SignatureBuilder().set_data(body)
            .add_signer(PROFILE_CA_CERT, PROFILE_CA_KEY, hashes.SHA256())
            .sign(serialization.Encoding.DER, []))


def profile(bundle_id, **kw):
    return s.Profile.from_bytes(make_profile(bundle_id, **kw), "test.mobileprovision")


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb" if isinstance(data, bytes) else "w") as f:
        f.write(data)


def read(path):
    with open(path, "rb") as f:
        return f.read()


APP_ENTITLEMENTS = {
    "aps-environment": "development",
    "com.apple.security.application-groups": ["group.dev.example.app"],
    "keychain-access-groups": ["$(AppIdentifierPrefix)dev.example.app"],
}
EXT_ENTITLEMENTS = {"com.apple.security.application-groups": ["group.dev.example.app"]}


class Merge(unittest.TestCase):
    def test_keychain_groups_are_the_targets_not_the_profiles(self):
        # The profile allows TEAM.* and com.apple.token; the app must be signed with its own
        # explicit list, its own group first (that is where its keychain items live).
        got = s.merge_entitlements(APP_ENTITLEMENTS, profile("dev.example.app"), "dev.example.app")
        self.assertEqual(got["keychain-access-groups"], [f"{TEAM}.dev.example.app"])

    def test_keychain_group_order_is_kept(self):
        target = {"keychain-access-groups": ["$(AppIdentifierPrefix)dev.example.app", "$(AppIdentifierPrefix)aaa.shared",
                                             "com.apple.token"]}
        got = s.merge_entitlements(target, profile("dev.example.app"), "dev.example.app")
        self.assertEqual(got["keychain-access-groups"],
                         [f"{TEAM}.dev.example.app", f"{TEAM}.aaa.shared", "com.apple.token"])

    def test_identity_comes_from_the_profile(self):
        got = s.merge_entitlements(APP_ENTITLEMENTS, profile("dev.example.app"), "dev.example.app")
        self.assertEqual(got, {
            "application-identifier": f"{TEAM}.dev.example.app",
            "com.apple.developer.team-identifier": TEAM,
            "get-task-allow": False,
            "aps-environment": "production",
            "com.apple.security.application-groups": ["group.dev.example.app"],
            "keychain-access-groups": [f"{TEAM}.dev.example.app"],
        })

    def test_get_task_allow_from_the_target_is_overridden(self):
        got = s.merge_entitlements({"get-task-allow": True}, profile("dev.example.app"), "dev.example.app")
        self.assertIs(got["get-task-allow"], False)

    def test_nothing_is_added_that_the_target_did_not_ask_for(self):
        got = s.merge_entitlements(EXT_ENTITLEMENTS, profile("dev.example.app.Ext"), "dev.example.app.Ext")
        self.assertEqual(sorted(got), ["application-identifier", "com.apple.developer.team-identifier",
                                       "com.apple.security.application-groups", "get-task-allow"])

    def test_wildcard_app_id_profile(self):
        p = profile("*", entitlements={**profile_entitlements("dev.example.app"),
                                       "application-identifier": f"{TEAM}.*"})
        got = s.merge_entitlements({}, p, "dev.example.app")
        self.assertEqual(got["application-identifier"], f"{TEAM}.dev.example.app")

    def test_build_settings_expand(self):
        got = s.merge_entitlements({"keychain-access-groups": ["$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)",
                                                               "${TeamIdentifierPrefix}x.y"]},
                                   profile("dev.example.app"), "dev.example.app")
        self.assertEqual(got["keychain-access-groups"], [f"{TEAM}.dev.example.app", f"{TEAM}.x.y"])

    def test_extra_build_setting(self):
        got = s.merge_entitlements({"com.apple.security.application-groups": ["group.$(APP_SLUG)"]},
                                   profile("dev.example.app"), "dev.example.app",
                                   settings={"APP_SLUG": "dev.example.app"})
        self.assertEqual(got["com.apple.security.application-groups"], ["group.dev.example.app"])

    def test_profile_wildcard_string_allows_any_value(self):
        p = profile("dev.example.app", entitlements={**profile_entitlements("dev.example.app"),
                                                     "com.apple.developer.associated-domains": "*"})
        got = s.merge_entitlements({"com.apple.developer.associated-domains": ["applinks:example.dev"]}, p,
                                   "dev.example.app")
        self.assertEqual(got["com.apple.developer.associated-domains"], ["applinks:example.dev"])


class Patterns(unittest.TestCase):
    def test_star_matches_the_rest_after_its_prefix(self):
        self.assertTrue(s.pattern_match(f"{TEAM}.*", f"{TEAM}.dev.example.app"))
        self.assertFalse(s.pattern_match(f"{TEAM}.*", f"{TEAM}X.dev.example.app"))
        self.assertFalse(s.pattern_match(f"{TEAM}.*", "ZZZZZ99999.dev.example.app"))
        self.assertTrue(s.pattern_match("group.dev.example.app", "group.dev.example.app"))
        self.assertFalse(s.pattern_match("group.dev.example.app", "group.dev.example.app2"))

    def test_keychain_group_that_only_shares_the_team_prefix(self):
        with self.assertRaisesRegex(s.SignError, f"{TEAM}X.app"):
            s.merge_entitlements({"keychain-access-groups": [f"{TEAM}X.app"]}, profile("dev.example.app"),
                                 "dev.example.app")

    def test_wildcard_app_id_profile_for_another_team_prefix(self):
        p = profile("*", entitlements={**profile_entitlements("dev.example.app"), "application-identifier": f"{TEAM}.*"})
        p.plist["ApplicationIdentifierPrefix"] = [TEAM[:-1]]  # an app id that only shares a prefix
        with self.assertRaises(s.SignError):
            s.merge_entitlements({}, p, "dev.example.app")

    def test_wildcard_subdomain_where_the_profile_allows_anything(self):
        p = profile("dev.example.app", entitlements={**profile_entitlements("dev.example.app"),
                                                     "com.apple.developer.associated-domains": "*"})
        got = s.merge_entitlements({"com.apple.developer.associated-domains": ["applinks:*.example.dev"]}, p,
                                   "dev.example.app")
        self.assertEqual(got["com.apple.developer.associated-domains"], ["applinks:*.example.dev"])


class Refused(unittest.TestCase):
    def refused(self, target, p=None, bundle_id="dev.example.app", match=None):
        with self.assertRaises(s.SignError) as cm:
            s.merge_entitlements(target, p or profile(bundle_id), bundle_id)
        if match:
            self.assertIn(match, str(cm.exception))
        return cm.exception

    def test_entitlement_the_profile_lacks(self):
        self.refused({"com.apple.developer.associated-domains": ["applinks:example.dev"]},
                     match="com.apple.developer.associated-domains")

    def test_app_group_the_profile_lacks(self):
        self.refused({"com.apple.security.application-groups": ["group.other"]}, match="group.other")

    def test_keychain_group_of_another_team(self):
        self.refused({"keychain-access-groups": ["ZZZZZ99999.dev.example.app"]}, match="ZZZZZ99999.dev.example.app")

    def test_wildcard_in_a_signed_entitlement(self):
        self.refused({"keychain-access-groups": ["$(AppIdentifierPrefix)*"]}, match="wildcard")

    def test_push_without_push_in_the_profile(self):
        p = profile("dev.example.app", entitlements=profile_entitlements("dev.example.app", push=False))
        self.refused({"aps-environment": "development"}, p, match="aps-environment")

    def test_profile_for_another_bundle_id(self):
        self.refused({}, profile("dev.example.other"), match="dev.example.other")

    def test_conflicting_application_identifier(self):
        self.refused({"application-identifier": "ZZZZZ99999.dev.example.app"}, match="application-identifier")

    def test_unknown_build_setting(self):
        self.refused({"keychain-access-groups": ["$(NOT_A_SETTING)x"]}, match="NOT_A_SETTING")

    def test_profile_false_boolean(self):
        p = profile("dev.example.app", entitlements={**profile_entitlements("dev.example.app"),
                                                     "com.apple.developer.siri": False})
        self.refused({"com.apple.developer.siri": True}, p, match="com.apple.developer.siri")


class Profiles(unittest.TestCase):
    def test_parses_apple_cms_profile(self):
        p = profile("dev.example.app", name="Seal AdHoc")
        self.assertEqual((p.name, p.team, p.app_id_prefix, len(p.devices)), ("Seal AdHoc", TEAM, TEAM, 1))
        self.assertEqual(p.kind, "ad-hoc")

    def test_kinds(self):
        self.assertEqual(profile("a.b", get_task_allow=True).kind, "development")
        self.assertEqual(profile("a.b", devices=()).kind, "app-store")
        self.assertEqual(profile("a.b", all_devices=True).kind, "enterprise")

    def check(self, p, bundle_id="dev.example.app", cert=SIGNER_CERT):
        return s.check_profile(p, der(cert), bundle_id)

    def test_good(self):
        self.check(profile("dev.example.app"))

    def test_development_profile_refused(self):
        with self.assertRaisesRegex(s.SignError, "development"):
            self.check(profile("dev.example.app", get_task_allow=True))

    def test_enterprise_profile_refused(self):
        with self.assertRaisesRegex(s.SignError, "enterprise"):
            self.check(profile("dev.example.app", all_devices=True))

    def test_app_store_profile_refused(self):
        with self.assertRaisesRegex(s.SignError, "app-store"):
            self.check(profile("dev.example.app", devices=()))

    def test_profile_for_another_platform_refused(self):
        with self.assertRaisesRegex(s.SignError, "tvOS"):
            self.check(profile("dev.example.app", platform="tvOS"))

    def test_expired_profile_refused(self):
        with self.assertRaisesRegex(s.SignError, "expired"):
            self.check(profile("dev.example.app", days=-1))

    def test_profile_without_the_signing_certificate_refused(self):
        with self.assertRaisesRegex(s.SignError, "certificate"):
            self.check(profile("dev.example.app", certs=[OTHER_CERT]))

    def test_profile_for_another_bundle_refused(self):
        with self.assertRaisesRegex(s.SignError, "dev.example.other"):
            self.check(profile("dev.example.other"))


class P12(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)

    def p12(self, legacy, password=b"pw 1", file_password="pw 1\n"):
        write(f"{self.tmp}/k.p12", p12_bytes(SIGNER_KEY, SIGNER_CERT, password, legacy))
        write(f"{self.tmp}/k.pass", file_password)
        return s.load_p12(f"{self.tmp}/k.p12", f"{self.tmp}/k.pass")

    def test_legacy_and_aes(self):
        for legacy in (True, False):
            ident = self.p12(legacy)
            self.assertEqual(ident.cert_der, der(SIGNER_CERT))

    def test_wrong_password(self):
        with self.assertRaisesRegex(s.SignError, "password"):
            self.p12(True, file_password="nope\n")

    def test_expired_certificate(self):
        key, cert = make_cert("old", days=-1, start_days=-30)
        write(f"{self.tmp}/k.p12", p12_bytes(key, cert, b"pw"))
        write(f"{self.tmp}/k.pass", "pw")
        with self.assertRaisesRegex(s.SignError, "expired"):
            s.load_p12(f"{self.tmp}/k.p12", f"{self.tmp}/k.pass")

    def test_rcodesign_copy_has_a_one_time_password(self):
        ident = self.p12(False)
        with ident.rcodesign_p12() as (path, pass_path):
            once = read(pass_path)
            self.assertNotIn(b"pw 1", once)
            self.assertGreaterEqual(len(once), 32)
            pkcs12.load_key_and_certificates(read(path), once)
            with self.assertRaises(ValueError):
                pkcs12.load_key_and_certificates(read(path), b"pw 1")
        with ident.rcodesign_p12() as (_, pass_path2):
            self.assertNotEqual(read(pass_path2), once)

    def test_rcodesign_copy_goes_to_the_runtime_dir(self):
        ident = self.p12(True)
        runtime = os.path.join(self.tmp, "run")
        os.mkdir(runtime, 0o700)
        with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": runtime}):
            with ident.rcodesign_p12() as (path, _):
                self.assertEqual(os.path.dirname(os.path.dirname(path)), runtime)
        self.assertEqual(os.listdir(runtime), [])

    def test_rcodesign_copy_is_legacy_and_private(self):
        ident = self.p12(False)
        with ident.rcodesign_p12() as (path, pass_path):
            self.assertEqual(os.stat(os.path.dirname(path)).st_mode & 0o077, 0)
            data = read(path)
            # 3DES (pbeWithSHAAnd3-KeyTripleDES-CBC, 1.2.840.113549.1.12.1.3), which rcodesign reads
            self.assertIn(bytes.fromhex("060a2a864886f70d010c0103"), data)
            pkcs12.load_key_and_certificates(data, read(pass_path).rstrip(b"\r\n"))
        self.assertFalse(os.path.exists(path))


class Ipa(unittest.TestCase):
    def test_folder_entries_are_directories_anyone_can_open(self):
        # unzip on Linux applies these modes: a folder without x bits can't be opened
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        write(f"{tmp}/X.app/Info.plist", b"x")
        write(f"{tmp}/X.app/Sub.bundle/a.txt", b"a")
        s.write_ipa(f"{tmp}/X.app", f"{tmp}/X.ipa")
        with zipfile.ZipFile(f"{tmp}/X.ipa") as z:
            dirs = [zi for zi in z.infolist() if zi.filename.endswith("/")]
        self.assertEqual([zi.filename for zi in dirs], ["Payload/", "Payload/X.app/", "Payload/X.app/Sub.bundle/"])
        for zi in dirs:
            mode = zi.external_attr >> 16
            self.assertTrue(stat.S_ISDIR(mode), zi.filename)
            self.assertEqual(stat.S_IMODE(mode), 0o755, zi.filename)
            self.assertTrue(zi.external_attr & 0x10, f"{zi.filename}: MS-DOS directory bit")
            self.assertEqual(zi.create_system, 3, f"{zi.filename}: Unix attributes")

    def test_no_part_file_left_on_error(self):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        write(f"{tmp}/X.app/Info.plist", b"x")
        with mock.patch.object(s.zipfile.ZipFile, "writestr", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                s.write_ipa(f"{tmp}/X.app", f"{tmp}/X.ipa")
        self.assertEqual(sorted(os.listdir(tmp)), ["X.app"])


class Manifest(unittest.TestCase):
    def test_manifest(self):
        m = plistlib.loads(s.manifest_plist("dev.example.app", "1.2.3", "Example", "https://h.example/a b.ipa"))
        item = m["items"][0]
        self.assertEqual(item["assets"], [{"kind": "software-package", "url": "https://h.example/a%20b.ipa"}])
        self.assertEqual(item["metadata"], {"bundle-identifier": "dev.example.app", "bundle-version": "1.2.3",
                                            "kind": "software", "title": "Example"})

    def test_https_only(self):
        with self.assertRaisesRegex(s.SignError, "https"):
            s.manifest_plist("dev.example.app", "1", "x", "http://h.example/a.ipa")


class FetchSelection(unittest.TestCase):
    """Choosing among the ACTIVE ad hoc profiles of a bundle id (App Store Connect, read-only)."""

    def test_prefers_profile_that_names_the_certificate_and_allows_the_entitlements(self):
        no_push = profile("dev.example.app", name="no push", devices=["a", "b", "c", "d", "e"],
                          entitlements=profile_entitlements("dev.example.app", push=False))
        other_cert = profile("dev.example.app", name="other cert", certs=[OTHER_CERT], devices=["a", "b", "c", "d", "e"])
        good = profile("dev.example.app", name="good", devices=["a", "b"])
        better = profile("dev.example.app", name="better", devices=["a", "b", "c"])
        chosen, rejected = s.select_profile([no_push, other_cert, good, better], "dev.example.app",
                                            der(SIGNER_CERT), APP_ENTITLEMENTS)
        self.assertEqual(chosen.name, "better")
        self.assertEqual(sorted(n for n, _ in rejected), ["no push", "other cert"])

    def test_tie_goes_to_the_newest(self):
        old, new = make_profile("dev.example.app", name="old"), make_profile("dev.example.app", name="new")
        old_p, new_p = s.Profile.from_bytes(old), s.Profile.from_bytes(new)
        old_p.plist["CreationDate"] = NOW - datetime.timedelta(days=9)
        old_p.plist["ExpirationDate"] = new_p.plist["ExpirationDate"]
        for order in ([old_p, new_p], [new_p, old_p]):
            self.assertEqual(s.select_profile(order, "dev.example.app")[0].name, "new")

    def test_none_fits(self):
        with self.assertRaisesRegex(s.SignError, "no ad hoc profile"):
            s.select_profile([profile("dev.example.app", certs=[OTHER_CERT])], "dev.example.app", der(SIGNER_CERT))

    def test_fetch_writes_one_profile_per_bundle_id_and_only_reads(self):
        app = make_profile("dev.example.app", name="app")
        ext = make_profile("dev.example.app.Ext", name="ext")
        dev = make_profile("dev.example.app", name="dev", get_task_allow=True)
        import base64

        def prof(id_, raw, kind="IOS_APP_ADHOC", state="ACTIVE"):
            return {"id": id_, "attributes": {"profileType": kind, "profileState": state, "name": id_,
                                              "profileContent": base64.b64encode(raw).decode()}}

        pages = {
            "/v1/bundleIds?filter[identifier]=dev.example.app&limit=200": {"data": [
                {"id": "B1", "attributes": {"identifier": "dev.example.app"}},
                {"id": "B2", "attributes": {"identifier": "dev.example.app.Ext"}}]},
            "/v1/bundleIds?filter[identifier]=dev.example.app.Ext&limit=200": {"data": [
                {"id": "B2", "attributes": {"identifier": "dev.example.app.Ext"}}]},
            "/v1/bundleIds/B1/profiles?limit=200": {"data": [prof("P1", app), prof("P3", dev, "IOS_APP_DEVELOPMENT"),
                                                             prof("P4", app, state="INVALID")]},
            "/v1/bundleIds/B2/profiles?limit=200": {"data": [prof("P2", ext)]},
        }
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        got = s.fetch_profiles(["dev.example.app", "dev.example.app.Ext"], tmp, der(SIGNER_CERT),
                               get=lambda path: pages[path])
        self.assertEqual(sorted(os.listdir(tmp)), ["dev.example.app.Ext.mobileprovision",
                                                   "dev.example.app.mobileprovision"])
        self.assertEqual(read(f"{tmp}/dev.example.app.mobileprovision"), app)
        self.assertEqual([p.name for p in got.values()], ["app", "ext"])

    def test_fetch_follows_next_links(self):
        import base64
        app = make_profile("dev.example.app", name="page two", devices=["a", "b"])
        first = make_profile("dev.example.app", name="page one")

        def prof(id_, raw):
            return {"id": id_, "attributes": {"profileType": "IOS_APP_ADHOC", "profileState": "ACTIVE", "name": id_,
                                              "profileContent": base64.b64encode(raw).decode()}}

        pages = {
            "/v1/bundleIds?filter[identifier]=dev.example.app&limit=200": {"data": [
                {"id": "B1", "attributes": {"identifier": "dev.example.app"}}]},
            "/v1/bundleIds/B1/profiles?limit=200": {"data": [prof("P1", first)], "links": {
                "next": "https://api.appstoreconnect.apple.com/v1/bundleIds/B1/profiles?cursor=Mg&limit=200"}},
            "/v1/bundleIds/B1/profiles?cursor=Mg&limit=200": {"data": [prof("P2", app)], "links": {}},
        }
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        got = s.fetch_profiles(["dev.example.app"], tmp, der(SIGNER_CERT), get=lambda path: pages[path])
        self.assertEqual(got["dev.example.app"].name, "page two")

    def test_fetch_refuses_a_next_link_to_another_host(self):
        pages = {"/v1/bundleIds?filter[identifier]=dev.example.app&limit=200": {
            "data": [], "links": {"next": "https://evil.example/v1/x"}}}
        with self.assertRaisesRegex(s.SignError, "evil.example"):
            s.fetch_profiles(["dev.example.app"], tempfile.gettempdir(), get=lambda path: pages[path])

    def test_asc_client_only_sends_get(self):
        seen = []

        class Resp(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        def urlopen(req, timeout=None):
            seen.append((req.get_method(), req.full_url, req.data))
            return Resp(b'{"data": []}')

        from cryptography.hazmat.primitives.asymmetric import ec
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        key = ec.generate_private_key(ec.SECP256R1())
        write(f"{tmp}/AuthKey_K.p8", key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                                       serialization.NoEncryption()))
        env = {"ASC_KEY_ID": "K", "ASC_ISSUER_ID": "I", "ASC_KEY_PATH": f"{tmp}/AuthKey_K.p8"}
        with mock.patch.object(s.urllib.request, "urlopen", urlopen):
            s.asc_get("/v1/profiles", env)
        self.assertEqual(seen, [("GET", "https://api.appstoreconnect.apple.com/v1/profiles", None)])
        self.assertFalse(hasattr(s, "asc_call"), "the App Store Connect client must stay read-only")


# --- signing: real rcodesign, real Mach-O files ---------------------------------------------------

MACHO = {}


def build_macho():
    """An arm64 iOS executable and dylib, linked without the SDK (enough to sign and inspect)."""
    if MACHO:
        return MACHO
    d = tempfile.mkdtemp()
    write(f"{d}/m.c", "int main(void) { return 0; }\nint helper(void) { return 1; }\n")
    subprocess.run(["clang", "-target", "arm64-apple-ios16.0", "-c", f"{d}/m.c", "-o", f"{d}/m.o"], check=True)
    for name, extra in (("exe", ["-e", "_main"]), ("dylib", ["-dylib", "-install_name", "@rpath/lib.dylib"])):
        subprocess.run(["ld64.lld", "-arch", "arm64", "-platform_version", "ios", "16.0", "16.0", *extra,
                        "-o", f"{d}/{name}", f"{d}/m.o"], check=True)
        MACHO[name] = read(f"{d}/{name}")
    shutil.rmtree(d)
    return MACHO


def info_plist(bundle_id, executable, package_type, extra=None):
    d = {"CFBundleIdentifier": bundle_id, "CFBundleExecutable": executable, "CFBundlePackageType": package_type,
         "CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45", "CFBundleName": executable}
    d.update(extra or {})
    return plistlib.dumps(d)


def make_app(root, name="Example"):
    """Example.app with two frameworks, a loose dylib, and a notification service extension."""
    m = build_macho()
    app = f"{root}/{name}.app"
    write(f"{app}/{name}", m["exe"])
    write(f"{app}/Info.plist", info_plist("dev.example.app", name, "APPL", {"CFBundleDisplayName": "Example Chat"}))
    write(f"{app}/Assets.car", b"assets")
    write(f"{app}/Res.bundle/Info.plist", plistlib.dumps({"CFBundleIdentifier": "dev.example.res"}))
    write(f"{app}/Res.bundle/data.json", "{}")
    for fw in ("A", "B"):
        write(f"{app}/Frameworks/{fw}.framework/{fw}", m["dylib"])
        write(f"{app}/Frameworks/{fw}.framework/Info.plist", info_plist(f"dev.example.{fw}", fw, "FMWK"))
    write(f"{app}/Frameworks/libloose.dylib", m["dylib"])
    ext = f"{app}/PlugIns/Ext.appex"
    write(f"{ext}/Ext", m["exe"])
    write(f"{ext}/Info.plist", info_plist("dev.example.app.Ext", "Ext", "XPC!"))
    for p, _, files in os.walk(app):
        for f in files:
            if f in (name, "Ext", "A", "B", "libloose.dylib"):
                os.chmod(os.path.join(p, f), 0o755)
    os.chmod(app, 0o555)  # build outputs can be read-only; the tool signs a writable copy
    return app


@needs_tools
class Signing(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        cls.app = make_app(cls.tmp)
        write(f"{cls.tmp}/in/key.p12", p12_bytes(SIGNER_KEY, SIGNER_CERT, b"secret", legacy=False))
        write(f"{cls.tmp}/in/key.pass", "secret\n")
        write(f"{cls.tmp}/in/profiles/dev.example.app.mobileprovision", make_profile("dev.example.app"))
        write(f"{cls.tmp}/in/profiles/dev.example.app.Ext.mobileprovision", make_profile("dev.example.app.Ext"))
        write(f"{cls.tmp}/in/App.entitlements", plistlib.dumps(APP_ENTITLEMENTS))
        write(f"{cls.tmp}/in/Ext.entitlements", plistlib.dumps(EXT_ENTITLEMENTS))
        # rcodesign behind a wrapper that logs each call, so the order can be checked
        bindir = f"{cls.tmp}/bin"
        write(f"{bindir}/rcodesign", f"#!{shutil.which('bash') or '/bin/sh'}\n"
                                     f'printf "%s\\n" "$*" >> {cls.tmp}/rcodesign.log\n'
                                     f'exec {shutil.which("rcodesign")} "$@"\n')
        os.chmod(f"{bindir}/rcodesign", 0o755)
        cls.rcodesign = f"{bindir}/rcodesign"
        cls.out = f"{cls.tmp}/out"
        with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            cls.result = s.main(cls.args(cls.out, "--ipa-url", "https://dl.example.dev/example-1.ipa"))
        cls.stderr = err.getvalue()
        cls.calls = read(f"{cls.tmp}/rcodesign.log").decode().splitlines()  # this run's calls only

    @classmethod
    def tearDownClass(cls):
        for p, dirs, _ in os.walk(cls.tmp):
            for d in dirs:
                os.chmod(os.path.join(p, d), 0o755)
        shutil.rmtree(cls.tmp)

    @classmethod
    def args(cls, out, *extra, app=None, profiles=None, entitlements=None):
        t = cls.tmp
        return ["sign", app or cls.app, "--p12-file", f"{t}/in/key.p12", "--p12-password-file", f"{t}/in/key.pass",
                *(profiles if profiles is not None else ["--profiles-dir", f"{t}/in/profiles"]),
                *(entitlements if entitlements is not None else
                  ["--entitlements", f"dev.example.app={t}/in/App.entitlements",
                   "--entitlements", f"dev.example.app.Ext={t}/in/Ext.entitlements"]),
                "--output-dir", out, "--rcodesign", cls.rcodesign, *extra]

    def signed(self, rel):
        return s.read_signature(f"{self.out}/Example.app/{rel}")

    def test_outputs(self):
        self.assertEqual(self.result, 0)
        self.assertEqual(sorted(os.listdir(self.out)), ["Example.app", "Example.ipa", "manifest.plist"])

    def test_entitlements_per_bundle(self):
        app = self.signed("Example")
        self.assertEqual(app.entitlements["keychain-access-groups"], [f"{TEAM}.dev.example.app"])
        self.assertEqual(app.entitlements["aps-environment"], "production")
        self.assertIs(app.entitlements["get-task-allow"], False)
        self.assertTrue(app.der_entitlements, "iOS 15+ needs the DER entitlements blob")
        self.assertEqual((app.identifier, app.team), ("dev.example.app", TEAM))
        ext = self.signed("PlugIns/Ext.appex/Ext")
        self.assertEqual(ext.entitlements, {
            "application-identifier": f"{TEAM}.dev.example.app.Ext",
            "com.apple.developer.team-identifier": TEAM,
            "com.apple.security.application-groups": ["group.dev.example.app"],
            "get-task-allow": False,
        })
        for fw in ("Frameworks/A.framework/A", "Frameworks/B.framework/B", "Frameworks/libloose.dylib"):
            sig = self.signed(fw)
            self.assertIsNone(sig.entitlements, fw)
            self.assertTrue(sig.cms, f"{fw} has a certificate signature")

    def test_embedded_profiles(self):
        a = f"{self.out}/Example.app"
        self.assertEqual(read(f"{a}/embedded.mobileprovision"),
                         read(f"{self.tmp}/in/profiles/dev.example.app.mobileprovision"))
        self.assertEqual(read(f"{a}/PlugIns/Ext.appex/embedded.mobileprovision"),
                         read(f"{self.tmp}/in/profiles/dev.example.app.Ext.mobileprovision"))
        self.assertFalse(os.path.exists(f"{a}/Frameworks/A.framework/embedded.mobileprovision"))

    def test_innermost_first(self):
        signed = [line.split()[-1] for line in self.calls if line.startswith("sign ")]
        rel = [p.split("/Example.app", 1)[1].lstrip("/") or "." for p in signed]
        self.assertEqual(rel, ["Frameworks/A.framework", "Frameworks/B.framework", "Frameworks/libloose.dylib",
                               "PlugIns/Ext.appex", "."])

    def test_resource_bundles_are_not_signed(self):
        # Like Xcode, only code is signed: a resource bundle stays sealed as files by the app.
        self.assertFalse(os.path.exists(f"{self.out}/Example.app/Res.bundle/_CodeSignature"))

    def test_rcodesign_verifies_every_executable_once(self):
        verified = sorted(line.split()[-1].split("/Example.app/", 1)[1] for line in self.calls
                          if line.startswith("verify "))
        self.assertEqual(verified, ["Example", "Frameworks/A.framework/A", "Frameworks/B.framework/B",
                                    "Frameworks/libloose.dylib", "PlugIns/Ext.appex/Ext"])

    def test_no_warning_for_a_regular_app(self):
        self.assertNotIn("warning", self.stderr)

    def test_warns_about_code_outside_the_code_folders(self):
        work = f"{self.tmp}/stray"
        app = make_app(work)
        os.chmod(app, 0o755)
        write(f"{app}/Helpers/libextra.dylib", build_macho()["dylib"])
        write(f"{app}/Res.bundle/notes.txt", "not code")
        with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            s.main(self.args(f"{work}/out", app=app))
        warnings = [line for line in err.getvalue().splitlines() if "warning" in line]
        self.assertEqual(len(warnings), 1, err.getvalue())
        self.assertIn("Helpers/libextra.dylib", warnings[0])

    def test_parent_seals_the_signed_children(self):
        # The app's CodeResources holds the hashes of the extension and frameworks as signed:
        # signing a parent before its children leaves stale hashes here.
        s.verify_app(f"{self.out}/Example.app")
        cr = plistlib.loads(read(f"{self.out}/Example.app/_CodeSignature/CodeResources"))["files2"]
        for rel in ("PlugIns/Ext.appex/Ext", "PlugIns/Ext.appex/_CodeSignature/CodeResources",
                    "PlugIns/Ext.appex/embedded.mobileprovision", "Frameworks/A.framework/A"):
            self.assertEqual(cr[rel]["hash2"], hashlib.sha256(read(f"{self.out}/Example.app/{rel}")).digest(), rel)

    def test_rcodesign_verify(self):
        for rel in ("Example", "PlugIns/Ext.appex/Ext", "Frameworks/A.framework/A", "Frameworks/libloose.dylib"):
            r = subprocess.run(["rcodesign", "verify", f"{self.out}/Example.app/{rel}"], capture_output=True, text=True,
                               check=False)
            self.assertEqual(r.returncode, 0, f"{rel}: {r.stdout}{r.stderr}")

    def test_print_signature_info_shows_entitlements(self):
        r = subprocess.run(["rcodesign", "print-signature-info", f"{self.out}/Example.app/Example"],
                           capture_output=True, text=True, check=True)
        self.assertIn(f"<string>{TEAM}.dev.example.app</string>", r.stdout)
        self.assertIn("<string>production</string>", r.stdout)

    def test_ipa(self):
        with zipfile.ZipFile(f"{self.out}/Example.ipa") as z:
            names = z.namelist()
            self.assertIn("Payload/Example.app/Example", names)
            self.assertIn("Payload/Example.app/PlugIns/Ext.appex/embedded.mobileprovision", names)
            self.assertTrue(all(n.startswith("Payload/Example.app/") for n in names if n != "Payload/"), names[:3])
            self.assertEqual(z.read("Payload/Example.app/Example"), read(f"{self.out}/Example.app/Example"))
            mode = z.getinfo("Payload/Example.app/Example").external_attr >> 16
            self.assertTrue(mode & 0o111, "the executable keeps its x bit")

    def test_manifest(self):
        m = plistlib.loads(read(f"{self.out}/manifest.plist"))["items"][0]
        self.assertEqual(m["assets"][0]["url"], "https://dl.example.dev/example-1.ipa")
        self.assertEqual(m["metadata"]["bundle-identifier"], "dev.example.app")
        self.assertEqual(m["metadata"]["bundle-version"], "1.2.3")
        self.assertEqual(m["metadata"]["title"], "Example Chat")

    def test_input_app_untouched(self):
        self.assertFalse(os.path.exists(f"{self.app}/_CodeSignature"))
        self.assertFalse(os.path.exists(f"{self.app}/embedded.mobileprovision"))

    def test_verify_catches_a_changed_file(self):
        copy = f"{self.tmp}/tamper/Example.app"
        shutil.copytree(f"{self.out}/Example.app", copy, symlinks=True)
        with open(f"{copy}/PlugIns/Ext.appex/embedded.mobileprovision", "ab") as f:
            f.write(b" ")
        with self.assertRaisesRegex(s.SignError, "PlugIns/Ext.appex/embedded.mobileprovision: changed"):
            s.verify_app(copy)

    def refuses(self, *args, match, **kw):
        out = f"{self.tmp}/refused"
        shutil.rmtree(out, ignore_errors=True)
        with self.assertRaises(SystemExit) as cm, mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            s.main(self.args(out, *args, **kw))
        self.assertNotEqual(cm.exception.code, 0)
        self.assertIn(match, err.getvalue() + str(cm.exception.code))
        self.assertFalse(os.path.exists(out), "a refusal writes nothing, not even the output directory")

    def test_missing_entitlements_for_a_bundle(self):
        self.refuses(match="dev.example.app.Ext",
                     entitlements=["--entitlements", f"dev.example.app={self.tmp}/in/App.entitlements"])

    def test_no_entitlements_flag(self):
        out = f"{self.tmp}/noent"
        self.assertEqual(s.main(self.args(out, entitlements=[
            "--entitlements", f"dev.example.app={self.tmp}/in/App.entitlements",
            "--no-entitlements", "dev.example.app.Ext"])), 0)
        self.assertNotIn("com.apple.security.application-groups",
                         s.read_signature(f"{out}/Example.app/PlugIns/Ext.appex/Ext").entitlements)

    def test_missing_profile(self):
        self.refuses(match="dev.example.app.Ext", profiles=[
            "--profile", f"dev.example.app={self.tmp}/in/profiles/dev.example.app.mobileprovision"])

    def test_profile_for_an_unknown_bundle(self):
        write(f"{self.tmp}/in/stray.mobileprovision", make_profile("dev.example.stray"))
        self.refuses("--profile", f"dev.example.stray={self.tmp}/in/stray.mobileprovision", match="dev.example.stray")

    def test_entitlement_not_in_profile(self):
        write(f"{self.tmp}/in/Bad.entitlements", plistlib.dumps({**APP_ENTITLEMENTS,
                                                                 "com.apple.developer.associated-domains": ["applinks:x"]}))
        self.refuses(match="associated-domains", entitlements=[
            "--entitlements", f"dev.example.app={self.tmp}/in/Bad.entitlements",
            "--entitlements", f"dev.example.app.Ext={self.tmp}/in/Ext.entitlements"])

    def test_profiles_of_two_teams(self):
        d = f"{self.tmp}/in/twoteams"
        other_team = "ZZZZZ99999"
        write(f"{d}/dev.example.app.mobileprovision", make_profile("dev.example.app"))
        ents = {**profile_entitlements("dev.example.app.Ext"),
                "application-identifier": f"{other_team}.dev.example.app.Ext",
                "com.apple.developer.team-identifier": other_team}
        write(f"{d}/dev.example.app.Ext.mobileprovision",
              make_profile("dev.example.app.Ext", entitlements=ents, team=other_team))
        self.refuses(match="different teams", profiles=["--profiles-dir", d])

    def test_build_setting_without_a_value(self):
        self.refuses("--build-setting", "APP_SLUG", match="NAME=VALUE")

    def test_output_dir_is_the_apps_own_directory(self):
        work = f"{self.tmp}/samedir"
        app = make_app(work)
        os.chmod(app, 0o755)
        with self.assertRaises(SystemExit) as cm, mock.patch("sys.stderr", new_callable=io.StringIO):
            s.main(self.args(work, app=app))
        self.assertIn("output", str(cm.exception.code))
        self.assertTrue(os.path.isfile(f"{app}/Example"), "the input app is kept")
        self.assertFalse(os.path.exists(f"{app}/_CodeSignature"))

    def test_output_dir_inside_the_app(self):
        with self.assertRaises(SystemExit) as cm, mock.patch("sys.stderr", new_callable=io.StringIO):
            s.main(self.args(f"{self.app}/out"))
        self.assertIn("output", str(cm.exception.code))

    def test_failed_signing_leaves_no_outputs(self):
        out = f"{self.tmp}/failed"
        shutil.copytree(self.out, out, symlinks=True)  # an earlier run's outputs
        fail = f"{self.tmp}/bin/rcodesign-fails"
        write(fail, "#!/bin/sh\necho broken >&2\nexit 1\n")
        os.chmod(fail, 0o755)
        args = self.args(out, "--ipa-url", "https://dl.example.dev/example-1.ipa")
        args[args.index("--rcodesign") + 1] = fail
        with self.assertRaises(SystemExit), mock.patch("sys.stderr", new_callable=io.StringIO):
            s.main(args)
        self.assertEqual(os.listdir(out), [], "no half-signed app, and no earlier .ipa or manifest beside it")

    def test_certificate_not_in_profile(self):
        d = f"{self.tmp}/in/othercert"
        write(f"{d}/dev.example.app.mobileprovision", make_profile("dev.example.app", certs=[OTHER_CERT]))
        write(f"{d}/dev.example.app.Ext.mobileprovision", make_profile("dev.example.app.Ext"))
        self.refuses(match="certificate", profiles=["--profiles-dir", d])


@needs_tools
class Verify(unittest.TestCase):
    """verify_app's own checks, each against one changed detail of a good signature."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        app = make_app(cls.tmp)
        write(f"{cls.tmp}/in/key.p12", p12_bytes(SIGNER_KEY, SIGNER_CERT, b"pw"))
        write(f"{cls.tmp}/in/key.pass", "pw")
        write(f"{cls.tmp}/in/profiles/dev.example.app.mobileprovision", make_profile("dev.example.app"))
        write(f"{cls.tmp}/in/profiles/dev.example.app.Ext.mobileprovision", make_profile("dev.example.app.Ext"))
        write(f"{cls.tmp}/in/App.entitlements", plistlib.dumps(APP_ENTITLEMENTS))
        with mock.patch("sys.stderr", new_callable=io.StringIO):
            s.main(["sign", app, "--p12-file", f"{cls.tmp}/in/key.p12", "--p12-password-file", f"{cls.tmp}/in/key.pass",
                    "--profiles-dir", f"{cls.tmp}/in/profiles",
                    "--entitlements", f"dev.example.app={cls.tmp}/in/App.entitlements",
                    "--no-entitlements", "dev.example.app.Ext", "--output-dir", f"{cls.tmp}/out"])
        cls.app = f"{cls.tmp}/out/Example.app"
        cls.ents = {s.os.path.abspath(cls.app): s.merge_entitlements(
            APP_ENTITLEMENTS, s.Profile.load(f"{cls.tmp}/in/profiles/dev.example.app.mobileprovision"),
            "dev.example.app")}
        cls.real_read = staticmethod(s.read_signature)

    @classmethod
    def tearDownClass(cls):
        for p, dirs, _ in os.walk(cls.tmp):
            for d in dirs:
                os.chmod(os.path.join(p, d), 0o755)
        shutil.rmtree(cls.tmp)

    def verify(self, **kw):
        args = dict(expected=self.ents, team=TEAM, cert_der=der(SIGNER_CERT), rcodesign="rcodesign")
        args.update(kw)
        return s.verify_app(self.app, **args)

    def test_good(self):
        self.verify()

    def changed(self, match, rel="Example", **change):
        def fake(path):
            sig = self.real_read(path)
            if path.endswith("/" + rel):
                for k, v in change.items():
                    setattr(sig, k, v(sig) if callable(v) else v)
            return sig
        with mock.patch.object(s, "read_signature", fake), self.assertRaisesRegex(s.SignError, match):
            self.verify()

    def test_entitlements_differ_from_the_plan(self):
        planned = {k: {**v, "get-task-allow": True} for k, v in self.ents.items()}
        with self.assertRaisesRegex(s.SignError, "signed entitlements"):
            self.verify(expected=planned)

    def test_xml_entitlements_differ_from_der(self):
        self.changed("DER entitlements differ", entitlements=lambda sig: {**sig.entitlements, "get-task-allow": True})

    def test_no_der_entitlements(self):
        self.changed("DER", der_blob=None)

    def test_der_entitlements_differ(self):
        # a DER blob that its slot seals, but that says something else than the XML entitlements
        def der(sig):
            return sig.der_blob.replace(b"production", b"developmen")

        self.changed("DER entitlements differ", der_blob=der, special_slots=lambda sig: {
            **sig.special_slots, 7: hashlib.new(sig.hash_name, der(sig)).digest()[:sig.hash_size]})

    def test_identifier(self):
        self.changed("signed as", identifier="dev.example.other")

    def test_team(self):
        self.changed("team", rel="Frameworks/A.framework/A", team="ZZZZZ99999")

    def test_cms_without_the_certificate(self):
        self.changed("signing certificate is not in", cms_certs=[der(OTHER_CERT)])

    def slot(self, n, rel="Example"):
        return lambda sig: {**sig.special_slots, n: bytes(len(sig.special_slots[n]))}

    def test_code_resources_seal(self):
        self.changed("CodeResources", special_slots=self.slot(3))

    def test_info_plist_seal(self):
        self.changed("Info.plist", special_slots=self.slot(1))

    def test_entitlements_seal(self):
        self.changed("entitlements blob", special_slots=self.slot(5))

    def test_der_entitlements_seal(self):
        self.changed("DER entitlements blob", special_slots=self.slot(7))

    def test_nested_code_not_sealed_by_its_parent(self):
        real = s.code_resources

        def fake(bundle):
            raw, cr = real(bundle)
            if bundle.endswith("Example.app"):
                cr = {**cr, "files2": {k: v for k, v in cr["files2"].items() if not k.startswith("PlugIns/")}}
            return raw, cr
        with mock.patch.object(s, "code_resources", fake), self.assertRaisesRegex(s.SignError, "PlugIns/Ext.appex"):
            self.verify()

    def test_rcodesign_verify_catches_changed_code(self):
        copy = f"{self.tmp}/changed/Example.app"
        shutil.copytree(self.app, copy, symlinks=True)
        data = bytearray(read(f"{copy}/Example"))
        data[0x4000] ^= 0xFF  # code, outside the signature and the load commands
        write(f"{copy}/Example", bytes(data))
        with self.assertRaisesRegex(s.SignError, "rcodesign verify"):
            s.verify_app(copy, rcodesign="rcodesign")


@needs_tools
class Interrupted(unittest.TestCase):
    def test_sigterm_removes_the_key_copy(self):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp, True)
        app = make_app(tmp)
        write(f"{tmp}/in/key.p12", p12_bytes(SIGNER_KEY, SIGNER_CERT, b"real password"))
        write(f"{tmp}/in/key.pass", "real password\n")
        write(f"{tmp}/in/profiles/dev.example.app.mobileprovision", make_profile("dev.example.app"))
        write(f"{tmp}/in/profiles/dev.example.app.Ext.mobileprovision", make_profile("dev.example.app.Ext"))
        slow = f"{tmp}/bin/rcodesign"
        write(slow, f"#!/bin/sh\necho $$ > {tmp}/started.tmp && mv {tmp}/started.tmp {tmp}/started\nexec sleep 60\n")
        os.chmod(slow, 0o755)
        for d in ("tmpdir", "run"):
            os.mkdir(f"{tmp}/{d}", 0o700)
        code = (f"import sys; sys.path.insert(0, {os.path.dirname(os.path.abspath(s.__file__))!r}); import adhoc_sign; "
                f"adhoc_sign.main(['sign', {app!r}, '--p12-file', {tmp + '/in/key.p12'!r}, "
                f"'--p12-password-file', {tmp + '/in/key.pass'!r}, '--profiles-dir', {tmp + '/in/profiles'!r}, "
                f"'--no-entitlements', 'dev.example.app', '--no-entitlements', 'dev.example.app.Ext', "
                f"'--output-dir', {tmp + '/out'!r}, '--rcodesign', {slow!r}])")
        env = {**os.environ, "TMPDIR": f"{tmp}/tmpdir", "XDG_RUNTIME_DIR": f"{tmp}/run"}
        for sig in (signal.SIGTERM, signal.SIGHUP):
            if os.path.exists(f"{tmp}/started"):
                os.remove(f"{tmp}/started")
            p = subprocess.Popen([sys.executable, "-c", code], env=env, stderr=subprocess.PIPE)
            for _ in range(300):
                if os.path.exists(f"{tmp}/started"):
                    break
                time.sleep(0.05)
            else:
                p.kill()
                self.fail(f"rcodesign never started: {p.communicate()[1].decode()}")
            copies = [f for d in ("tmpdir", "run") for f in os.listdir(f"{tmp}/{d}")]
            self.assertTrue(copies, "the key copy exists while rcodesign runs")
            for name in os.listdir(f"{tmp}/run/{copies[0]}"):
                self.assertNotIn(b"real password", read(f"{tmp}/run/{copies[0]}/{name}"))
            p.send_signal(sig)
            _, err = p.communicate(timeout=30)
            self.assertNotEqual(p.returncode, 0)
            self.assertEqual([f for d in ("tmpdir", "run") for f in os.listdir(f"{tmp}/{d}")], [], sig)
            self.assertFalse(os.path.exists(f"{tmp}/out/Example.ipa"))
            # the rcodesign child was stopped and reaped too
            with self.assertRaises(ProcessLookupError):
                os.kill(int(read(f"{tmp}/started")), 0)


if __name__ == "__main__":
    unittest.main()
