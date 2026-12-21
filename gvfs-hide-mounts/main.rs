// gvfs-hide-mounts — tag every mount of a configured filesystem TYPE with
// the `x-gvfs-hide` userspace mount option in /run/mount/utab, the exact
// field GVfs's should_include() (monitor/udisks2/gvfsudisks2volumemonitor.c)
// checks before ever falling through to its "is this under $HOME? -> show
// it" default (which is why every NFS/CIFS share and every liblxc rbind
// shows up as an ejectable "Device" in Thunar/Nautilus with no filesystem-
// type check anywhere in the actual upstream logic).
//
// Filesystem-TYPE based, not path/share based: a declared share, an NFSv4
// crossmnt child the kernel auto-creates on traversal, and a nested dataset
// carried along by a liblxc recursive bind are all covered identically,
// with zero enumeration and no per-host share list to keep in sync. The
// only per-host input is the short list of filesystem types passed on argv
// (e.g. "nfs4,nfs,cifs,smb3" on a client that mounts NFS/SMB shares itself,
// "zfs,xfs,btrfs" on a container whose home tree is a liblxc rbind of the
// host's real filesystems).
//
// A mount already carrying a REAL utab record (produced by an actual
// mount(8)/mount.nfs4 invocation — every declared nixshare/systemd share)
// just gets x-gvfs-hide appended if missing; its lifecycle stays entirely
// libmount's own. A mount with NO real utab record at all (every crossmnt
// or rbind-nested child — nothing ever calls mount(8) for those, the
// kernel creates them directly) gets a synthetic line tagged with an extra
// marker option so it can be safely pruned once the underlying mount
// disappears, without this tool ever touching an entry it didn't create.

use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::io::AsRawFd;
use std::process::{Command, Stdio};
use std::time::Duration;

const UTAB: &str = "/run/mount/utab";
const LOCK: &str = "/run/mount/utab.lock";
const MARKER: &str = "x-nixarch-gvfs-hide-shim";
const SWEEP_INTERVAL: Duration = Duration::from_secs(30);

extern "C" {
    fn flock(fd: i32, operation: i32) -> i32;
}
const LOCK_EX: i32 = 2;
const LOCK_UN: i32 = 8;

struct UtabLock(File);

impl UtabLock {
    fn acquire() -> Self {
        let f = OpenOptions::new()
            .create(true)
            .write(true)
            .open(LOCK)
            .expect("open utab.lock");
        unsafe {
            flock(f.as_raw_fd(), LOCK_EX);
        }
        UtabLock(f)
    }
}

impl Drop for UtabLock {
    fn drop(&mut self) {
        unsafe {
            flock(self.0.as_raw_fd(), LOCK_UN);
        }
    }
}

fn field(line: &str, prefix: &str) -> Option<String> {
    line.split_whitespace()
        .find_map(|tok| tok.strip_prefix(prefix).map(str::to_string))
}

fn write_utab_atomic(lines: &[String]) {
    let tmp = format!("{}.tmp.{}", UTAB, std::process::id());
    {
        let mut f = File::create(&tmp).expect("write utab tmp");
        for l in lines {
            writeln!(f, "{}", l).unwrap();
        }
    }
    fs::rename(&tmp, UTAB).expect("rename utab tmp -> utab");
}

/// Ensure `target` (mounted from `source`) carries x-gvfs-hide. No-op if
/// it already does. Appends the option to a real entry if one exists
/// without it; otherwise fabricates a marked synthetic entry.
fn tag(target: &str, source: &str) {
    let _lock = UtabLock::acquire();
    let content = fs::read_to_string(UTAB).unwrap_or_default();
    let needle = format!("TARGET={} ", target);
    let mut found = false;
    let mut changed = false;
    let mut out: Vec<String> = Vec::new();

    for line in content.lines() {
        if line.contains(&needle) {
            found = true;
            if line.contains("x-gvfs-hide") {
                out.push(line.to_string());
            } else if line.contains("OPTS=") {
                changed = true;
                out.push(line.replacen("OPTS=", "OPTS=x-gvfs-hide,", 1));
            } else {
                changed = true;
                out.push(format!("{} OPTS=x-gvfs-hide", line));
            }
        } else {
            out.push(line.to_string());
        }
    }

    if !found {
        changed = true;
        out.push(format!(
            "SRC={} TARGET={} ROOT=/ OPTS=_netdev,x-gvfs-hide,{}",
            source, target, MARKER
        ));
    }

    if changed {
        write_utab_atomic(&out);
    }
}

/// Every mountpoint currently live, per /proc/self/mountinfo field 5.
fn live_targets() -> HashSet<String> {
    fs::read_to_string("/proc/self/mountinfo")
        .unwrap_or_default()
        .lines()
        .filter_map(|line| line.split_whitespace().nth(4).map(str::to_string))
        .collect()
}

/// (target, source) for every currently mounted filesystem whose type is
/// in `types`, parsed straight from /proc/self/mountinfo (field layout:
/// ... mount-point ... optional-fields "-" fstype source super-options).
fn sweep(types: &HashSet<String>) -> Vec<(String, String)> {
    fs::read_to_string("/proc/self/mountinfo")
        .unwrap_or_default()
        .lines()
        .filter_map(|line| {
            let parts: Vec<&str> = line.split_whitespace().collect();
            let dash = parts.iter().position(|&s| s == "-")?;
            let fstype = *parts.get(dash + 1)?;
            let source = *parts.get(dash + 2)?;
            let target = *parts.get(4)?;
            types
                .contains(fstype)
                .then(|| (target.to_string(), source.to_string()))
        })
        .collect()
}

/// Remove synthetic (marker-tagged) entries whose target is no longer a
/// live mount. Real entries — anything this tool didn't fabricate — are
/// never touched here; their lifecycle belongs to libmount alone.
fn prune() {
    let live = live_targets();
    let _lock = UtabLock::acquire();
    let content = fs::read_to_string(UTAB).unwrap_or_default();
    let mut changed = false;
    let mut out: Vec<String> = Vec::new();

    for line in content.lines() {
        if line.contains(MARKER) {
            if let Some(t) = field(line, "TARGET=") {
                if !live.contains(&t) {
                    changed = true;
                    continue;
                }
            }
        }
        out.push(line.to_string());
    }

    if changed {
        write_utab_atomic(&out);
    }
}

fn reconcile(types: &HashSet<String>) {
    for (target, source) in sweep(types) {
        tag(&target, &source);
    }
    prune();
}

fn main() {
    let types: HashSet<String> = std::env::args()
        .nth(1)
        .expect("usage: gvfs-hide-mounts <comma,separated,fstypes>")
        .split(',')
        .map(str::to_string)
        .collect();
    let types_arg = types.iter().cloned().collect::<Vec<_>>().join(",");

    eprintln!("gvfs-hide-mounts: watching fstypes [{}]", types_arg);
    reconcile(&types);

    {
        let types = types.clone();
        std::thread::spawn(move || loop {
            std::thread::sleep(SWEEP_INTERVAL);
            reconcile(&types);
        });
    }

    loop {
        let mut child = match Command::new("findmnt")
            .args(["--poll", "--types", &types_arg, "-o", "ACTION,TARGET,SOURCE", "-r", "-n"])
            .stdout(Stdio::piped())
            .spawn()
        {
            Ok(c) => c,
            Err(e) => {
                eprintln!("gvfs-hide-mounts: failed to spawn findmnt --poll: {e}");
                std::thread::sleep(Duration::from_secs(5));
                continue;
            }
        };
        let stdout = child.stdout.take().expect("findmnt stdout");
        for line in BufReader::new(stdout).lines().flatten() {
            let cols: Vec<&str> = line.splitn(3, ' ').collect();
            let (Some(&action), Some(&target)) = (cols.first(), cols.get(1)) else {
                continue;
            };
            match action {
                "mount" | "remount" => {
                    let source = cols.get(2).copied().unwrap_or("");
                    tag(target, source);
                }
                "umount" => prune(),
                _ => {}
            }
        }
        let _ = child.wait();
        eprintln!("gvfs-hide-mounts: findmnt --poll exited, restarting in 2s");
        std::thread::sleep(Duration::from_secs(2));
    }
}
