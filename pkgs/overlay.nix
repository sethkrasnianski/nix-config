# Packages not in nixpkgs, added to every host via modules/common.nix
# (NixOS) and modules/darwin.nix (macOS). Imported by both rather than
# duplicated, same rule as everything else in this repo.
final: prev: {
  prime-agent = final.callPackage ./prime-agent { };
  synergy3 = final.callPackage ./synergy3 { };

  # Our nixpkgs pin lags Claude Code releases. Its derivation takes its version
  # and platform checksums from one overridable `manifest` argument, so swapping
  # just the manifest is equivalent to taking the newer package without fetching
  # another nixpkgs tree. Values are from Anthropic's compressed release manifest
  # (the plain manifest has different checksums):
  # https://downloads.claude.ai/claude-code-releases/2.1.328/manifest.zst.json.
  # Drop this override once a routine `nix flake update` reaches claude-code 2.1.328.
  claude-code = prev.claude-code.override {
    manifest = {
      version = "2.1.328";
      platforms = {
        # keys are "${hostPlatform.node.platform}-${hostPlatform.node.arch}"
        linux-x64 = {
          binary = "claude.zst";
          checksum = "10f24c9cfcbf3c586e6d281815dce9b561eb8acc6b8c0f26b8f0af5e56fa7605";
        };
        linux-arm64 = {
          binary = "claude.zst";
          checksum = "c92f528d76713f97e5c7f443fc2459670a833182cb4314575ec939dadb4c77b5";
        };
        darwin-arm64 = {
          binary = "claude.zst";
          checksum = "5c1e357bada5a66373e0705cb0e1213d3e49d086de0dcc11892e3063bc9da5dc";
        };
      };
    };
  };

  # Keep Linux's source build and update the wrapper and security metadata together.
  # The source checksum comes from Mozilla's release SHA512SUMS.
  firefox-unwrapped = prev.firefox-unwrapped.overrideAttrs (
    finalAttrs: old: {
      version = "157.0.1";
      src = final.fetchurl {
        url = "mirror://mozilla/firefox/releases/${finalAttrs.version}/source/firefox-${finalAttrs.version}.source.tar.xz";
        sha512 = "c019202b2f87d25b3605bbf7266f3bb4d59745e48536f297d3f00cc3524a1cd2eba416a5a3cd0ecee6b0762d0f35bf3c5fcce286ebc7bc741263bebd0f102858";
      };
      passthru = old.passthru // {
        inherit (finalAttrs) version;
      };
      meta = old.meta // {
        changelog = "https://www.firefox.com/en-US/firefox/${finalAttrs.version}/releasenotes/";
        identifiers = old.meta.identifiers // {
          cpeParts = old.meta.identifiers.cpeParts // {
            inherit (finalAttrs) version;
          };
          purlParts = old.meta.identifiers.purlParts // {
            spec = "firefox@${finalAttrs.version}";
          };
        };
      };
    }
  );

  # Read the pinned Mozilla checksums to preserve every platform and locale choice.
  # The inherited macOS package keeps the unwrapped, signed application bundle.
  # No base package uses this on macOS. A context installs it. Use the unwrapped
  # build, not firefox-bin: the firefox-bin wrapper's CFBundleExecutable is a
  # bash script that execs the binary in a different store bundle, so the
  # open-URL Apple Events LaunchServices sends never reach the process and every
  # link opens a blank window.
  firefox-bin-unwrapped = prev.firefox-bin-unwrapped.override {
    generated =
      let
        version = "157.0.1";
        baseUrl = "https://archive.mozilla.org/pub/firefox/releases/${version}";
        checksums = builtins.readFile (
          builtins.fetchurl {
            url = "${baseUrl}/SHA256SUMS";
            sha256 = "16e808f33acfacfe6922ac182f1086faeb143970d61e2a11e55c422b8b33b316";
          }
        );
        matches = builtins.filter (match: match != null) (
          map (builtins.match "([0-9a-f]{64})  ((linux-[^/]+|mac)/([^/]+)/(firefox-.+[.]tar[.]xz|Firefox .+[.]dmg))") (
            final.lib.splitString "\n" checksums
          )
        );
      in
      {
        inherit version;
        sources = map (match: {
          url = "${baseUrl}/${builtins.elemAt match 1}";
          sha256 = builtins.elemAt match 0;
          arch = builtins.elemAt match 2;
          locale = builtins.elemAt match 3;
        }) matches;
      };
  };

  # Build Teleport with Go 1.26. Its github.com/charlievieth/strcase dependency
  # panics at startup unless its Unicode tables match the compiler's
  # unicode.Version, and Go 1.27 moved from 15.0.0 to 17.0.0. The panic is in
  # package init, so every Teleport binary fails, not only the install check.
  # `teleport` is an alias for `teleport_18`, so this covers both.
  # Drop this override once a routine `nix flake update` reaches nixpkgs commit
  # 38a57aadea65 ("teleport_18: fix build by pinning Go 1.26").
  teleport_18 = prev.teleport_18.override {
    buildGoModule = final.buildGo126Module;
  };

  # Use the Codex 0.167.0 package from the nixpkgs-unstable registry channel.
  # Its pinned package set keeps the daemon, voice, and V8 runtimes compatible.
  codex =
    let
      codexPkgs =
        import
          (builtins.fetchTarball {
            url = "https://releases.nixos.org/nixpkgs/nixpkgs-26.11pre1109744.4fe25e12eb9f/nixexprs.tar.zst";
            sha256 = "sha256-4/Yzr1fWTh/zBAR1tR84ZQ1Zhmor8AXwgD4AS7sPn60=";
          })
          {
            inherit (prev.stdenv.hostPlatform) system;
          };
    in
    codexPkgs.codex;
}
