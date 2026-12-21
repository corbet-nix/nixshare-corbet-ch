# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Pure evaluation check for lib/share.nix using invented example values only
# (example.com domain, RFC 5737 documentation addresses, tank/* dataset names).
{
  pkgs,
  lib,
  share,
}:
let
  storage = {
    classes = {
      ops.acltype = "posixacl";
      media.acltype = "nfsv4";
    };
    datasets = {
      "tank/ops".class = "ops";
      "tank/data".class = "ops";
      "tank/media".class = "media";
      "tank/mixed".class = "ops";
      "tank/override".class = "media";
      "tank/withdrawn".class = "ops";
    };
  };

  domain = "example.com";

  clients = {
    workstation = {
      addrs = [ "192.0.2.1" ];
      trusted = true;
    };
    guest = {
      addrs = [
        "192.0.2.2"
        "198.51.100.2"
      ];
      trusted = false;
    };
  };

  matrix = {
    "tank/ops" = [ "workstation" ];
    "tank/data" = [ "workstation" ];
    "tank/media" = [ "workstation" ];
    "tank/mixed" = [
      "workstation"
      "guest"
    ];
    "tank/override" = [ "workstation" ];
    "tank/parent" = [ "workstation" ];
    "tank/withdrawn" = [ "workstation" ];
  };

  crossmntTrees = [ "tank/ops" ];
  smbTrees = [
    "tank/media"
    "tank/data"
  ];
  offTrees = {
    "tank/retired" = "off";
    "tank/withdrawn" = "off";
  };
  aclOverride = {
    "tank/override" = "posixacl";
    "tank/parent" = "posixacl";
  };

  result = share {
    inherit
      lib
      storage
      domain
      clients
      matrix
      crossmntTrees
      smbTrees
      offTrees
      aclOverride
      ;
  };

  defaultsResult = share {
    inherit
      lib
      storage
      domain
      clients
      ;
    matrix = {
      "tank/data" = [ "workstation" ];
    };
  };

  checks = [
    {
      name = "posixacl + trusted + crossmnt";
      actual = result.sharenfs."tank/ops";
      expected = "rw=192.0.2.1,no_root_squash,no_subtree_check,sync,sec=sys,crossmnt";
    }
    {
      name = "posixacl + trusted without crossmnt";
      actual = result.sharenfs."tank/data";
      expected = "rw=192.0.2.1,no_root_squash,no_subtree_check,sync,sec=sys";
    }
    {
      name = "nfsv4 + trusted stays root_squash";
      actual = result.sharenfs."tank/media";
      expected = "rw=192.0.2.1,root_squash,no_subtree_check,sync,sec=sys";
    }
    {
      name = "posixacl with untrusted multi-addr client stays root_squash";
      actual = result.sharenfs."tank/mixed";
      expected = "rw=192.0.2.1:192.0.2.2:198.51.100.2,root_squash,no_subtree_check,sync,sec=sys";
    }
    {
      name = "aclOverride flips nfsv4 dataset to posixacl with trusted client";
      actual = result.sharenfs."tank/override";
      expected = "rw=192.0.2.1,no_root_squash,no_subtree_check,sync,sec=sys";
    }
    {
      name = "aclOverride handles parent path absent from storage.datasets";
      actual = result.sharenfs."tank/parent";
      expected = "rw=192.0.2.1,no_root_squash,no_subtree_check,sync,sec=sys";
    }
    {
      name = "offTrees entry absent from matrix appears verbatim";
      actual = result.sharenfs."tank/retired";
      expected = "off";
    }
    {
      name = "offTrees entry wins over matrix entry for same tree";
      actual = result.sharenfs."tank/withdrawn";
      expected = "off";
    }
    {
      name = "sharesmb has exactly smbTrees mapped to on";
      actual = result.sharesmb;
      expected = {
        "tank/data" = "on";
        "tank/media" = "on";
      };
    }
    {
      name = "domain passes through unchanged";
      actual = result.domain;
      expected = domain;
    }
    {
      name = "clients passes through unchanged";
      actual = result.clients;
      expected = clients;
    }
    {
      name = "matrix passes through unchanged";
      actual = result.matrix;
      expected = matrix;
    }
    {
      name = "smbTrees passes through unchanged";
      actual = result.smbTrees;
      expected = smbTrees;
    }
    {
      name = "default optional smbTrees yields empty sharesmb";
      actual = defaultsResult.sharesmb;
      expected = { };
    }
    {
      name = "default optional args render sharenfs";
      actual = defaultsResult.sharenfs."tank/data";
      expected = "rw=192.0.2.1,no_root_squash,no_subtree_check,sync,sec=sys";
    }
  ];

  failures = builtins.filter (c: c.actual != c.expected) checks;
  formatFailure =
    c:
    "  - ${c.name}:\n      actual   = ${builtins.toJSON c.actual}\n      expected = ${builtins.toJSON c.expected}";
in
if failures == [ ] then
  pkgs.runCommand "nixshare-share" { } "touch $out"
else
  throw ''
    nixshare share matrix logic FAILED (lib/share.nix against checks/share.nix):
    ${lib.concatStringsSep "\n" (map formatFailure failures)}
  ''
