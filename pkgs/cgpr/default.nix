# SPDX-License-Identifier: MIT OR Apache-2.0
# cgpr (keeps identical Git clone trees on several machines in step): the released static binary of cgpr, cut from corbet-forge/cidf,
# fetched by version and checksum; nothing is compiled here. Both are in pins.json at the repository root, which the
# dependency bot writes; checks/pins.nix downloads and compares it.
{ lib, stdenvNoCC, fetchurl, makeWrapper, git, openssh }:
let
  name = "cgpr";
  pin = (builtins.fromJSON (builtins.readFile ../../pins.json)).cgpr;
in
stdenvNoCC.mkDerivation {
  pname = name;
  inherit (pin) version;

  src = fetchurl { inherit (pin) url sha256; };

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
