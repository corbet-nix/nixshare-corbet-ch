# SPDX-License-Identifier: MIT OR Apache-2.0
# cgpr (keeps identical Git clone trees on several machines in step): the released static binary of corbet-cid/cgpr,
# fetched by version and checksum; nothing is compiled here. To move to a new release, change `version` and `hash`
# together: the hash is the release's SHA256SUMS line for the asset, as SRI (`nix hash convert --hash-algo sha256 <hex>`).
{ lib, stdenvNoCC, fetchurl, makeWrapper, git, openssh }:
let
  name = "cgpr";
  version = "0.1.3";
in
stdenvNoCC.mkDerivation {
  pname = name;
  inherit version;

  src = fetchurl {
    url = "https://git.corbet.ch/corbet-cid/cgpr/releases/download/v${version}/cgpr-v${version}-x86_64-unknown-linux-musl";
    hash = "sha256-WRU1HjEjBpwFxp36z3d90hHYnoY13J8KkEDku8qilCM=";
  };

  dontUnpack = true;
  dontBuild = true;
  # the binary stays byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;
  nativeBuildInputs = [ makeWrapper ];

  # git does the object work and ssh carries the peer connection; the tool ships no crypto of its own.
  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/libexec/${name}
    makeWrapper $out/libexec/${name} $out/bin/${name} --suffix PATH : ${lib.makeBinPath [ git openssh ]}
    runHook postInstall
  '';

  meta = {
    mainProgram = name;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
