# The mesh logic of lib/syncthing.nix, proven on a two-device example: both ends render the same
# folder set with their own paths, the fixed peer is dialled at its declared addresses, the dynamic
# one is not, self is declared without addresses, and the ignore texts keep their order.
{ pkgs, lib, syncthing }:
let
  sync = syncthing {
    port = 22000;
    devices = {
      hub = { name = "hub"; id = "AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA-AAAAAAA"; addresses = [ "192.0.2.1" ]; };
      roamer = { name = "roamer"; id = "BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB-BBBBBBB"; };
    };
    stateDirs = { hub = "/var/lib/hubsync"; roamer = "/var/lib/roamsync"; };
    folders = {
      notes = {
        label = "notes";
        paths = { hub = "/data/notes"; roamer = "/home/user/notes"; };
        dataset.roamer = "/pool/notes";
        extraIgnore = [ "(?d)/local" ];
      };
      exports = {
        label = "exports";
        paths = { hub = "/data/exports"; roamer = "/pool/exports"; };
        datasets.roamer = [ "/pool/exports" "/pool/exports/old" ];
        includeIgnore = [ "!/keep.db" ];
        type = { hub = "sendonly"; roamer = "receiveonly"; };
      };
    };
    stignoreText = "*.db";
  };
  hubDevices = sync.deviceSet "hub";
  roamDevices = sync.deviceSet "roamer";
  hubFolders = sync.foldersFor "hub";
  roamFolders = sync.foldersFor "roamer";
  ok =
    sync.listenUrls [ "192.0.2.1" ] == [ "tcp://192.0.2.1:22000" "quic://192.0.2.1:22000" ]
    && roamDevices.hub.addresses == [ "tcp://192.0.2.1:22000" "quic://192.0.2.1:22000" ]
    && hubDevices.roamer.addresses == [ ]
    && hubDevices.hub.addresses == [ ]
    && lib.attrNames hubDevices == [ "hub" "roamer" ]
    && hubDevices.roamer.id == sync.devices.roamer.id
    && sync.peersFor "hub" == [ "roamer" ]
    && lib.attrNames hubFolders == lib.attrNames roamFolders
    && hubFolders.notes.path == "/data/notes"
    && roamFolders.notes.path == "/home/user/notes"
    && hubFolders.notes.type == "sendreceive"
    && hubFolders.exports.type == "sendonly"
    && roamFolders.exports.type == "receiveonly"
    && roamFolders.exports.devices == [ "hub" ]
    && roamFolders.notes.paused == false
    && roamFolders.notes.ignorePerms
    && sync.configDirFor "roamer" == "/var/lib/roamsync/.config/syncthing"
    && sync.datasetsFor "roamer" "notes" == [ "/pool/notes" ]
    && sync.datasetsFor "hub" "notes" == [ ]
    && sync.mountsFor "roamer" == [ "/var/lib/roamsync" "/pool/exports" "/pool/exports/old" "/pool/notes" ]
    && sync.ignoreTextFor sync.folders.exports == "!/keep.db\n*.db"
    && sync.ignoreTextFor sync.folders.notes == "*.db\n(?d)/local"
    && (sync.folderIgnoresFor "roamer").notes == { path = "/home/user/notes"; text = "*.db\n(?d)/local"; };
  script = sync.installStignoreFor pkgs "hub";
in
if ok then
  pkgs.runCommand "nixshare-syncthing-mesh" { } ''
    grep -F '/data/notes/.stignore' ${script} >/dev/null
    grep -F '/data/exports/.stignore' ${script} >/dev/null
    touch $out
  ''
else
  throw "nixshare syncthing mesh logic FAILED (lib/syncthing.nix against checks/syncthing-mesh.nix)"
