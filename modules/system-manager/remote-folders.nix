# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Single-writer folders of a workstation, mounted from a server with rclone over SFTP instead of NFS.
#
# WHY NOT NFS FOR THESE: a single-writer folder has one writer, and its access pattern is
# "open a document, edit, save", and the seat that leaves the LAN must keep reading and saving
# through dropouts of minutes to hours and catch up by itself on reconnect. NFS has no local
# write-back: a soft mount returns EIO, a hard mount hangs the application. rclone's VFS cache
# (--vfs-cache-mode full) gives each mount a local, disk-backed copy of what is used, answers
# reads from it while the server is away, queues writes and uploads them when the server returns.
#
# MULTI-WRITER trees are NOT served here: they stay on other mounts (for example NFS), without a
# client cache, so every reader sees the server's truth.
#
# CONSISTENCY, stated plainly:
#   * LAST WRITER WINS. rclone does not lock and does not merge. That is safe here because there
#     is only one writer of these folders; server-side snapshots are the safety net for any
#     overwritten version.
#   * Uploads write to `<name>.partial` and rename when complete (rclone's default when
#     --inplace is NOT used; do not add --inplace), so a reader on the server never sees a
#     half-written file.
#   * Changes made elsewhere are seen with a delay: the mount re-reads the remote directory
#     tree every `refreshInterval` through its remote-control socket (rclone's SFTP backend has
#     no change notification). A refresh that fails because the server is away keeps the cached
#     listing.
#   * SFTP carries no POSIX modes: files appear 0644 and directories 0755, the executable bit
#     is not preserved.
#
# LIFECYCLE
#   * One system service per folder, running as the user (Type=notify, Restart=always). Pending
#     uploads live in the cache directory and resume when the service starts again, also after a
#     reboot. The stop timeout (2 min) lets a stop drain the queue when the server is reachable;
#     with the server away the queue is left in the cache.
#   * If the server is unreachable AT BOOT the mount cannot start (the SFTP backend dials once
#     to resolve the root); the service retries every few seconds and the folder is empty until
#     the first connect. Files edited and queued before the reboot stay in the cache.
#   * The service refuses to start while something else (the old NFS automount) is still mounted
#     on the mountpoint, so switching a folder from NFS to rclone is race-free in either order.
#   * Rollback of a folder = give it back to the NFS shares and drop it from `folders`.
#
# CACHE: `cacheRoot/<folder>` on a disposable volume.
#   --vfs-cache-max-size bounds the folder; --vfs-cache-min-free-space stops filling when the
#   volume runs low. Eviction is LRU. Files with a pending upload are never evicted.
#
# The SSH key and the pinned host key are the user's own (~/.ssh/id_ed25519, ~/.ssh/conf.d/admin_known_hosts).
#
# The rclone program and the helper tools below are the host distribution's binaries under
# /usr/bin (fusermount3 is setuid there); system-manager's store PATH is not used for them.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixshare.remoteFolders;
  inherit (lib)
    mkOption
    mkEnableOption
    mkIf
    types
    ;

  home = "/home/${cfg.user}";
  rclone = "/usr/bin/rclone";

  folderType = types.submodule (
    { name, ... }: {
      options = {
        remotePath = mkOption {
          type = types.str;
          description = "Absolute path of the folder on the server.";
        };
        mountpoint = mkOption {
          type = types.str;
          description = "Local mountpoint (absolute).";
        };
        hideChildren = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "subdir/hidden" ];
          description = ''
            Server-side directories (relative to remotePath) whose CONTENT is not shown: they appear as empty directories, so a different mount
            (NFS, a multi-writer tree) can be placed over them.
          '';
        };
        childUnits = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "home-example-user-example-sub.automount" ];
          description = ''
            Mount/automount units for paths INSIDE this mountpoint. They are ordered after the rclone service, stopped with it and pulled in by it.
          '';
        };
        cacheMaxSize = mkOption {
          type = types.str;
          example = "150G";
          description = "rclone --vfs-cache-max-size for this folder.";
        };
        rcSocket = mkOption {
          type = types.str;
          default = "/run/rclone-${name}/rc.sock";
          description = "Remote-control unix socket (used by the refresh timer).";
        };
      };
    }
  );

  excludes =
    f:
    lib.concatMap (d: [
      "--exclude"
      "'/${d}/*'"
      "--exclude"
      "'/${d}/*/**'"
    ]) f.hideChildren;

  args =
    name: f:
    lib.concatStringsSep " " (
      [
        "mount"
        ":sftp:${f.remotePath}"
        f.mountpoint
        "--vfs-cache-mode"
        "full"
        "--cache-dir"
        "${cfg.cacheRoot}/${name}"
        "--vfs-cache-max-size"
        f.cacheMaxSize
        "--vfs-cache-min-free-space"
        cfg.cacheMinFree
        "--vfs-cache-max-age"
        "8760h"
        "--vfs-cache-poll-interval"
        "1m"
        "--vfs-write-back"
        "5s"
        "--dir-cache-time"
        "8760h"
        "--contimeout"
        "15s"
        "--timeout"
        "30s"
        "--rc"
        "--rc-addr"
        "unix://${f.rcSocket}"
        "--rc-no-auth"
        # root (systemd's automount for a mount INSIDE the folder, backups) must be able to enter the FUSE mount; the kernel then enforces
        # the modes, which umask 077 makes owner-only
        "--allow-other"
        "--default-permissions"
        "--umask"
        "077"
        "--log-level"
        "NOTICE"
      ]
      ++ excludes f
    );

  service = name: f: {
    description = "rclone mount of ${f.remotePath} at ${f.mountpoint} (single-writer folder, write-back cache)";
    after = [
      "network-online.target"
      "fscache-ensure.service"
    ]
    ++ cfg.after;
    requires = [ "fscache-ensure.service" ];
    wants = [ "network-online.target" ] ++ f.childUnits;
    wantedBy = [ "multi-user.target" ];
    unitConfig = {
      RequiresMountsFor = cfg.cacheRoot;
      StartLimitIntervalSec = 0;
    };
    environment = {
      RCLONE_SFTP_HOST = cfg.host;
      RCLONE_SFTP_USER = cfg.user;
      RCLONE_SFTP_KEY_FILE = "${home}/.ssh/id_ed25519";
      RCLONE_SFTP_KNOWN_HOSTS_FILE = "${home}/.ssh/conf.d/admin_known_hosts";
      # the pinned key is the server's ed25519 key; without this rclone may negotiate another host key type and fail the check ("key mismatch")
      RCLONE_SFTP_HOST_KEY_ALGORITHMS = "ssh-ed25519";
      RCLONE_SFTP_SET_MODTIME = "true";
      RCLONE_CONFIG = "/dev/null";
      HOME = home;
      # the distro's tools (fusermount3 is setuid in /usr/bin); system-manager's default PATH is the nix store only
      PATH = lib.mkForce "/usr/bin:/bin";
    };
    serviceConfig = {
      Type = "notify";
      User = cfg.user;
      RuntimeDirectory = "rclone-${name}";
      ExecStartPre = [
        # retire what the mountpoint still carries from before (an automount orphaned by a removed unit, a stale FUSE mount); stops at the
        # first mount that is busy
        "-+/bin/sh -c 'while /usr/bin/mountpoint -q ${f.mountpoint} && /usr/bin/umount ${f.mountpoint}; do :; done'"
        # the mountpoint itself must be writable by the user (fusermount3 refuses a directory the user cannot write); tmpfiles is not used for
        # this because it would also chmod the mounted root on every later run, and a directory that already works is left alone (it may be
        # a server directory seen through NFS)
        "+/bin/sh -c '/usr/bin/runuser -u ${cfg.user} -- /usr/bin/test -w ${f.mountpoint} || /usr/bin/install -d -o ${cfg.user} -g ${cfg.user} -m 0755 ${f.mountpoint}'"
        # refuse to start on top of another mount that stays (the old NFS mount in use)
        "/bin/sh -c '! /usr/bin/mountpoint -q ${f.mountpoint}'"
      ];
      ExecStart = "${rclone} ${args name f}";
      ExecStopPost = "-/usr/bin/fusermount3 -uz ${f.mountpoint}";
      Restart = "always";
      RestartSec = "5s";
      # a stop (shutdown, deploy) lets the upload queue drain for up to 2 min; whatever is left survives in the cache directory
      TimeoutStopSec = "2min";
      KillMode = "mixed";
      Nice = 5;
    };
  };

  refreshService = name: f: {
    description = "Re-read the server's directory tree for the rclone mount ${f.mountpoint}";
    # a refresh never starts the mount; it only runs while the mount is up
    unitConfig.Requisite = "rclone-${name}.service";
    after = [ "rclone-${name}.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = cfg.user;
      ExecStart = "${rclone} rc --unix-socket ${f.rcSocket} vfs/refresh recursive=true";
      TimeoutStartSec = "30min";
      Nice = 10;
    };
  };

  refreshTimer = name: _f: {
    description = "Periodic directory refresh of the rclone mount ${name}";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnActiveSec = cfg.refreshInterval;
      OnUnitActiveSec = cfg.refreshInterval;
    };
  };

  dropIn = name: f: unit: {
    "systemd/system/${unit}.d/10-rclone-parent.conf".text = ''
      # Managed by nixshare (modules/system-manager/remote-folders.nix): ${f.mountpoint} is an rclone mount; this mount lives inside it.
      [Unit]
      After=rclone-${name}.service
      BindsTo=rclone-${name}.service
    '';
  };
in
{
  options.nixshare.remoteFolders = {
    enable = mkEnableOption "rclone/SFTP mounts of the single-writer folders (see the file header)";
    user = mkOption {
      type = types.str;
      description = "User who owns the mounts and holds the SSH key.";
    };
    host = mkOption {
      type = types.str;
      default = "server";
      description = "SSH name of the server.";
    };
    cacheRoot = mkOption {
      type = types.str;
      default = "/var/cache/fscache/rclone";
    };
    cacheMinFree = mkOption {
      type = types.str;
      default = "30G";
      description = "rclone --vfs-cache-min-free-space: the cache stops growing when the cache volume has less than this free.";
    };
    refreshInterval = mkOption {
      type = types.str;
      default = "10min";
    };
    after = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Extra units the rclone services start after (e.g. the overlay).";
    };
    folders = mkOption {
      type = types.attrsOf folderType;
      default = { };
    };
  };

  config = mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.cacheRoot} 0700 ${cfg.user} ${cfg.user} -"
    ]
    ++ lib.mapAttrsToList (
      name: f: "d ${cfg.cacheRoot}/${name} 0700 ${cfg.user} ${cfg.user} -"
    ) cfg.folders;

    systemd.services =
      lib.mapAttrs' (name: f: lib.nameValuePair "rclone-${name}" (service name f)) cfg.folders
      // lib.mapAttrs' (
        name: f: lib.nameValuePair "rclone-${name}-refresh" (refreshService name f)
      ) cfg.folders;

    systemd.timers = lib.mapAttrs' (
      name: f: lib.nameValuePair "rclone-${name}-refresh" (refreshTimer name f)
    ) cfg.folders;

    environment.etc = {
      # --allow-other needs this (the distro file ships it commented out)
      "fuse.conf" = {
        replaceExisting = true;
        text = "user_allow_other\n";
      };
    }
    // lib.foldl' (
      acc: name:
      acc // lib.foldl' (a: u: a // dropIn name cfg.folders.${name} u) { } cfg.folders.${name}.childUnits
    ) { } (lib.attrNames cfg.folders);
  };
}
