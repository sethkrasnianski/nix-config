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

  # Use the Codex 0.169.0 package from the nixpkgs-unstable registry channel.
  # Its pinned package set keeps the daemon, voice, and V8 runtimes compatible.
  codex =
    let
      codexPkgs =
        import
          (builtins.fetchTarball {
            url = "https://releases.nixos.org/nixpkgs/nixpkgs-26.11pre1122334.e21fec321d73/nixexprs.tar.zst";
            sha256 = "sha256-i4bQ1+DYOg+08KQNJDtmhTlFnn1DYUMKGzVOfBt23mQ=";
          })
          {
            inherit (prev.stdenv.hostPlatform) system;
          };
    in
    codexPkgs.codex;
}
