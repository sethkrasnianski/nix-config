# Packages not in nixpkgs, added to every host via modules/common.nix
# (NixOS) and modules/darwin.nix (macOS). Imported by both rather than
# duplicated, same rule as everything else in this repo.
final: prev: {
  prime-agent = final.callPackage ./prime-agent { };
  synergy3 = final.callPackage ./synergy3 { };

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
