# nixshare

nixshare declares NFS and CIFS filesystems on Linux hosts, exports ZFS-backed
trees to NFS and SMB clients, and declares byte-moving applications to a
Kubernetes app grammar. A share names its server as an NSS-resolvable `peer`
rather than a literal address, so address failover can be supplied by
something else (such as a `nixnet` peer entry, which nixshare neither imports
nor depends on). Two systemd timers watch the client side: a watchdog that
force-unmounts an automount attempt that never establishes, and a health
monitor that reports and optionally resets a mount that established but has
degraded to seconds per RPC.

## What it covers

- **Client mounts** — `nixshare.shares.<name>` generates a systemd mount and
  automount pair per share, with NFS- and CIFS-specific option builders in
  separate provider modules.
- **Client monitoring** — `nixshare.watchdog` handles a mount attempt stuck in
  `activating`; `nixshare.health` handles an `active` mount whose RPCs have
  become slow.
- **Server exports** — `nixshare.server.nfs` and `nixshare.server.cifs` apply a
  caller-supplied ZFS `sharenfs` / `sharesmb` matrix through reconcile oneshots.
- **Clone-tree sync** — `nixshare.cgpr` runs cgpr, which keeps the Git clone
  tree of a machine identical with one peer machine (it never commits, merges
  or pushes); the package is cgpr's released static binary (x86_64 Linux),
  fetched by version and checksum.
- **Cluster applications** — `nixidyModules.nixshare` defines three catalogued
  workloads (a file-sharing service, an S3 gateway, and a Syncthing peer) into
  the `nixk3s` app grammar.

## Family context

This repository is one of the `nix*` repositories that each own one concern of
a NixOS fleet. Its concern is making a filesystem reachable from somewhere
else, in either direction, plus the recovery paths for a mount that stops
working.

Flake inputs that are family repositories or other non-nixpkgs inputs:

| Input | Role |
|---|---|
| `nixidy` | The renderer used only by the cluster checks; the host-side modules do not use it. |
| `nixk3s` | Supplies the `nixk3s.apps` grammar and the `mkConsumerModule` factory used by `nixidyModules.nixshare`, and the apps module used by the checks. |

No sibling `nix*` repository lists nixshare as a flake input. `nixnet` and
`nixpush` appear in documentation as optional consumer-side pairings only;
neither is a flake input of this repository.

## Flake outputs

| Output | Names |
|---|---|
| `nixosModules` | `core` (= `default`), `nfs-provider`, `cifs-provider`, `fscache-provider`, `nfs-server-provider`, `cifs-server-provider` |
| `systemManagerModules` | `core` (= `default`), `nfs-provider`, `cifs-provider`, `fscache-provider` |
| `nixidyModules` | `nixshare` (= `default`) |
| `packages.<system>` | `nixshare-watchdog`, `nixshare-health`, `default` (= `nixshare-watchdog`) |
| `lib` | `applications` — the cluster catalogue |
| `checks.<system>` | `nixshare-sharenfs-injection-guard`, `nixshare-client-provider-contract`, `nixshare-system-manager-provider-contract`, `nixshare-syncthing-contract`, `nixshare-health-clean-path-contract`, `nixshare-health-reset-behavior`, and on `x86_64-linux` only `cluster-eval` and `cluster-render` |
| `formatter` | `nixfmt-rfc-style` |

Supported systems are `x86_64-linux` and `aarch64-linux`. The two cluster
checks are built on `x86_64-linux` only.

## Quickstart (NixOS)

```nix
# flake.nix
{
  inputs.nixshare.url = "git+https://git.corbet.ch/corbet-nix/nixshare-corbet-ch.git?allRefs=1";

  outputs = { self, nixpkgs, nixshare, ... }: {
    nixosConfigurations.host-a = nixpkgs.lib.nixosSystem {
      modules = [
        nixshare.nixosModules.default        # schema, watchdog, health monitor
        nixshare.nixosModules.nfs-provider
        nixshare.nixosModules.cifs-provider
        nixshare.nixosModules.fscache-provider  # only if an NFS share sets fsc
        ./configuration.nix
      ];
    };
  };
}
```

```nix
# configuration.nix
{
  nixshare = {
    enable = true;

    shares.example = {
      protocol = "nfs";
      peer = "storage-host";            # any NSS-resolvable name
      remotePath = "/export/example";
      mountpoint = "/mnt/example";
      cacheSettings = {
        actimeo = "60";
        fsc = "true";
      };
    };

    shares.backups = {
      protocol = "cifs";
      peer = "storage-host";
      remotePath = "backups";          # SMB share name, no leading slash
      mountpoint = "/mnt/backups";
      credentialsFile = "/run/secrets/nixshare-backups.cred";
    };

    # Required only when a share sets cacheSettings.fsc = "true".
    fscache = {
      enable = true;
      cacheDir = "/var/cache/fscache";
    };
  };
}
```

`nixshare.watchdog.enable` and `nixshare.health.enable` both default to `true`
once `nixshare.enable` is set. `peer` is resolved by ordinary NSS; if a
[`nixnet`](https://git.corbet.ch/corbet-nix/nixnet-corbet-ch) peer publishes the
name, the share inherits whatever address failover that peer provides. nixnet
is not an input of this flake.

`watchdog.alertCommand` and `health.alertCommand` accept any shell command
prefix that takes one trailing message argument. nixpush's
`config.nixpush.lib.mkSendCommand` is a convenient way to build one if a
consumer already imports nixpush; nixpush is not an input of this flake.

## Quickstart (system-manager)

```nix
{
  imports = [
    inputs.nixshare.systemManagerModules.default
    inputs.nixshare.systemManagerModules.nfs-provider
    inputs.nixshare.systemManagerModules.cifs-provider
    inputs.nixshare.systemManagerModules.fscache-provider
  ];

  nixshare = {
    enable = true;
    fscache.enable = true;
    systemManager.packageReconcilerUnit = "example-packages.service";
    shares.example = {
      protocol = "nfs";
      peer = "storage-host";
      remotePath = "/export/example";
      mountpoint = "/mnt/example";
    };
  };
}
```

The host owns package installation. nixshare publishes intent in
`nixshare.archPackages` and `nixshare.aurPackages`; map them to the host's own
package reconciler. The optional `systemManager.packageReconcilerUnit` makes
nixshare's ownership unit run after that reconciler and mark the selected
packages explicit with `pacman -D --asexplicit`.

## Quickstart (nixidy cluster)

The cluster module defines into `nixk3s.apps`, so the grammar module must be
imported alongside it.

```nix
nixidy.lib.mkEnv {
  inherit pkgs;
  modules = [
    inputs.nixk3s.nixidyModules.apps
    inputs.nixshare.nixidyModules.nixshare
    {
      nixidy.target.repository = "https://example.org/example-org/example-gitops.git";
      nixidy.target.branch = "main";

      nixshare.applications.files = {
        app = "pingvin";
        version = "0.0.0";
        state.data.hostPath = "/srv/example";
      };
    }
  ];
}
```

The checks evaluate the module the same way: `nixidy.lib.mkEnv` with the
`nixk3s` apps module, `nixidyModules.nixshare`, and a values module.

## Options

Option names, types and defaults below are read from the module sources.

### `nixshare.*` — core schema

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixshare.enable` | bool | `false` | Turns on the schema, the two timers, and `/etc/nixshare/*.json` rendering. |
| `nixshare.archPackages` | list of string | read-only, computed | Official Arch package names contributed by enabled providers, plus `syncthing` when enabled. |
| `nixshare.aurPackages` | list of string | read-only, computed | AUR package names contributed by enabled providers. |
| `nixshare.syncthing.enable` | bool | `false` | Adds `syncthing` to `archPackages`; configures and starts nothing. |
| `nixshare.establishTimeoutSec` | positive integer | `15` | `TimeoutSec` applied to every generated `.mount` unit. |
| `nixshare.providers.<name>.enable` | bool (internal) | `false` | Set by provider modules to register their protocol. |
| `nixshare.providers.<name>.archPackages` | list of string (internal) | `[ ]` | Official-package intent contributed by that provider. |
| `nixshare.providers.<name>.aurPackages` | list of string (internal) | `[ ]` | AUR intent contributed by that provider. |

The `nixshare.providers` registry is internal and is not meant to be set
directly.

### `nixshare.shares.<name>.*`

`nixshare.shares` is an attribute set of submodules and defaults to `{ }`.
A share's `protocol` must have its matching provider module imported; this is
asserted at evaluation time.

| Option | Type | Default | Purpose |
|---|---|---|---|
| `protocol` | enum: `nfs`, `cifs` | required | Selects the provider that builds the mount unit. |
| `peer` | string | required | Server name; concatenated into `what =` and resolved by NSS. |
| `remotePath` | string | required | NFS export path, or CIFS share name without a leading slash. |
| `mountpoint` | path | required | Local mount point. |
| `automountTimeoutSec` | positive integer | `30` | Watchdog threshold for this share; must exceed `nixshare.establishTimeoutSec` (asserted). |
| `automountIdleTimeoutSec` | positive integer | `600` | Idle teardown bound (`automountConfig.TimeoutIdleSec`). |
| `credentialsFile` | null or path | `null` | CIFS only: absolute runtime path to a `username=` / `password=` / `domain=` credentials file. When unset, the CIFS provider mounts with `guest`. |
| `cacheSettings` | attribute set of string | `{ }` | Protocol-specific mount options; recognized keys are listed below. |
| `extraOptions` | list of string | `[ ]` | Raw `mount(8)` options appended after everything `cacheSettings` produces. |

### `nixshare.watchdog.*`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `watchdog.enable` | bool | `true` | Runs `nixshare-watchdog.timer` / `.service`. |
| `watchdog.pollIntervalSec` | positive integer | `10` | Timer interval; also the initial `OnBootSec`. |
| `watchdog.alertCommand` | null or string | `null` | Shell command prefix that receives one trailing quoted alert message; `null` logs to the journal only. |
| `watchdog.package` | package | `nixshare-watchdog` from `pkgs/nixshare-watchdog.nix` | Override to pin or patch the executable. |

### `nixshare.health.*`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `health.enable` | bool | `true` | Runs `nixshare-health.timer` / `.service`. |
| `health.pollIntervalSec` | positive integer | `60` | Probe interval, measured from the end of the previous tick (`OnUnitInactiveSec`). |
| `health.degradedLatencyMs` | positive integer | `500` | Either probe taking longer than this counts the share as degraded. |
| `health.probeTimeoutSec` | positive integer | `10` | Hard bound on each of the two probes; a timeout counts as degraded. |
| `health.probeUser` | null or string | `null` | Local identity for the two read-only probes (useful with `root_squash`); recovery stays root. |
| `health.consecutiveFailures` | positive integer | `3` | Degraded ticks required before recovery is considered. |
| `health.cooldownSec` | positive integer | `900` | Minimum interval between recovery attempts for the same peer. |
| `health.recovery` | enum: `alert`, `reset-client` | `alert` | Report only, or opt into rebuilding the shared NFS client. |
| `health.resetTeardownTimeoutSec` | positive integer | `30` | Bounded wait for the old NFS client, volumes and TCP/2049 transports to disappear during `reset-client`. |
| `health.stateDir` | path | `/run/nixshare` | Cross-tick state directory (failure counters, cooldown stamps, teardown markers). |
| `health.alertCommand` | null or string | `config.nixshare.watchdog.alertCommand` | Alert command, same contract as the watchdog's. |
| `health.recoveryTimeoutSec` | positive integer | `300` | `TimeoutStartSec` for `nixshare-health.service`. |
| `health.package` | package | `nixshare-health` from `pkgs/nixshare-health.nix` | Override to pin or patch the executable. |

### `nixshare.fscache.*` — FS-Cache client provider

| Option | Type | Default | Purpose |
|---|---|---|---|
| `fscache.enable` | bool | `false` | Runs the local cachefilesd daemon required by NFS shares that set `fsc`. |
| `fscache.cacheDir` | string | `"/var/cache/fscache"` | Absolute backing directory; asserted to start with `/`. |
| `fscache.tag` | string matching `[A-Za-z0-9_.-]+` | `"nixshare"` | cachefilesd cache tag. |
| `fscache.watermarks.brun` | integer in `[0,100]` | `25` | Free-space percentage at which object acceptance resumes. |
| `fscache.watermarks.bcull` | integer in `[0,100]` | `23` | Free-space percentage at which culling begins. |
| `fscache.watermarks.bstop` | integer in `[0,100]` | `21` | Free-space percentage at which allocation stops. |
| `fscache.watermarks.frun` | integer in `[0,100]` | `10` | Free-inode percentage at which acceptance resumes. |
| `fscache.watermarks.fcull` | integer in `[0,100]` | `7` | Free-inode percentage at which culling begins. |
| `fscache.watermarks.fstop` | integer in `[0,100]` | `3` | Free-inode percentage at which allocation stops. |
| `fscache.extraConfig` | lines | `""` | Additional `cachefilesd.conf` directives appended after the managed entries. |

The watermarks are asserted to satisfy `brun > bcull > bstop` and
`frun > fcull > fstop`. A share with `cacheSettings.fsc = "true"` fails
evaluation unless this daemon is enabled.

### `nixshare.nfsClient.*`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nfsClient.delegationWatermark` | null or positive integer | `null` | Sets the client-global `nfsv4.delegation_watermark` module parameter; `null` leaves the kernel default. |

When set, the provider writes `modprobe.d/nixshare-nfs.conf` and starts
`nixshare-nfs-client-tunables.service` to write the value to the
already-loaded module.

### `nixshare.server.nfs.*` — NFSv4 server provider (NixOS only)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `server.nfs.enable` | bool | `false` | Enables kernel NFSv4 export, idmapd domain, firewall scoping, and the reconcile unit. |
| `server.nfs.domain` | string | required | NFSv4 idmapd Domain; must match the clients. |
| `server.nfs.sharenfs` | attribute set of string | required | ZFS dataset name to `sharenfs` property value. Keys must match `[A-Za-z0-9_.:/-]+` (asserted). |
| `server.nfs.nproc` | integer | `64` | `services.nfs.server.nproc` kernel thread count. |
| `server.nfs.cpuWeight` | integer | `200` | cgroup v2 `CPUWeight` for `nfs-server.service`. |
| `server.nfs.ioWeight` | integer | `200` | cgroup v2 `IOWeight` for `nfs-server.service`. |
| `server.nfs.leaseTime` | positive integer | `90` | NFSv4 lease time in seconds. |
| `server.nfs.graceTime` | positive integer | `90` | NFSv4 grace period in seconds. |
| `server.nfs.trustedInterfaces` | list of string | `[ "br0" "tailscale0" ]` | Interfaces on which the firewall opens TCP/2049. |

`sharenfs` values containing the exact comma-delimited `crossmnt` option cause
the reconciler to set `sharenfs=off` on undeclared descendant filesystems
before reapplying the declarations. Explicit child declarations are preserved.

### `nixshare.server.cifs.*` — SMB server provider (NixOS only)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `server.cifs.enable` | bool | `false` | Enables Samba, discovery, firewall scoping, and the reconcile unit. |
| `server.cifs.sharesmb` | list of string | `[ ]` | ZFS datasets to set `sharesmb=on`; descendant datasets are then set back to `off`. Names must match `[A-Za-z0-9_.:/-]+` (asserted). |
| `server.cifs.netbiosName` | string | required | NetBIOS name announced by the server. |
| `server.cifs.workgroup` | string | `"WORKGROUP"` | SMB workgroup name. |
| `server.cifs.trustedInterfaces` | list of string | `[ "br0" "tailscale0" ]` | Interfaces on which the firewall and Avahi discovery are opened. |
| `server.cifs.discoveryAddress` | null or string | `null` | Pins the `services.samba-wsdd` interface; `null` leaves wsdd on all interfaces. |

The provider never seeds SMB passwords; authentication is supplied per Unix
user with `smbpasswd`.

### `nixshare.systemManager.*` — system-manager host

| Option | Type | Default | Purpose |
|---|---|---|---|
| `systemManager.packageReconcilerUnit` | null or string | `null` | Optional host unit that installs the declared Arch packages; nixshare's ownership unit runs after and requires it. |

### `nixshare.applications.<name>.*` — cluster declarations

These options exist in `nixidyModules.nixshare`. They share the `nixshare`
namespace with the host options but are never evaluated together: the host
options are NixOS/system-manager modules, and these are nixidy modules.

`nixshare.applications` is an attribute set of submodules. `app` selects from
the catalogue and the declaration key names the workload. Rows marked
*factory* are declared by the `nixk3s` consumer factory that builds this
module; the remaining rows are added or overridden by `modules/cluster.nix`.

| Option | Type | Default | Purpose |
|---|---|---|---|
| `app` | enum: `pingvin`, `versitygw`, `syncthing` (factory) | required | Which catalogued application this declaration is. |
| `version` | string | required | Image tag, required with no default. |
| `namespace` | string (factory) | `nixshare.clusterPlatform.namespace` | Namespace the workload's objects are rendered into. |
| `project` | string (factory) | `nixshare.clusterPlatform.project` | Argo CD project for the rendered Application. |
| `enable` | bool | `true` | Set `false` to park a declaration without rendering it. |
| `objectName` | null or string | `null` | Name the objects carry when it differs from the declaration key. |
| `adopt` | bool | `false` | Ask the delivery layer for server-side apply and server-side diff. |
| `createNamespace` | bool | `false` | Whether this workload anchors its namespace; at most one workload per namespace may. |
| `slot` | null or unsigned integer | `null` | Position in the fleet's ordered identity space. |
| `exposure` | enum: `internal`, `nb`, `public` | `internal` | Reachability class of the workload. |
| `scaling` | enum: `always`, `scale-to-zero` | `always` | Whether the workload may idle to zero replicas. |
| `wake` | null or enum: `keda`, `sablier` | `null` | Wake front for a scale-to-zero workload. |
| `state` | attribute set of submodule | `{ }` | Backing for each directory the catalogue says the application writes. |
| `state.<key>.claim` | null or string | `null` | Name of an existing PersistentVolumeClaim. |
| `state.<key>.hostPath` | null or string | `null` | Directory on the node. |
| `state.<key>.readOnly` | bool | `false` | Whether the mount is read-only. |
| `credentials` | attribute set of submodule | `{ }` | Secret holding each credential the catalogue names. |
| `credentials.<key>.secret` | string | the credential key | Name of an existing Secret. |
| `credentials.<key>.keys` | attribute set of string | `{ }` | Variable name to key inside the Secret. |
| `env` | attribute set of string | `{ }` | Plain environment variables this deployment adds. |
| `envFromSecrets` | list of string | `[ ]` | Secrets loaded wholesale with `envFrom`. |
| `secretEnv` | attribute set of submodule | `{ }` | Additional per-variable references to Secrets. |
| `secretEnv.<VAR>.secret` | string | required | Name of an existing Secret. |
| `secretEnv.<VAR>.key` | string | required | Key inside that Secret. |
| `resources` | submodule | `{ }` | CPU and memory requested and limited by this deployment. |
| `resources.cpu.request` | null or string | `null` | Scheduler request, e.g. `"50m"`. |
| `resources.cpu.limit` | null or string | `null` | CPU ceiling. |
| `resources.memory.request` | null or string | `null` | Scheduler request, e.g. `"64Mi"`. |
| `resources.memory.limit` | null or string | `null` | Memory ceiling. |
| `args` | list of string | `[ ]` | Arguments added between the catalogue's flags and its positional tail. |
| `image` | null or string | `null` | Whole image reference, overriding repository and version. |

The module asserts, among other things: every directory the catalogue names is
backed; each backing is exactly one of `claim` or `hostPath`; every credential
the catalogue names is supplied with exactly the variables it reads; a Secret
is not named twice across `credentials`, `envFromSecrets`, and `secretEnv`;
`scale-to-zero` is refused for an application the catalogue says must not
idle; at most one workload per namespace may set `createNamespace`; and slots
are unique. A `scale-to-zero` workload with no `wake` produces a warning, not
an error.

### `nixshare.clusterPlatform.*` and cluster reports

| Option | Type | Default | Purpose |
|---|---|---|---|
| `clusterPlatform.namespace` | string (factory) | `"nixshare"` (`mkDefault`) | Default namespace for workloads that do not set one. |
| `clusterPlatform.project` | string (factory) | `"nixshare"` (`mkDefault`) | Default Argo CD project for rendered Applications. |
| `clusterSlots` | read-only report (factory) | — | Declaration key to slot. |
| `renderedByGrammar` | read-only list (factory) | — | Workloads rendered through the grammar. |
| `renderedDirectly` | read-only list (factory) | — | Workloads rendered outside the grammar. |
| `notRendered` | read-only list (factory) | — | Declarations that render nothing. |

### Recognized `cacheSettings` keys

NFS (`modules/providers/nfs.nix`):

| Key | Default | Purpose |
|---|---|---|
| `nfsvers` | `"4.2"` | NFS protocol version. |
| `timeo` | `"50"` | RPC retry timeout in deciseconds. |
| `retrans` | `"3"` | RPC retransmission count. |
| `actimeo` | `"60"` | Attribute-cache timeout in seconds. |
| `lookupcache` | `"positive"` | Lookup-cache policy. |
| `nconnect` | `"8"` | Number of connections per mount. |
| `fsc` | `"false"` | `"true"` adds `fsc` and requires the fscache provider. |
| `softreval` | `"false"` | `"true"` adds `softreval`. |

The NFS base options are `nfsvers`, `soft`, `timeo`, `retrans`, `noatime`,
`_netdev`, `nofail`, `actimeo`, `lookupcache`, and `nconnect`, followed by
`fsc` / `softreval` when requested, then `extraOptions`. Mounts are always
`soft`, never `hard`.

CIFS (`modules/providers/cifs.nix`):

| Key | Default | Purpose |
|---|---|---|
| `vers` | `"3.1.1"` | SMB protocol version. |
| `cache` | `"strict"` | SMB cache mode; `loose` is opt-in per share. |

The CIFS base options are `vers`, `cache`, `noatime`, `_netdev`, `nofail`, and
either `credentials=<credentialsFile>` or `guest`, then `extraOptions`.

Unrecognized keys are ignored by the provider for that protocol; use
`extraOptions` for anything else.

## How the watchdog works

`nixshare-watchdog` (`pkgs/nixshare-watchdog.nix`) is a shell tool run by
`nixshare-watchdog.service` (`Type = "oneshot"`, root, no sandboxing) and
started every `watchdog.pollIntervalSec` by `nixshare-watchdog.timer`. It
reads `/etc/nixshare/watchdog.json`, which contains only
`(name, mountpoint, automountTimeoutSec)` triples plus the optional alert
command. On every tick, for every configured share:

1. Resolve the mountpoint with `systemd-escape --path --suffix=mount`.
2. Skip the share unless `systemctl show -p ActiveState --value` reports
   `activating`.
3. Compute elapsed time from `InactiveExitTimestamp`.
4. When elapsed time is at least the share's `automountTimeoutSec`, run
   `umount -f -l "$mountpoint"` directly. It does not stop the unit or wait for
   the blocked mount helper: a mount attempt stuck in an uninterruptible wait
   cannot be killed, and the lazy force-unmount detaches the mountpoint at the
   VFS level.
5. Run `systemctl reset-failed`, then send the alert if one is configured.

The watchdog is protocol-blind; it never reads the share's `protocol`. A failed
alert command does not block or undo the unmount.

## How the health monitor works

`nixshare-health` (`pkgs/nixshare-health.nix`) covers a mount that is
`active` and readable but whose operations take seconds. The watchdog cannot
see this state because the unit never leaves `active`. The service is also
`Type = "oneshot"`, root, and unsandboxed; its `TimeoutStartSec` comes from
`health.recoveryTimeoutSec`.

For each peer group, each tick:

1. Probe each share whose unit is `active` with two read-only operations,
   each bounded by `probeTimeoutSec`: a `stat()` of a name that cannot exist
   (so `lookupcache=positive` cannot serve it from cache), and a names-only
   `ls -U1 --color=never` of the mountpoint. A probe exceeding
   `degradedLatencyMs`, a failed directory scan, or a probe timeout counts the
   share as degraded. With `probeUser` set, both
   probes run under that identity via `setpriv`; all decisions and recovery
   remain root.
2. Require `consecutiveFailures` consecutive degraded ticks before acting.
3. Check the peer's own port (TCP/2049 for NFS, 445 for CIFS) with a
   `/dev/tcp` connect. If the server is unreachable, alert and stop: a server
   outage is not a client wedge.
4. Respond according to `recovery`:
   - `alert` reports and takes no action.
   - `reset-client` is NFS-only and explicitly opt-in. It stops every mount
     and automount of the peer, stops `cachefilesd` if running, unloads the
     `cachefiles` module, and waits up to `resetTeardownTimeoutSec` for the
     captured NFS client, volume rows, and live TCP/2049 transports to
     disappear. The mounts are then restored, starting every automount before
     starting any mount. If kernel state remains, it reports `RESET
     INCOMPLETE` rather than claiming a successful reset.
   `cooldownSec` rate-limits both recovery and alert-only notifications.

`reset-client` refuses to run when any live mount of the same server lies
outside the declared shares. NFS keeps one `nfs_client` per server, shared by
every mount of it; an undeclared mount keeps the refcount above zero, so the
reset would stop everything and still not destroy the client. Coverage is
judged by subtree: a mount at or beneath a declared mountpoint is owned by
that share. A teardown marker under `health.stateDir` is retained until every
restore step succeeds; `ExecStopPost` runs `nixshare-health --heal-only` to
replay an interrupted teardown.

## Server-side exports

`nixshare.server.nfs` enables `services.nfs.server` with NFSv4.0, 4.1, and 4.2
only (versions 2 and 3 are disabled), sets the idmapd domain, opens TCP/2049 on
`trustedInterfaces`, and runs `nfs-shares-apply.service`. That oneshot applies
each declared `sharenfs` value with `zfs set sharenfs=...` and then
`zfs share -a`. Under a `crossmnt` root it first sets undeclared descendants to
`sharenfs=off`, because ZFS property inheritance would otherwise materialize
every descendant as a separate export. It is tolerant of a pool that is not
yet imported.

`nixshare.server.cifs` enables Samba with usershares, nmbd, `samba-wsdd`, and
Avahi, opens the SMB and discovery ports on `trustedInterfaces`, and runs
`smb-shares-apply.service`. That oneshot sets `sharesmb=on` for each declared
tree, sets every descendant back to `sharesmb=off`, and then `zfs share -a`.
It also orders `zfs-share.service` after `samba-smbd.service`, because upstream
OpenZFS orders it after a unit name that does not exist on NixOS.

Both server providers are `nixosModules`-only; there is no system-manager
equivalent for `services.nfs.server`, `services.samba`, `services.avahi`, or
`services.samba-wsdd`. They are independent of the client schema: a host can
export without importing `nixshare.shares`, and vice versa.

## Cluster applications

`nixidyModules.nixshare` is a translator, not a renderer. It defines workloads
into `nixk3s.apps`; the `nixk3s` grammar renders the Argo CD Application,
Namespace, Deployment, and Service, and this module renders no Kubernetes
object of its own. The grammar module must be imported alongside it.

The catalogue in `lib/applications.nix` holds facts about the software
everywhere: image repository, ports, the paths inside the container it writes,
whether each path may be created empty, which directories need a write probe,
which environment variables a credential is read from, whether idling is safe,
readiness/liveness budgets, kernel privileges (or `null` when unestablished),
and the positional words a command line must end with. A declaration supplies
the cluster-specific half: which claim or node path backs each directory,
which Secret and key hold each credential, CPU and memory budgets, added
arguments, a whole image reference, object naming, adoption, namespace
anchoring, slot, exposure, scaling, and wake front.

The catalogue holds three applications: `pingvin` (file sharing),
`versitygw` (S3 gateway over a POSIX tree), and `syncthing` (peer-to-peer
folder replication).

## Checks and tests

`checks.<system>` are derivations built by `nix flake check`. Each fails if
its property does not hold.

| Check | Systems | What it verifies |
|---|---|---|
| `nixshare-sharenfs-injection-guard` | both | An ordinary `sharenfs` dataset name evaluates; a hostile name is rejected by assertion; the rendered `nfs-shares-apply` script for a hostile name is byte-exact against an independently built, fully escaped expected script; and a `crossmnt` declaration renders the descendant-collapse branch. |
| `nixshare-client-provider-contract` | both | Evaluating the core plus all three NixOS client providers yields `nfs-utils` and `cifs-utils` in `archPackages`, `cachefilesd` in `aurPackages` and not in `archPackages`, NFS and CIFS in `boot.supportedFilesystems`, `services.cachefilesd.enable`, and the default `health.recovery = "alert"`. |
| `nixshare-system-manager-provider-contract` | both | The same package and cache intent through the system-manager modules, plus the ordering links between the package-ownership unit and the cachefilesd reconcile unit. |
| `nixshare-syncthing-contract` | both | `syncthing.enable = true` adds `syncthing` to `archPackages` and not to `aurPackages`; `false` contributes no packages. It is evaluated with no shares and no provider modules. |
| `nixshare-health-clean-path-contract` | both | Inspects the rendered `nixshare-health` executable: absolute Bash path, `gawk` and `gnugrep` on its PATH, the names-only directory probe, the `setpriv` probe path, absence of `ls -la`, absence of direct mount-unit restarts, and the TERM trap. |
| `nixshare-health-reset-behavior` | both | Runs the reset/restore fixture scripts against stubbed system state: NFS client and transport teardown detection, complete versus retained teardown, restore ordering (cachefilesd, then all automounts, then mounts), idempotent retry, and orphan replay. |
| `cluster-eval` | `x86_64-linux` | Evaluates the cluster module through nixidy and the real `nixk3s.apps` grammar: the example surface renders, an empty surface renders nothing, every refusal fires with the expected message exactly once, catalogue integrity holds for every entry, and the warning cases behave as described. |
| `cluster-render` | `x86_64-linux` | Renders `examples/all/values.nix` and reads the YAML back with `yq-go`: rendered workload set, ports and protocols, `Recreate` strategies, mount paths and `hostPath` types, claim-backed volumes, the write-probe init container, credential references without literal values, command-line ordering, probes, security context absence, resources, and Services with no pinned addresses. |

The shell files in `tests/` are fixtures, not a separate test runner. They are
embedded into the `nixshare-health-reset-behavior` check with
`builtins.readFile`.

In CI, `.ci/run-cached.sh` runs the ccid check selections. It accepts
`native,list` or `native,eval,list`; `.ci/jobs.json` currently selects
`native` and `list` for the `verify` job. The `list` mode shows the available
native checks, and `eval` evaluates every declared system without building it,
including `aarch64-linux`; no ARM derivation is built.

## Security

`nixshare-watchdog.service` and `nixshare-health.service` both run as root with
no sandboxing directives. This is deliberate. The watchdog's `umount -f -l`
must land in the host's shared mount namespace; systemd's namespace-based
protections would give the unit a private mount namespace and silently turn
the force-unmount into a no-op. The health monitor performs the same kind of
unmount, stops and starts mount and automount units, and unloads the
`cachefiles` module, all of which require the host namespace and elevated
privileges.

The generated `systemd.mounts` and `systemd.automounts` entries carry no
privilege beyond what the kernel's `mount.nfs` / `mount.cifs` helpers already
require.

## Non-goals

- **A resident watchdog daemon.** Both monitors are timer-driven oneshots that
  keep no process state between ticks; the little cross-tick health state
  lives in files under `health.stateDir`.
- **Retrying or backing off a failed mount.** That is left to `nofail`,
  `_netdev`, and the automount trigger.
- **Address-resolution logic.** `peer` is a name; nixshare performs no IP or
  hostname failover of its own.

## Repository layout

| Path | What |
|---|---|
| `flake.nix` | Module, package, lib, and check outputs for both supported systems |
| `modules/core.nix` | `shares`, `watchdog`, and `health` schema; provider registry; timers; JSON renders |
| `modules/providers/nfs.nix` | NFS mount/automount generation and `cacheSettings` interpretation |
| `modules/providers/cifs.nix` | CIFS mount/automount generation and `cacheSettings` interpretation |
| `modules/providers/fscache.nix` | Shared FS-Cache policy schema and package intent |
| `modules/providers/nfs-server.nix` | NFSv4 export provider |
| `modules/providers/cifs-server.nix` | Samba SMB export provider |
| `modules/nixos/` | NixOS adapters over the client providers |
| `modules/system-manager/` | system-manager adapters, including Arch package ownership |
| `modules/zfs-names.nix` | Shared ZFS dataset-name predicate used by both server providers |
| `modules/cluster.nix` | Cluster translator defining into `nixk3s.apps` |
| `lib/applications.nix` | The cluster catalogue |
| `pkgs/nixshare-watchdog.nix` | The watchdog executable |
| `pkgs/nixshare-health.nix`, `pkgs/nixshare-health-reset.sh`, `pkgs/nixshare-health-restore.sh` | The health monitor and its teardown/restore helpers |
| `checks/cluster-eval.nix`, `checks/cluster-render.nix` | The cluster checks |
| `examples/all/values.nix` | Placeholder values for the cluster render check; nothing in it is real |
| `tests/` | Shell fixtures embedded into the health checks |
| `experiments/` | Throwaway trials and open questions |
| `CONTRIBUTING.md` | The provider contract |
| `LICENSE-MIT`, `LICENSE-APACHE` | MIT OR Apache-2.0 |

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
