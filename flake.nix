{
  description = "Build, sign and install iOS apps on NixOS without a Mac (packages omarchy-apple-dev)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # pymobiledevice3 & co. from python/uv.lock (nixpkgs has 7.7.0; upstream needs 11.26+)
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # The scripts that do the user-space part (xtool, SDK, signing, device runs).
    upstream = {
      url = "github:joshuaswarren/omarchy-apple-dev/172e28cff7b6d5adebfa49f93957d6a864378dfb";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      upstream,
      pyproject-nix,
      uv2nix,
      pyproject-build-systems,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];
      # Unfree: only the SDK built from the user's own Xcode.xip.
      forAll =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
              config.allowUnfreePredicate =
                p:
                builtins.elem (nixpkgs.lib.getName p) [
                  "ios-sdk"
                  "Xcode_27.2.xip"
                ];
            }
          )
        );
    in
    {
      # The packages, built with this flake's nixpkgs (the tools need its exact
      # toolchain and FHS environment), under apple-dev-* names.
      overlays.default =
        final: prev:
        let
          p = self.packages.${final.stdenv.hostPlatform.system};
        in
        nixpkgs.lib.optionalAttrs (p ? apple-dev) {
          apple-dev = p.apple-dev;
          apple-dev-usbmuxd = p.usbmuxd;
          apple-dev-ipsw = p.ipsw;
        }
        // nixpkgs.lib.optionalAttrs (p ? sim-lease) {
          apple-dev-sim-lease = p.sim-lease;
        };

      packages = forAll (
        pkgs:
        if pkgs.stdenv.hostPlatform.isDarwin then
          let
            simslim = pkgs.callPackage ./pkgs/simslim.nix { };
            sim-lease = pkgs.callPackage ./pkgs/sim-lease.nix { inherit simslim; };
          in
          {
            inherit sim-lease;
            default = sim-lease;
          }
        else
          let
            swift = pkgs.callPackage ./pkgs/swift.nix { };
            mkFHSEnv = pkgs.callPackage ./pkgs/fhs-env.nix { inherit swift; };
            mkSwiftPM = pkgs.callPackage ./pkgs/swiftpm.nix { };
            tools = pkgs.callPackage ./pkgs/tools.nix { inherit mkSwiftPM upstream; };
            ipsw = pkgs.callPackage ./pkgs/ipsw.nix { };
            python-env = pkgs.callPackage ./pkgs/python.nix {
              inherit pyproject-nix uv2nix pyproject-build-systems;
            };
            upstream-patched = pkgs.callPackage ./pkgs/upstream.nix { src = upstream; };
            ios-sdk =
              (pkgs.callPackage ./pkgs/ios-sdk.nix {
                inherit (tools) xtool open-apple-macros actool;
                upstream = upstream-patched;
              }).overrideAttrs
                (old: {
                  # Needs Xcode.xip, so not in `checks`:
                  #   nix build .#ios-sdk.tests.debug-cxx-interop
                  passthru = (old.passthru or { }) // {
                    tests.debug-cxx-interop = pkgs.runCommand "debug-cxx-interop" { } ''
                      bash ${./tests/debug-cxx-interop.sh} ${swift} ${ios-sdk}/darwin.artifactbundle
                      touch $out
                    '';
                  };
                });
            xcbuild = pkgs.callPackage ./pkgs/xcbuild.nix { };
            adhoc-sign = pkgs.callPackage ./pkgs/adhoc-sign.nix { };
            apple-dev = pkgs.callPackage ./pkgs/fhs.nix {
              inherit mkFHSEnv;
              flakeSrc = self.outPath;
              upstream = upstream-patched;
              # first on PATH: python-env's python3 has cryptography for upstream's tools
              tools = [
                python-env
                tools.xtool
                ipsw
                pkgs.rcodesign
                xcbuild
                adhoc-sign
              ];
            };
          in
          {
            inherit
              swift
              ipsw
              python-env
              upstream-patched
              apple-dev
              ios-sdk
              xcbuild
              adhoc-sign
              ;
            inherit (tools) xtool open-apple-macros actool;
            usbmuxd = pkgs.callPackage ./pkgs/usbmuxd-service.nix { };
            default = apple-dev;
          }
      );

      # One command each, no NixOS module needed:
      #   nix run github:m9tdev/nix-apple-dev                 shell (or: … -- CMD ARGS)
      #   nix run github:m9tdev/nix-apple-dev#setup           toolchain + SDK in $HOME
      #   sudo nix run github:m9tdev/nix-apple-dev#usbmuxd    USB service (once per boot)
      apps = forAll (
        pkgs:
        let
          p = self.packages.${pkgs.stdenv.hostPlatform.system};
          mkApp = program: description: {
            type = "app";
            inherit program;
            meta.description = description;
          };
        in
        if pkgs.stdenv.hostPlatform.isDarwin then
          {
            default = mkApp "${p.sim-lease}/bin/sim-lease" "Lease a slim iOS simulator and run a command";
            sim-lease = mkApp "${p.sim-lease}/bin/sim-lease" "Lease a slim iOS simulator and run a command";
          }
        else
          {
            default = {
              type = "app";
              program = "${p.apple-dev}/bin/apple-dev";
              meta.description = "Open the apple-dev shell, or run one command in it";
            };
            setup = {
              type = "app";
              program = "${p.apple-dev}/bin/apple-dev-setup";
              meta.description = "Build the iOS SDK from Xcode_27.2.xip in the Nix store and link it for SwiftPM";
            };
            usbmuxd = {
              type = "app";
              program = "${p.usbmuxd}/bin/apple-dev-usbmuxd";
              meta.description = "Start usbmuxd for an iPhone on USB (as root, until the next reboot)";
            };
            adhoc-sign = {
              type = "app";
              program = "${p.adhoc-sign}/bin/apple-dev-adhoc-sign";
              meta.description = "Sign an iOS app for ad hoc distribution: .ipa and install manifest";
            };
          }
      );

      formatter = forAll (pkgs: pkgs.nixfmt-tree);

      # Everything that builds without Apple's files (ios-sdk needs Xcode.xip).
      checks = forAll (
        pkgs:
        let
          p = self.packages.${pkgs.stdenv.hostPlatform.system};
          formatting = pkgs.runCommand "formatting" { nativeBuildInputs = [ pkgs.nixfmt ]; } ''
            cd ${self}
            nixfmt --check $(find . -name '*.nix')
            touch $out
          '';
        in
        if pkgs.stdenv.hostPlatform.isDarwin then
          {
            inherit (p) sim-lease;
            inherit formatting;
            sim-lease-runs = pkgs.runCommand "sim-lease-runs" { } ''
              ${p.sim-lease}/bin/sim-lease --help | grep -q 'SIM_UDID'
              touch $out
            '';
            sim-lease-protected = pkgs.runCommand "sim-lease-protected" { } ''
              bash ${./tests/sim-lease-protected.sh} ${p.sim-lease}/bin/sim-lease
              touch $out
            '';
            sim-lease-devices =
              pkgs.runCommand "sim-lease-devices"
                {
                  nativeBuildInputs = [
                    pkgs.coreutils
                    pkgs.jq
                    pkgs.util-linux
                  ];
                }
                ''
                  bash ${./tests/sim-lease-devices.sh} ${p.sim-lease}/bin/sim-lease
                  touch $out
                '';
            # The same script with simslim replaced by the test's stateful fake.
            sim-lease-recovery =
              let
                fakeSimslim = pkgs.writeShellScriptBin "simslim" ''
                  exec "''${FAKE_SIMSLIM:?simslim is not stubbed in this test}" "$@"
                '';
                sim-lease = p.sim-lease.override { simslim = fakeSimslim; };
              in
              pkgs.runCommand "sim-lease-recovery"
                {
                  nativeBuildInputs = [
                    pkgs.coreutils
                    pkgs.jq
                    pkgs.util-linux
                  ];
                }
                ''
                  bash ${./tests/sim-lease-recovery.sh} ${sim-lease}/bin/sim-lease
                  touch $out
                '';
            sim-lease-guard =
              let
                fakeSimslim = pkgs.writeShellScriptBin "simslim" ''
                  exec "''${FAKE_SIMSLIM:?simslim is not stubbed in this test}" "$@"
                '';
                sim-lease = p.sim-lease.override { simslim = fakeSimslim; };
              in
              pkgs.runCommand "sim-lease-guard"
                {
                  nativeBuildInputs = [
                    pkgs.coreutils
                    pkgs.jq
                    pkgs.python3
                    pkgs.util-linux
                  ];
                }
                ''
                  bash ${./tests/sim-lease-guard.sh} ${sim-lease}/bin/sim-lease
                  touch $out
                '';
            # The protected device set: move, undo, clone from it, guard.
            sim-lease-protected-set =
              let
                fakeSimslim = pkgs.writeShellScriptBin "simslim" ''
                  exec "''${FAKE_SIMSLIM:?simslim is not stubbed in this test}" "$@"
                '';
                sim-lease = p.sim-lease.override { simslim = fakeSimslim; };
              in
              pkgs.runCommand "sim-lease-protected-set"
                {
                  nativeBuildInputs = [
                    pkgs.coreutils
                    pkgs.findutils
                    pkgs.gnutar
                    pkgs.gzip
                    pkgs.jq
                    pkgs.util-linux
                  ];
                }
                ''
                  bash ${./tests/sim-lease-protected-set.sh} ${sim-lease}/bin/sim-lease
                  touch $out
                '';
          }
        else
          {
            inherit (p)
              xtool
              actool
              open-apple-macros
              python-env
              ipsw
              upstream-patched
              apple-dev
              usbmuxd
              xcbuild
              adhoc-sign
              ;
            # An Icon Composer icon with an extended-srgb background (what Icon
            # Composer's color picker writes) keeps its color in the home-screen PNG;
            # one with a color actool can't read compiles with a warning on stderr.
            actool-icon-colors =
              pkgs.runCommand "actool-icon-colors" { nativeBuildInputs = [ pkgs.python3 ]; }
                ''
                  python3 ${./tests/actool-icon-colors.py} ${p.actool}/bin/actool
                  touch $out
                '';
            # Entitlements merge, profile checks, nested signing with rcodesign on Mach-O
            # files linked here (clang and ld64.lld, no SDK), the .ipa and the manifest.
            adhoc-sign-tests =
              pkgs.runCommand "adhoc-sign-tests"
                {
                  nativeBuildInputs = [
                    pkgs.rcodesign
                    pkgs.llvmPackages.clang-unwrapped
                    pkgs.lld
                    pkgs.bash
                  ];
                  ADHOC_SIGN_REQUIRE_TOOLS = "1";
                }
                ''
                  ${p.adhoc-sign.python}/bin/python3 ${./adhoc-sign}/test_adhoc_sign.py -v
                  ${p.adhoc-sign}/bin/apple-dev-adhoc-sign --help | grep -q fetch-profiles
                  touch $out
                '';
            # the xcodeproj gem loads, the settings resolver and header maps work, and
            # incremental builds redo what changed (with the toolchain's clang and llvm-ar)
            xcbuild-runs = pkgs.runCommand "xcbuild-runs" { } ''
              ${p.xcbuild}/bin/apple-dev-xcbuild --help | grep -q workspace-dir
              ${pkgs.ruby.withPackages (ps: [ ps.xcodeproj ])}/bin/ruby -e 'require "xcodeproj"'
              PATH=${p.swift}/usr/bin:$PATH ${pkgs.python3}/bin/python3 ${./xcbuild}/test_xcbuild.py
              touch $out
            '';
            # Upstream ibtool's golden self-test and its React Native launch screen test.
            ibtool-golden = pkgs.runCommand "ibtool-golden" { } ''
              ${pkgs.python3}/bin/python3 ${p.upstream-patched}/tools/ibtool --self-test
              ${pkgs.python3}/bin/python3 ${p.upstream-patched}/tests/test_ibtool_react_native.py
              touch $out
            '';
            xtool-runs = pkgs.runCommand "xtool-runs" { } ''
              ${p.xtool}/bin/xtool --help | grep -q "Cross-platform Xcode replacement"
              touch $out
            '';
            # The patched toolchain, outside any FHS environment: compile, link
            # and run a Linux program with Foundation, and start lldb.
            swift-runs = pkgs.runCommand "swift-runs" { } ''
              export HOME=$TMPDIR SDKROOT=${p.swift}/sysroot
              echo 'import Foundation; print("swift ok", ProcessInfo.processInfo.processorCount > 0)' > hello.swift
              ${p.swift}/usr/bin/swiftc hello.swift -o hello
              ./hello | grep -qx "swift ok true"
              ${p.swift}/usr/bin/lldb --version | grep -q "lldb version"
              touch $out
            '';
            python-imports = pkgs.runCommand "python-imports" { } ''
              ${p.python-env}/bin/python3 -c "import pymobiledevice3, cryptography, lzfse; from pymobiledevice3.services.installation_proxy import InstallationProxyService"
              ${p.python-env}/bin/pymobiledevice3 version > $out
            '';
            inherit formatting;
          }
      );

      nixosModules.default = import ./modules/nixos.nix self;
      homeManagerModules.default = import ./modules/home-manager.nix self;
    };
}
