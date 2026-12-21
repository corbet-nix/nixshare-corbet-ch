# SPDX-License-Identifier: MIT OR Apache-2.0
#
# lib/share.nix -- pure, value-free renderer that turns a caller-supplied
# NFS/SMB export matrix into ZFS `sharenfs` and `sharesmb` property values
# consumed by `nixshare.server.nfs` and `nixshare.server.cifs`. The caller
# supplies `storage`, `domain`, `clients`, `matrix`, `crossmntTrees`,
# `smbTrees`, `offTrees`, and `aclOverride`; no client addresses, tree names,
# or host values live here.
{
  lib,
  storage,
  domain,
  clients,
  matrix,
  crossmntTrees ? [ ],
  smbTrees ? [ ],
  offTrees ? { },
  aclOverride ? { },
}:
let
  # acltype of a share tree -- the only input to root-squash. Read from the tree's storage class,
  # or from an explicit override for parent paths that are not leaf datasets in storage.datasets.
  aclOf = tree: aclOverride.${tree} or (storage.classes.${(storage.datasets.${tree}).class}).acltype;

  # Base options every NFS share carries (ZFS only shares mounted datasets).
  baseOpts = [
    "no_subtree_check"
    "sync"
    "sec=sys"
  ];

  # Root-squash derives from the tree's acltype boundary: no_root_squash only where the tree is
  # posixacl and every listed client is trusted; nfsv4 trees and any share with an untrusted
  # client stay root_squash.
  squashFor =
    tree:
    if aclOf tree == "posixacl" && lib.all (c: clients.${c}.trusted) matrix.${tree} then
      "no_root_squash"
    else
      "root_squash";

  # The ZFS `sharenfs` value for a tree: rw to each client's addresses (colon-joined for ZFS
  # multi-host syntax), the acltype-derived squash, base options, and `crossmnt` where clients
  # must traverse nested child datasets.
  sharenfsFor =
    tree:
    let
      addrs = lib.concatMap (c: clients.${c}.addrs) matrix.${tree};
      cross = lib.optional (builtins.elem tree crossmntTrees) "crossmnt";
    in
    lib.concatStringsSep "," (
      [
        ("rw=" + lib.concatStringsSep ":" addrs)
        (squashFor tree)
      ]
      ++ baseOpts
      ++ cross
    );
in
{
  inherit
    domain
    clients
    matrix
    smbTrees
    ;
  # tree (pool/dataset) -> ZFS `sharenfs` property value, applied by the NFS server provider's
  # reconcile unit. `offTrees` is merged after `matrix` so explicit `"off"` entries win:
  # removing a tree from `matrix` does not clear an already-persisted property on an existing
  # pool, and an explicit `"off"` also stops a parent's `crossmnt` descent into a subtree that
  # kernel NFS cannot export (such as a FUSE mount reached over SMB instead).
  sharenfs = (lib.mapAttrs (t: _: sharenfsFor t) matrix) // offTrees;
  # tree (pool/dataset) -> ZFS `sharesmb` property value (`"on"`). ZFS `sharesmb` can only
  # publish mounted datasets (Samba serves nested mounts transparently without `crossmnt`), so
  # an unmountable umbrella dataset or a FUSE-mount tree is omitted here and served by a
  # path-addressed Samba stanza instead.
  sharesmb = lib.genAttrs smbTrees (_: "on");
}
