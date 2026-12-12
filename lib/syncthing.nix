# lib/syncthing.nix -- the logic of a declared Syncthing mesh, without one value of its own.
#
# The Syncthing corner of nixshare (see modules/core.nix) declares that a host is a PEER. This
# file is the next step for a consumer who declares the WHOLE mesh in one place: every device,
# every folder and every path on every end come from ONE values set, and each end renders its
# own `services.syncthing.settings` from it. Two ends rendered from one set cannot disagree on a
# device ID, a folder ID, a path or a folder type, which is the failure a hand-kept pair of
# configs produces.
#
#   sync = nixshare.lib.syncthing values;   # -> values // the functions below
#
# The values (all the consumer's own; nothing here has a default):
#
#   port          the one Syncthing port of every device (tcp and quic on the same number)
#   devices       <device> -> { name; id; addresses ? [ ] }
#                   name       Syncthing's device label
#                   id         the device ID (public: it is what a peer names when it trusts the device)
#                   addresses  the addresses a FIXED peer binds and is dialled at; a device without
#                              them is dynamic (its peers wait for it to connect)
#   stateDirs     <device> -> the state directory of that device's system service
#   folders       <folder id> -> {
#                   label;                   Syncthing's display label
#                   paths.<device>;          the folder root on each end
#                   dataset.<device> ?;      the one dataset a root is bound from on that end
#                   datasets.<device> ?;     or: every dataset the root spans on that end
#                   type.<device> ?;         "sendonly" / "receiveonly"; default "sendreceive"
#                   includeIgnore ? [ ];     patterns placed BEFORE the shared ignore list
#                   extraIgnore ? [ ];       patterns placed AFTER it
#                 }
#   stignoreText  the shared ignore list, written verbatim into every folder's .stignore
#
# Device keys are never generated or copied here: each device creates its own at its first
# start, and only the public ID is declared.
values:
let
  inherit (values) port devices folders stateDirs stignoreText;
  self = values // rec {
    # Listen URLs for an address list: TCP first, then QUIC on the same address.
    listenUrls = addrs: map (a: "tcp://${a}:${toString port}") addrs ++ map (a: "quic://${a}:${toString port}") addrs;

    # Every end declares every OTHER device: Syncthing accepts a connection only from a device it
    # knows. Whether it also DIALS that device is a separate question -- see addressesFor.
    peersFor = host: builtins.filter (n: n != host) (builtins.attrNames devices);

    # A device's dial addresses: the declared ones of a fixed peer, none for a dynamic device
    # (with discovery and relays off, its peers simply wait for it to connect).
    addressesFor = device: listenUrls (devices.${device}.addresses or [ ]);

    # The `services.syncthing.settings.devices` value for one end of the mesh: every peer AND the end
    # itself. The nixpkgs module's merge step deletes every device the running config has that the
    # declared set does not name, and the running config always contains the local device: an
    # undeclared self is deleted at every start, and Syncthing answers by pausing every peer and
    # every folder until someone unpauses them by hand. Self carries no addresses and is NOT in any
    # folder's device list (`peersFor`): Syncthing adds the local device to every folder itself.
    deviceSet = host: builtins.listToAttrs (map
      (d: {
        name = d;
        value = {
          inherit (devices.${d}) name id;
          addresses = if d == host then [ ] else addressesFor d;
          paused = false; # see foldersFor: the config defaults must never decide this
        };
      })
      (builtins.attrNames devices));

    # The state directory of one end, and the config directory of a system service inside it
    # (the nixpkgs module's default layout).
    stateDirFor = host: stateDirs.${host};
    configDirFor = host: "${stateDirFor host}/.config/syncthing";

    # The datasets a folder root depends on at one end: its `datasets` list, else its one `dataset`.
    # An unmounted dataset is an empty directory that Syncthing would scan and propagate as
    # deletions, so the service of that end must wait for every one of them.
    datasetsFor = host: id:
      let f = folders.${id};
      in if f ? datasets.${host} then f.datasets.${host}
         else builtins.filter (p: p != null) [ (f.dataset.${host} or null) ];

    # The mountpoints one end's service must wait for: its state plus every folder dataset.
    mountsFor = host: [ (stateDirFor host) ] ++ builtins.concatMap (datasetsFor host)
      (builtins.attrNames folders);

    # The text of ONE folder's .stignore: the shared list plus that folder's own additions.
    # Syncthing 2.x has no per-folder config field for patterns: .stignore IS the mechanism (and is
    # itself never synchronised), so "the same on both ends" means one text and one install step per
    # end. `includeIgnore` goes BEFORE the shared list: Syncthing takes the first matching pattern,
    # so an `!` include only beats a later exclude when it comes first.
    ignoreTextFor = f:
      (if (f.includeIgnore or [ ]) == [ ]
       then ""
       else builtins.concatStringsSep "\n" (f.includeIgnore) + "\n")
      + stignoreText
      + (if (f.extraIgnore or [ ]) == [ ]
         then ""
         else "\n" + builtins.concatStringsSep "\n" (f.extraIgnore));

    # For one end: folder id -> { path, text }, the pair the install step needs.
    folderIgnoresFor = host: builtins.mapAttrs
      (id: f: {
        path = f.paths.${host};
        text = ignoreTextFor f;
      })
      folders;

    # The ExecStartPre that puts every folder's ignore list in place on one end. It writes ONLY when
    # the file is missing or differs, so a root the daemon may not write (prepared by a privileged
    # unit before it starts) is verified and skipped instead of failing every start. A STALE text
    # still fails closed: `install` is attempted and its error surfaces.
    installStignoreFor = pkgs: host: pkgs.writeShellScript "syncthing-install-stignore" ''
      set -eu
      ${pkgs.lib.concatStringsSep "\n" (pkgs.lib.mapAttrsToList
        (id: fi: let
          want = pkgs.writeText "syncthing-stignore-${id}" fi.text;
        in ''
          if ! ${pkgs.diffutils}/bin/cmp -s ${want} ${pkgs.lib.escapeShellArg "${fi.path}/.stignore"} 2>/dev/null; then
            ${pkgs.coreutils}/bin/install -m 0644 ${want} ${pkgs.lib.escapeShellArg "${fi.path}/.stignore"}
          fi
        '')
        (folderIgnoresFor host))}
    '';

    # The services.syncthing.settings.folders value for one end of the mesh. `devices` are the peer
    # names, which the nixpkgs module resolves to the IDs of deviceSet -- the same list, one hop
    # later, so a folder can never be shared with a device this end does not declare.
    foldersFor = host: builtins.mapAttrs (id: f: {
      inherit (f) label;
      id = id;
      path = f.paths.${host};
      # Two-way by default; a one-way folder is declared per end so the two cannot disagree.
      type = (f.type or { }).${host} or "sendreceive";
      devices = peersFor host;
      # Never paused, whatever the config's `<defaults>` say: a POSTed object without `paused` is
      # built from them, and a state that carries `<paused>true</paused>` there would pause every
      # folder at every start of the module's init unit.
      paused = false;
      # Modes are NOT part of the mesh. A tree may hold files the daemon's user does not own, and it
      # may not chmod them: every such file would stay "setting permissions" pending forever.
      # Content is replaced by rename, which needs the directory's write bit, not the file's, so the
      # data flows either way and each end keeps its own modes. Every end renders the same value.
      ignorePerms = true;
    }) folders;
  };
in
self
