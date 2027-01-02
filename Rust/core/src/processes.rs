//! What is running and how busy the Mac is, straight from the kernel (no helper programs).

use std::{
    collections::HashMap,
    ffi::{CStr, c_void},
    mem::{size_of, zeroed},
    sync::Mutex,
    time::Instant,
};

#[derive(Clone, Debug, uniffi::Record)]
pub struct RunningProcess {
    pub pid: i32,
    pub name: String,
    /// Percent of one core; may exceed 100.
    pub cpu: f64,
    /// Physical footprint, as Activity Monitor shows it.
    pub memory: u64,
}

/// An app and all its helpers, or the processes that share a program name.
#[derive(Clone, Debug, uniffi::Record)]
pub struct ProcessFamily {
    pub id: String,
    pub name: String,
    pub app_path: Option<String>,
    pub members: Vec<RunningProcess>,
}

#[derive(Default, uniffi::Object)]
pub struct ProcessMeter {
    last: Mutex<Option<(Instant, HashMap<i32, u64>)>>,
}

#[uniffi::export]
impl ProcessMeter {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// CPU is measured since the previous call, so the first call reports 0 for it.
    pub fn sample(&self) -> Vec<ProcessFamily> {
        let mut last = self.last.lock().unwrap();
        let now = Instant::now();
        let mut cpu_now = HashMap::new();
        let mut families: HashMap<String, ProcessFamily> = HashMap::new();
        for pid in all_pids() {
            let (Some(task), Some(path)) = (task_info(pid), path_of(pid)) else { continue };
            let nanos = to_nanos(task.pti_total_user.wrapping_add(task.pti_total_system));
            cpu_now.insert(pid, nanos);
            let cpu = last.as_ref().map_or(0.0, |(then, before)| {
                let wall = now.duration_since(*then).as_nanos() as f64;
                let spent = before.get(&pid).map_or(0, |b| nanos.saturating_sub(*b));
                if wall > 0.0 { spent as f64 / wall * 100.0 } else { 0.0 }
            });
            let (id, name, app_path) = family_of(&path);
            families
                .entry(id.clone())
                .or_insert_with(|| ProcessFamily { id, name, app_path, members: Vec::new() })
                .members
                .push(RunningProcess {
                    pid,
                    name: file_name(&path).into(),
                    cpu,
                    memory: footprint(pid).unwrap_or(task.pti_resident_size),
                });
        }
        *last = Some((now, cpu_now));
        families.into_values().collect()
    }
}

/// From <sys/proc_info.h>.
const PROC_ALL_PIDS: u32 = 1;

/// Groups by the outermost .app bundle; other processes group by program name.
fn family_of(path: &str) -> (String, String, Option<String>) {
    if let Some(i) = path.find(".app/") {
        let app = path[..i + 4].to_string();
        let name = file_name(&path[..i]).to_string();
        return (app.clone(), name, Some(app));
    }
    let name = file_name(path).to_string();
    (name.clone(), name, None)
}

fn file_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

fn all_pids() -> Vec<i32> {
    // SAFETY: the buffer is as long as the size passed, and only what was written is kept.
    unsafe {
        let bytes = libc::proc_listpids(PROC_ALL_PIDS, 0, std::ptr::null_mut(), 0);
        let mut pids = vec![0i32; bytes.max(0) as usize / size_of::<i32>() + 32];
        let size = (pids.len() * size_of::<i32>()) as i32;
        let got = libc::proc_listpids(PROC_ALL_PIDS, 0, pids.as_mut_ptr().cast(), size);
        pids.truncate(got.max(0) as usize / size_of::<i32>());
        pids.retain(|p| *p > 0);
        pids
    }
}

/// One of the plain C structures `proc_pidinfo` fills in.
///
/// # Safety
/// `T` must be the structure that belongs to `flavor`, valid when all zero.
unsafe fn pid_info<T>(pid: i32, flavor: i32) -> Option<T> {
    unsafe {
        let mut info: T = zeroed();
        let size = size_of::<T>() as i32;
        (libc::proc_pidinfo(pid, flavor, 0, (&raw mut info).cast(), size) == size).then_some(info)
    }
}

fn task_info(pid: i32) -> Option<libc::proc_taskinfo> {
    unsafe { pid_info(pid, libc::PROC_PIDTASKINFO) }
}

/// The moment a process started (microseconds since 1970), or `None` if it isn't there.
pub fn start_time(pid: i32) -> Option<u64> {
    let info: libc::proc_bsdinfo = unsafe { pid_info(pid, libc::PROC_PIDTBSDINFO)? };
    Some(info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
}

fn path_of(pid: i32) -> Option<String> {
    let mut buf = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: the kernel writes at most `buf.len()` bytes and returns how many.
    let n = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    (n > 0).then(|| String::from_utf8_lossy(&buf[..n as usize]).into_owned())
}

fn rusage(pid: i32) -> Option<libc::rusage_info_v4> {
    // SAFETY: flavor V4 fills in exactly this structure.
    unsafe {
        let mut info: libc::rusage_info_v4 = zeroed();
        let ok = libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V4, (&raw mut info).cast());
        (ok == 0).then_some(info)
    }
}

fn footprint(pid: i32) -> Option<u64> {
    rusage(pid).map(|i| i.ri_phys_footprint)
}

pub struct Usage {
    pub cpu_nanos: u64,
    pub footprint: u64,
    pub resident: u64,
}

pub fn usage(pid: i32) -> Option<Usage> {
    rusage(pid).map(|i| Usage {
        cpu_nanos: to_nanos(i.ri_user_time.wrapping_add(i.ri_system_time)),
        footprint: i.ri_phys_footprint,
        resident: i.ri_resident_size,
    })
}

pub fn process_name(pid: i32) -> String {
    path_of(pid).map_or_else(|| format!("pid{pid}"), |p| file_name(&p).into())
}

/// Every process that `root` started, and those they started, parents first. At most `limit`.
pub fn descendants(root: i32, limit: usize) -> Vec<i32> {
    let mut all = vec![root];
    let mut i = 0;
    while i < all.len() && all.len() <= limit {
        let mut pids = [0i32; 256];
        // SAFETY: the size passed is the buffer's own; the answer counts process IDs.
        let n = unsafe { libc::proc_listchildpids(all[i], pids.as_mut_ptr().cast(), size_of_val(&pids) as i32) };
        for pid in &pids[..(n.max(0) as usize).min(pids.len())] {
            if *pid > 0 && !all.contains(pid) {
                all.push(*pid);
            }
        }
        i += 1;
    }
    all.remove(0);
    all.truncate(limit);
    all
}

#[repr(C)]
struct Timebase {
    numer: u32,
    denom: u32,
}

unsafe extern "C" {
    fn mach_timebase_info(info: *mut Timebase) -> i32;
    fn mach_host_self() -> u32;
    fn host_statistics64(host: u32, flavor: i32, info: *mut c_void, count: *mut u32) -> i32;
    fn host_statistics(host: u32, flavor: i32, info: *mut c_void, count: *mut u32) -> i32;
    static vm_kernel_page_size: usize;
}

/// The kernel counts CPU time in its own ticks.
fn to_nanos(ticks: u64) -> u64 {
    static BASE: std::sync::OnceLock<(u64, u64)> = std::sync::OnceLock::new();
    let (numer, denom) = *BASE.get_or_init(|| {
        let mut t = Timebase { numer: 1, denom: 1 };
        unsafe { mach_timebase_info(&mut t) };
        (t.numer.into(), t.denom.max(1).into())
    });
    (u128::from(ticks) * u128::from(numer) / u128::from(denom)) as u64
}

#[derive(Clone, Copy, Debug, Default, uniffi::Record)]
pub struct Load {
    /// 0 to 1.
    pub cpu: f64,
    pub memory_used: u64,
    pub memory_total: u64,
    /// Bytes per second.
    pub net_down: f64,
    pub net_up: f64,
}

#[derive(Default)]
struct Before {
    cpu: Option<[u32; 4]>,
    net: HashMap<String, (u64, u64)>,
    time: Option<f64>,
}

#[derive(Default, uniffi::Object)]
pub struct LoadMeter {
    before: Mutex<Before>,
}

#[uniffi::export]
impl LoadMeter {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// CPU and network are measured since the previous call. `now` is in seconds.
    pub fn sample(&self, now: f64) -> Load {
        let mut before = self.before.lock().unwrap();
        let mut load = Load::default();
        if let Some(cur) = cpu_ticks() {
            load.cpu = before.cpu.map_or(0.0, |prev| cpu_usage(prev, cur));
            before.cpu = Some(cur);
        }
        (load.memory_used, load.memory_total) = memory();
        let net = net_counters();
        let (mut down, mut up) = (0u64, 0u64);
        for (name, cur) in &net {
            if let Some(prev) = before.net.get(name) {
                // A counter that went backwards was reset (reconnect, sleep): that counts as zero.
                down += cur.0.saturating_sub(prev.0);
                up += cur.1.saturating_sub(prev.1);
            }
        }
        before.net = net;
        let elapsed = before.time.map_or(0.0, |t| now - t);
        before.time = Some(now);
        if elapsed > 0.0 {
            load.net_down = (down as f64 / elapsed).min(1e15);
            load.net_up = (up as f64 / elapsed).min(1e15);
        }
        load
    }
}

/// Ticks are user, system, idle, nice. The counters are 32-bit and wrap around.
fn cpu_usage(prev: [u32; 4], cur: [u32; 4]) -> f64 {
    let d: [f64; 4] = std::array::from_fn(|i| f64::from(cur[i].wrapping_sub(prev[i])));
    let total: f64 = d.iter().sum();
    if total > 0.0 { (total - d[2]) / total } else { 0.0 }
}

/// One send right for the whole run: `mach_host_self` adds a reference on every call.
fn host() -> u32 {
    static HOST: std::sync::OnceLock<u32> = std::sync::OnceLock::new();
    *HOST.get_or_init(|| unsafe { mach_host_self() })
}

fn cpu_ticks() -> Option<[u32; 4]> {
    const HOST_CPU_LOAD_INFO: i32 = 3;
    let mut ticks = [0u32; 4];
    let mut count = 4;
    let ok = unsafe { host_statistics(host(), HOST_CPU_LOAD_INFO, ticks.as_mut_ptr().cast(), &mut count) };
    (ok == 0).then_some(ticks)
}

/// Activity Monitor's "Memory Used": app (internal - purgeable) + wired + compressed.
fn memory() -> (u64, u64) {
    const HOST_VM_INFO64: i32 = 4;
    // SAFETY: `count` says how long the structure is, in 4-byte units.
    unsafe {
        let mut total = 0u64;
        let mut size = size_of::<u64>();
        libc::sysctlbyname(c"hw.memsize".as_ptr(), (&raw mut total).cast(), &mut size, std::ptr::null_mut(), 0);
        let mut s: libc::vm_statistics64 = zeroed();
        let mut count = (size_of::<libc::vm_statistics64>() / 4) as u32;
        if host_statistics64(host(), HOST_VM_INFO64, (&raw mut s).cast(), &mut count) != 0 {
            return (0, total);
        }
        // Read separately, so purgeable can briefly exceed internal.
        let (internal, purgeable) = (s.internal_page_count, s.purgeable_count);
        let (wired, compressed) = (s.wire_count, s.compressor_page_count);
        let pages = u64::from(internal.saturating_sub(purgeable)) + u64::from(wired) + u64::from(compressed);
        ((pages * vm_kernel_page_size as u64).min(total), total)
    }
}

/// Received and sent bytes of each physical ("en") interface that is up. These 64-bit counters don't
/// wrap every 4 GB the way `getifaddrs`' do.
fn net_counters() -> HashMap<String, (u64, u64)> {
    let mut out = HashMap::new();
    let mut mib = [libc::CTL_NET, libc::PF_ROUTE, 0, 0, libc::NET_RT_IFLIST2, 0];
    let mut len = 0usize;
    // SAFETY: the first call asks for the size; every read below stays inside `buf`.
    unsafe {
        let none = std::ptr::null_mut();
        if libc::sysctl(mib.as_mut_ptr(), 6, none, &mut len, none, 0) != 0 {
            return out;
        }
        len += 1024; // an interface may appear in between
        let mut buf = vec![0u8; len];
        if libc::sysctl(mib.as_mut_ptr(), 6, buf.as_mut_ptr().cast(), &mut len, none, 0) != 0 {
            return out;
        }
        buf.truncate(len);
        let mut rest = &buf[..];
        while rest.len() >= 4 {
            let size = usize::from(u16::from_ne_bytes([rest[0], rest[1]]));
            if size < 4 || size > rest.len() {
                break;
            }
            if i32::from(rest[3]) == libc::RTM_IFINFO2 && size >= size_of::<libc::if_msghdr2>() {
                let m: libc::if_msghdr2 = rest.as_ptr().cast::<libc::if_msghdr2>().read_unaligned();
                let mut name = [0; libc::IF_NAMESIZE];
                let up = m.ifm_flags & libc::IFF_UP != 0;
                if up && !libc::if_indextoname(m.ifm_index.into(), name.as_mut_ptr()).is_null() {
                    let name = CStr::from_ptr(name.as_ptr()).to_string_lossy();
                    if name.starts_with("en") {
                        out.insert(name.into_owned(), (m.ifm_data.ifi_ibytes, m.ifm_data.ifi_obytes));
                    }
                }
            }
            rest = &rest[size..];
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn helpers_belong_to_their_app() {
        let main = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/X.framework/Helpers/Helper.app/Contents/MacOS/Helper";
        assert_eq!(family_of(main), family_of(helper));
        assert_eq!(family_of(main).1, "Google Chrome");
        assert_eq!(family_of("/usr/libexec/mds_stores"), ("mds_stores".into(), "mds_stores".into(), None));
    }

    #[test]
    fn sees_this_process_and_its_work() {
        let meter = ProcessMeter::new();
        meter.sample();
        let t = Instant::now();
        while t.elapsed().as_millis() < 200 {
            std::hint::black_box(t.elapsed());
        }
        let me = std::process::id() as i32;
        let all = meter.sample();
        let mine = all.iter().flat_map(|f| &f.members).find(|p| p.pid == me).expect("this process");
        assert!(mine.cpu > 30.0 && mine.memory > 100_000, "{mine:?}");
        assert!(start_time(me).is_some() && start_time(-5).is_none());
    }

    #[test]
    fn cpu_usage_copes_with_wrapping() {
        assert_eq!(cpu_usage([0; 4], [30, 20, 50, 0]), 0.5);
        assert_eq!(cpu_usage([5; 4], [5; 4]), 0.0);
        assert_eq!(cpu_usage([u32::MAX - 9, 0, 0, 0], [10, 0, 20, 0]), 0.5);
    }

    #[test]
    fn load_is_sane() {
        let m = LoadMeter::new();
        m.sample(0.0);
        let l = m.sample(1.0);
        assert!((0.0..=1.0).contains(&l.cpu) && l.net_down >= 0.0);
        assert!(l.memory_used > 1 << 28 && l.memory_used <= l.memory_total, "{l:?}");
        assert!(net_counters().keys().all(|k| k.starts_with("en")));
    }
}
