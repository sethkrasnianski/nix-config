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
  # https://downloads.claude.ai/claude-code-releases/2.1.312/manifest.zst.json.
  # Drop this override once a routine `nix flake update` reaches claude-code 2.1.312.
  claude-code = prev.claude-code.override {
    manifest = {
      version = "2.1.312";
      platforms = {
        # keys are "${hostPlatform.node.platform}-${hostPlatform.node.arch}"
        linux-x64 = {
          binary = "claude.zst";
          checksum = "6fb9e329947c003740be888f98db1aecaa238d6c7d9ceef8581eb71d5a59480b";
        };
        linux-arm64 = {
          binary = "claude.zst";
          checksum = "863ee1d2a91a39ee22fa13322582e4c3fb45bfb4739b22ec7e396dde694d8581";
        };
        darwin-arm64 = {
          binary = "claude.zst";
          checksum = "7d759495d011057b6e8b8ee911c5be3cd36e9491c71a4ab194a425cdb1418073";
        };
      };
    };
  };

  # Use the Codex 0.165.0 package from the nixpkgs-unstable registry channel.
  # Its pinned package set keeps the daemon, voice, and V8 runtimes compatible.
  codex =
    let
      codexPkgs =
        import
          (builtins.fetchTarball {
            url = "https://releases.nixos.org/nixpkgs/nixpkgs-26.11pre1104102.e62746b0b472/nixexprs.tar.zst";
            sha256 = "sha256-GYpArmwi/iMuX2ov31oCBhAXRMJdNX9kOl2LZHCuR6M=";
          })
          {
            inherit (prev.stdenv.hostPlatform) system;
          };
    in
    codexPkgs.codex;

  # Go 1.26.11 refuses to link Teleport's Rust RDP client: it rejects the
  # `-l:librdp_client.a` cgo flag and the LLVM bitcode inside the archive. The
  # client only serves Windows desktops from a Teleport agent, which no host
  # here runs; tsh and tctl do not use it. Drop this once nixpkgs' Teleport
  # builds with the RDP client again.
  teleport_18 = prev.teleport_18.override { withRdpClient = false; };
}
