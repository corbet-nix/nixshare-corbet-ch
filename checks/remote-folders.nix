# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Pure evaluation check for modules/system-manager/remote-folders.nix on
# invented values only.
#
# Evaluated through lib.evalModules with stub options for the
# system-manager surface (systemd.services/timers/tmpfiles,
# environment.etc). The NixOS evaluator used by the other system-manager
# checks cannot stand in here: NixOS's environment.etc has no
# `replaceExisting` option, so forcing the rendered fuse.conf text -- a
# required assertion below -- fails under lib.nixosSystem even though the
# option is valid on a real system-manager host (the existing fscache
# module uses the same option and its check never forces that attribute).
{
  pkgs,
  lib,
  remoteFoldersModule,
}:
let
  # Stub declarations for the host surface the module defines into, with the
  # system-manager-only `replaceExisting` included. Everything under test --
  # option defaults, the folder submodule, and the rendered units -- comes
  # from the real module.
  stubOptions = {
    options = {
      systemd.services = lib.mkOption {
        type = lib.types.attrsOf lib.types.attrs;
        default = { };
      };
      systemd.timers = lib.mkOption {
        type = lib.types.attrsOf lib.types.attrs;
        default = { };
      };
      systemd.tmpfiles.rules = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
      };
      environment.etc = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              text = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
              };
              replaceExisting = lib.mkOption {
                type = lib.types.bool;
                default = false;
              };
            };
          }
        );
        default = { };
      };
    };
  };

  mkEval =
    remoteFolders:
    lib.evalModules {
      modules = [
        stubOptions
        remoteFoldersModule
        { nixshare.remoteFolders = remoteFolders; }
      ];
    };

  enabledCfg =
    (mkEval {
      enable = true;
      user = "example-user";
      cacheRoot = "/var/cache/example";
      folders.example = {
        remotePath = "/srv/example";
        mountpoint = "/home/example-user/example";
        cacheMaxSize = "10G";
      };
    }).config;

  disabledCfg =
    (mkEval {
      enable = false;
      user = "example-user";
      folders.example = {
        remotePath = "/srv/example";
        mountpoint = "/home/example-user/example";
        cacheMaxSize = "10G";
      };
    }).config;

  emptyCfg =
    (mkEval {
      enable = true;
      user = "example-user";
      folders = { };
    }).config;

  hasRcloneUnit =
    cfg: lib.any (name: lib.hasPrefix "rclone-" name) (lib.attrNames cfg.systemd.services);

  expectedExecStart = "/usr/bin/rclone mount :sftp:/srv/example /home/example-user/example --vfs-cache-mode full --cache-dir /var/cache/example/example --vfs-cache-max-size 10G --vfs-cache-min-free-space 30G --vfs-cache-max-age 8760h --vfs-cache-poll-interval 1m --vfs-write-back 5s --dir-cache-time 8760h --contimeout 15s --timeout 30s --rc --rc-addr unix:///run/rclone-example/rc.sock --rc-no-auth --allow-other --default-permissions --umask 077 --log-level NOTICE";
  expectedRefreshExecStart = "/usr/bin/rclone rc --unix-socket /run/rclone-example/rc.sock vfs/refresh recursive=true";

  checks = [
    {
      name = "mount service renders";
      actual = enabledCfg.systemd.services ? "rclone-example";
      expected = true;
    }
    {
      name = "refresh service renders";
      actual = enabledCfg.systemd.services ? "rclone-example-refresh";
      expected = true;
    }
    {
      name = "refresh timer renders";
      actual = enabledCfg.systemd.timers ? "rclone-example-refresh";
      expected = true;
    }
    {
      name = "tmpfiles contains the cache root";
      actual = lib.elem "d /var/cache/example 0700 example-user example-user -" enabledCfg.systemd.tmpfiles.rules;
      expected = true;
    }
    {
      name = "tmpfiles contains the per-folder cache dir";
      actual = lib.elem "d /var/cache/example/example 0700 example-user example-user -" enabledCfg.systemd.tmpfiles.rules;
      expected = true;
    }
    {
      name = "fuse.conf enables user_allow_other";
      actual = lib.hasInfix "user_allow_other" enabledCfg.environment.etc."fuse.conf".text;
      expected = true;
    }
    {
      name = "mount ExecStart is the distro rclone invocation";
      actual = enabledCfg.systemd.services.rclone-example.serviceConfig.ExecStart;
      expected = expectedExecStart;
    }
    {
      name = "refresh ExecStart calls vfs/refresh over the rc socket";
      actual = enabledCfg.systemd.services.rclone-example-refresh.serviceConfig.ExecStart;
      expected = expectedRefreshExecStart;
    }
    {
      name = "disabled renders no rclone units";
      actual = hasRcloneUnit disabledCfg;
      expected = false;
    }
    {
      name = "empty folders renders no rclone units";
      actual = hasRcloneUnit emptyCfg;
      expected = false;
    }
    {
      name = "disabled renders no refresh timers";
      actual =
        enabledCfg.systemd.timers ? "rclone-example-refresh"
        && !(disabledCfg.systemd.timers ? "rclone-example-refresh");
      expected = true;
    }
  ];

  failures = builtins.filter (c: c.actual != c.expected) checks;
  formatFailure =
    c:
    "  - ${c.name}:\n      actual   = ${builtins.toJSON c.actual}\n      expected = ${builtins.toJSON c.expected}";
in
if failures == [ ] then
  pkgs.runCommand "nixshare-remote-folders" { } "touch $out"
else
  throw ''
    nixshare remote-folders rendering FAILED (modules/system-manager/remote-folders.nix):
    ${lib.concatStringsSep "\n" (map formatFailure failures)}
  ''
