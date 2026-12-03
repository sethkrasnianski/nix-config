# Run prebuilt, dynamically linked Linux binaries that expect a standard
# loader at /lib64/ld-linux-x86-64.so.2, such as native executables shipped
# in npm packages (oxlint's type checker `tsrs`) and Playwright's browsers.
# Without it, NixOS's stub loader refuses them. Add libraries here when a
# tool fails on a missing shared object.
{ ... }:

{
  programs.nix-ld.enable = true;
}
