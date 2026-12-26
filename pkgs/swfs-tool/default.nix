# swfs-tool: the outcome check of an S3 gateway (`swfs-tool verify-s3`) and the gate and rolling apply of a SeaweedFS cluster: the released static binary
# of cswd (corbet-infra/chqf, directory cswd/), from the package registry, fetched by version and checksum; nothing is compiled here. To move to a new release, change `version` and `hash` together: the
# hash is the release's SHA256SUMS line for the asset, as SRI (`nix hash convert --hash-algo sha256 --to sri <hex>`).
{ lib, stdenvNoCC, fetchurl, makeWrapper, git, sops, coreutils }:
let
  name = "swfs-tool";
  version = "0.2.0";
in
stdenvNoCC.mkDerivation {
  pname = name;
  inherit version;

  src = fetchurl {
    url = "https://git.corbet.ch/api/packages/corbet-infra/generic/cswd/${version}/${name}-v${version}-x86_64-unknown-linux-musl";
    hash = "sha256-OUs2NododMb/cnT6/g7cm7BGS3g+a5B9JEB424YkeaQ=";
  };

  dontUnpack = true;
  dontBuild = true;
  # the binary stays byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;
  nativeBuildInputs = [ makeWrapper ];

  # The tool spawns sops, git, date and ./run (which needs `nix` from the caller's PATH, so the PATH is extended, not replaced).
  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/libexec/${name}
    makeWrapper $out/libexec/${name} $out/bin/${name} --suffix PATH : ${lib.makeBinPath [ git sops coreutils ]}
    runHook postInstall
  '';

  meta = {
    mainProgram = name;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
