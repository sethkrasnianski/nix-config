# The `ant` CLI for the Claude API. It is not in nixpkgs (nixpkgs' `ant` is
# Apache Ant). Upstream ships static Go binaries, so no patching is needed.
# Hashes come from the release's ant_X.Y.Z_checksums.txt.
{
  lib,
  stdenv,
  fetchurl,
  unzip,
  installShellFiles,
  versionCheckHook,
  writableTmpDirAsHomeHook,
}:
let
  sources = {
    x86_64-linux = {
      platform = "linux_amd64.tar.gz";
      hash = "sha256-p7UZpgOdxNKljbJSX09+jQB36tHF7atzh4Vs6fP/fNY=";
    };
    aarch64-linux = {
      platform = "linux_arm64.tar.gz";
      hash = "sha256-v7oCse7h/UisDegdE67yM7+VYaXidgkDY0l5QMfj+y4=";
    };
    aarch64-darwin = {
      platform = "macos_arm64.zip";
      hash = "sha256-Yi4hq6bt/xPj2QpAB6QYqhfOToXjPQFyuM1YQ78TDaY=";
    };
  };
  source = sources.${stdenv.hostPlatform.system};
in
stdenv.mkDerivation (finalAttrs: {
  pname = "anthropic-cli";
  version = "2.16.0";

  src = fetchurl {
    url = "https://github.com/anthropics/anthropic-cli/releases/download/v${finalAttrs.version}/ant_${finalAttrs.version}_${source.platform}";
    inherit (source) hash;
  };

  sourceRoot = ".";
  nativeBuildInputs = [ installShellFiles ] ++ lib.optionals stdenv.hostPlatform.isDarwin [ unzip ];

  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 ant "$out/bin/ant"
    installShellCompletion --bash completions/ant.bash --fish completions/ant.fish --zsh completions/ant.zsh
    installManPage man/man1/ant.1.gz
    runHook postInstall
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [
    versionCheckHook
    writableTmpDirAsHomeHook
  ];
  versionCheckKeepEnvironment = [ "HOME" ];
  versionCheckProgramArg = "--version";

  meta = {
    description = "Command-line client for the Claude API";
    homepage = "https://github.com/anthropics/anthropic-cli";
    changelog = "https://github.com/anthropics/anthropic-cli/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "ant";
    platforms = builtins.attrNames sources;
  };
})
