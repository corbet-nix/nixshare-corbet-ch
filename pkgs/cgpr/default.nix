# SPDX-License-Identifier: MIT OR Apache-2.0
# cgpr (keeps identical Git clone trees on several machines in step): built from its own repository (the `cgpr` flake
# input, its Cargo.lock), `cargo test` in the check phase on scratch repositories with a local peer (no network, no ssh).
{ lib, rustPlatform, makeWrapper, git, openssh, src }:
let
  name = "cgpr";
in
rustPlatform.buildRustPackage {
  pname = name;
  version = (lib.importTOML "${src}/Cargo.toml").package.version;

  inherit src;
  cargoLock.lockFile = "${src}/Cargo.lock";
  cargoBuildFlags = [ "--locked" ];
  cargoTestFlags = [ "--locked" ];

  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [ git ];
  doCheck = true;

  # git does the object work and ssh carries the peer connection; the tool ships no crypto of its own.
  postInstall = ''
    wrapProgram $out/bin/${name} --suffix PATH : ${lib.makeBinPath [ git openssh ]}
  '';

  meta.mainProgram = name;
}
