# SPDX-License-Identifier: MIT OR Apache-2.0
# cgpr: keep the Git clone tree of this machine identical with one peer machine (never commits, merges or pushes).
# Plane-neutral module (NixOS and system-manager both provide environment.etc and systemd.services), exported as
# nixosModules.cgpr and systemManagerModules.cgpr. The flake applies it to the cgpr source tree (`cgprSrc`), the
# default of `package`. Declares nixshare.cgpr; disabled by default.
{ cgprSrc }:
{ config, lib, pkgs, ... }:
let
  name = "cgpr"; # the one name binding of this module: unit names, option path, runtime dir, config dir
  cfg = config.nixshare.${name};
  ssh = lib.concatStringsSep " " ([
    "${pkgs.openssh}/bin/ssh" "-o BatchMode=yes" "-o ConnectTimeout=8" "-o ServerAliveInterval=5" "-o ServerAliveCountMax=3"
    "-o ControlMaster=auto" "-o ControlPath=/run/${name}/cm-%C" "-o ControlPersist=10m"
  ] ++ lib.optional (cfg.identityFile != null) "-i ${cfg.identityFile}" ++ cfg.extraSshOptions);
  conf = {
    self = cfg.self;
    peer = cfg.peer;
    root = cfg.root;
    depth = cfg.depth;
    peer_root = cfg.peerRoot;
    peer_url_base = "ssh://${cfg.peerUser}@${cfg.peerHost}";
    ssh_command = ssh;
    peer_exec = (lib.splitString " " ssh) ++ [ "${cfg.peerUser}@${cfg.peerHost}" cfg.peerBinary ];
    runtime_dir = "/run/${name}";
    debounce_secs = cfg.debounceSecs;
    battery_debounce_secs = cfg.batteryDebounceSecs;
    safety_secs = cfg.safetySecs;
    backup_days = cfg.backupDays;
    only = cfg.only;
    skip_prefixes = cfg.skipPrefixes;
    max_untracked_bytes = cfg.maxUntrackedMiB * 1024 * 1024;
  };
  bin = "${cfg.package}/bin/${name}";
  cfgFile = "/etc/${name}/config.json";
  # idle: for a laptop. server: SCHED_IDLE/idle-IO would starve on a box that runs at ~100 % by design.
  schedulingProfiles = {
    idle = { Nice = 19; IOSchedulingClass = "idle"; CPUSchedulingPolicy = "idle"; };
    server = { Nice = 19; CPUWeight = 20; IOSchedulingClass = "best-effort"; IOSchedulingPriority = 7; };
  };
  caps = [ "CAP_SYS_ADMIN" "CAP_DAC_READ_SEARCH" ]; # fanotify filesystem mark + resolving file handles
in
{
  options.nixshare.${name} = {
    enable = lib.mkEnableOption "keeping the clone tree identical with one peer machine (never commits, merges or pushes)";
    package = lib.mkOption { type = lib.types.package; default = pkgs.callPackage ../../pkgs/cgpr { src = cgprSrc; }; description = "The tool."; };
    self = lib.mkOption { type = lib.types.str; description = "This host's name inside the refs/sync/<name>/ namespace."; };
    peer = lib.mkOption { type = lib.types.str; description = "The peer's name in the same namespace (what the peer sets as its own `self`)."; };
    user = lib.mkOption { type = lib.types.str; description = "Owner of the clones; the daemon runs as this user with two ambient capabilities."; };
    root = lib.mkOption { type = lib.types.str; description = "Directory holding the clones on this host, `depth` levels below it."; };
    depth = lib.mkOption {
      type = lib.types.ints.between 1 4;
      default = 2;
      description = "Directory levels between root and a clone: 2 = <org>/<repo>, 3 = <forge>/<org>/<repo>.";
    };
    peerRoot = lib.mkOption { type = lib.types.str; description = "The same tree as the peer sees it."; };
    peerHost = lib.mkOption { type = lib.types.str; description = "Peer address (ssh)."; };
    peerUser = lib.mkOption { type = lib.types.str; description = "The account that owns the clones on the peer (ssh login)."; };
    peerBinary = lib.mkOption { type = lib.types.str; default = name; description = "Command that runs the tool on the peer (login PATH)."; };
    identityFile = lib.mkOption { type = lib.types.nullOr lib.types.str; default = null; };
    extraSshOptions = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
    schedulingProfile = lib.mkOption {
      type = lib.types.enum [ "idle" "server" ];
      default = "idle";
      description = "idle (laptop): Nice 19 + idle CPU/IO class. server: Nice 19, CPUWeight 20, best-effort IO priority 7 (never starved on a busy build host).";
    };
    only = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Pilot allowlist of repository identities (origin URL; scheme, user, .git and the git./forge. host alias are normalised away). Empty = every repo that has a twin on the peer.";
    };
    skipPrefixes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Repos under these rel-path prefixes are ignored entirely (e.g. lane clones in worktrees/ that share an origin with a canonical clone).";
    };
    maxUntrackedMiB = lib.mkOption { type = lib.types.ints.positive; default = 50; description = "Untracked files above this size are not synced (reported)."; };
    debounceSecs = lib.mkOption { type = lib.types.ints.unsigned; default = 3; };
    batteryDebounceSecs = lib.mkOption { type = lib.types.ints.unsigned; default = 15; description = "Debounce while on battery."; };
    safetySecs = lib.mkOption { type = lib.types.ints.positive; default = 1800; description = "Full reconcile safety net."; };
    backupDays = lib.mkOption { type = lib.types.ints.positive; default = 30; description = "Backup refs older than this are pruned."; };
  };

  config = lib.mkIf cfg.enable {
    environment.etc."${name}/config.json".text = builtins.toJSON conf;
    # The peer is reached over ssh as an ordinary user and runs `${name}` from its login PATH.
    environment.systemPackages = [ cfg.package ];

    systemd.services.${name} = {
      description = "Keep the clone tree identical with ${cfg.peer} (no commits, merges or pushes)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      path = [ pkgs.git pkgs.openssh ];
      serviceConfig = {
        ExecStart = "${bin} --config ${cfgFile} daemon";
        User = cfg.user;
        AmbientCapabilities = caps;
        CapabilityBoundingSet = caps;
        NoNewPrivileges = true;
        RuntimeDirectory = name;
        RuntimeDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = "30s";
      } // schedulingProfiles.${cfg.schedulingProfile};
    };

    # Network-up and resume are the only external triggers besides file events: re-arm the peer connection.
    systemd.services."${name}-netup" = {
      description = "Tell ${name} the network is back";
      wantedBy = [ "network-online.target" "suspend.target" "hibernate.target" "hybrid-sleep.target" ];
      after = [ "network-online.target" "suspend.target" "hibernate.target" "hybrid-sleep.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = { Type = "oneshot"; User = cfg.user; ExecStart = "-${bin} --config ${cfgFile} netup"; };
    };
  };
}
