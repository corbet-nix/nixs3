# czfs: here for `czfs attach` (modules/rclone-volumes, lxcPassThrough): the released static binary of czfs (corbet-infra/chqf, directory czfs/), from
# the release, fetched by version and checksum; nothing is compiled here. To move to a new release, change `version` and `hash` together: the hash is
# the release's SHA256SUMS line for the asset, as SRI (`nix hash convert --hash-algo sha256 --to sri <hex>`).
{ lib, stdenvNoCC, fetchurl }:
let
  version = "0.3.0";
in
stdenvNoCC.mkDerivation {
  pname = "czfs";
  inherit version;

  src = fetchurl {
    url = "https://git.corbet.ch/corbet-infra/chqf/releases/download/czfs-v${version}/czfs-v${version}-x86_64-unknown-linux-musl";
    hash = "sha256-Jf/5GqQ6bCl1DqAj4uQut7p+Sx5YCVaXXJUqDfhe8JE=";
  };

  dontUnpack = true;
  dontBuild = true;
  # the binary stays byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/bin/czfs
    runHook postInstall
  '';

  meta = {
    mainProgram = "czfs";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
