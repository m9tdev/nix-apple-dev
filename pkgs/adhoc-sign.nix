# apple-dev-adhoc-sign: sign a built iOS app for ad hoc distribution (an .ipa and an
# itms-services manifest), with each target's own entitlements checked against its
# provisioning profile. A plain Nix program: it does not need the apple-dev FHS environment.
{
  lib,
  stdenvNoCC,
  makeWrapper,
  python3,
  rcodesign,
}:

let
  python = python3.withPackages (ps: [ ps.cryptography ]);
in
stdenvNoCC.mkDerivation {
  pname = "apple-dev-adhoc-sign";
  version = "0.1.0";
  src = ../adhoc-sign;
  nativeBuildInputs = [ makeWrapper ];
  installPhase = ''
    runHook preInstall
    mkdir -p $out/libexec/adhoc-sign $out/bin
    cp adhoc_sign.py $out/libexec/adhoc-sign/
    makeWrapper ${python}/bin/python3 $out/bin/apple-dev-adhoc-sign \
      --add-flags $out/libexec/adhoc-sign/adhoc_sign.py \
      --prefix PATH : ${lib.makeBinPath [ rcodesign ]}
    runHook postInstall
  '';
  passthru = { inherit python; };
  meta = {
    description = "Sign an iOS app for ad hoc distribution on Linux, with per-target entitlements";
    license = lib.licenses.mit;
    mainProgram = "apple-dev-adhoc-sign";
    platforms = lib.platforms.linux;
  };
}
