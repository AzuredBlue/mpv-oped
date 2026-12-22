//! Keeps the helper and its decoder out of the way of playback.

use std::path::PathBuf;
use std::process::{Child, Command};

/// How far behind playback this work is.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Priority {
    /// The episode being watched: lowest normal disk priority.
    Low,
    /// Preparing the next one: only when the disk is idle.
    Idle,
}

#[cfg(unix)]
mod os {
    use super::*;

    unsafe extern "C" {
        fn setpriority(which: i32, who: u32, priority: i32) -> i32;
        #[cfg(target_os = "linux")]
        fn syscall(number: std::ffi::c_long, ...) -> std::ffi::c_long;
        #[cfg(target_os = "linux")]
        fn prctl(option: i32, ...) -> i32;
    }

    pub fn lower_priority(priority: Priority) {
        // SAFETY: plain system calls on this process. Children inherit both.
        unsafe {
            setpriority(0, 0, if priority == Priority::Idle { 19 } else { 10 });
            #[cfg(target_os = "linux")]
            {
                #[cfg(target_arch = "x86_64")]
                const IOPRIO_SET: std::ffi::c_long = 251;
                #[cfg(not(target_arch = "x86_64"))]
                const IOPRIO_SET: std::ffi::c_long = 30;
                let class = if priority == Priority::Idle {
                    3 << 13
                } else {
                    2 << 13 | 7
                };
                syscall(IOPRIO_SET, 1i32, 0i32, class);
            }
        }
    }

    pub fn prepare(command: &mut Command, _: Priority) {
        #[cfg(target_os = "linux")]
        // SAFETY: prctl is async-signal-safe. The decoder dies with the helper.
        unsafe {
            use std::os::unix::process::CommandExt;
            command.pre_exec(|| {
                prctl(1, 9i64);
                Ok(())
            });
        }
        #[cfg(not(target_os = "linux"))]
        let _ = command;
    }

    pub fn adopt(_: &Child, _: Priority) {}

    /// The player that started the helper, if it is mpv itself.
    pub fn parent_executable() -> Option<PathBuf> {
        #[cfg(target_os = "linux")]
        return std::fs::read_link(format!("/proc/{}/exe", std::os::unix::process::parent_id()))
            .ok();
        #[cfg(not(target_os = "linux"))]
        None
    }
}

#[cfg(windows)]
mod os {
    use super::*;
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStringExt;
    use std::os::windows::io::AsRawHandle;
    use std::os::windows::process::CommandExt;

    type Handle = *mut c_void;
    const IDLE_PRIORITY_CLASS: u32 = 0x40;
    const BELOW_NORMAL_PRIORITY_CLASS: u32 = 0x4000;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    #[repr(C)]
    #[derive(Default)]
    struct JobLimits {
        times: [i64; 2],
        flags: u32,
        working_set: [usize; 2],
        active_processes: u32,
        affinity: usize,
        priority_class: u32,
        scheduling_class: u32,
        io_counters: [u64; 6],
        memory: [usize; 4],
    }

    #[repr(C)]
    struct ProcessEntry {
        size: u32,
        usage: u32,
        pid: u32,
        heap: usize,
        module: u32,
        threads: u32,
        parent: u32,
        priority: i32,
        flags: u32,
        exe: [u16; 260],
    }

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetCurrentProcess() -> Handle;
        fn GetCurrentProcessId() -> u32;
        fn SetPriorityClass(process: Handle, class: u32) -> i32;
        fn CreateJobObjectW(attributes: *const c_void, name: *const u16) -> Handle;
        fn SetInformationJobObject(job: Handle, class: i32, info: *const c_void, len: u32) -> i32;
        fn AssignProcessToJobObject(job: Handle, process: Handle) -> i32;
        fn CreateToolhelp32Snapshot(flags: u32, pid: u32) -> Handle;
        fn Process32FirstW(snapshot: Handle, entry: *mut ProcessEntry) -> i32;
        fn Process32NextW(snapshot: Handle, entry: *mut ProcessEntry) -> i32;
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> Handle;
        fn QueryFullProcessImageNameW(p: Handle, flags: u32, name: *mut u16, len: *mut u32) -> i32;
        fn CloseHandle(handle: Handle) -> i32;
    }
    #[link(name = "ntdll")]
    unsafe extern "system" {
        fn NtSetInformationProcess(p: Handle, class: i32, info: *const c_void, len: u32) -> i32;
    }

    fn cpu_class(priority: Priority) -> u32 {
        if priority == Priority::Idle {
            IDLE_PRIORITY_CLASS
        } else {
            BELOW_NORMAL_PRIORITY_CLASS
        }
    }

    /// Windows does not pass I/O priority on to children, so it is set on each.
    fn io_priority(process: Handle, priority: Priority) {
        const PROCESS_IO_PRIORITY: i32 = 33;
        let level: u32 = if priority == Priority::Idle { 0 } else { 1 };
        // SAFETY: the handle is valid and the information class takes a u32.
        unsafe {
            NtSetInformationProcess(process, PROCESS_IO_PRIORITY, (&raw const level).cast(), 4);
        }
    }

    pub fn lower_priority(priority: Priority) {
        // SAFETY: the pseudo handle of this process is always valid.
        unsafe {
            SetPriorityClass(GetCurrentProcess(), cpu_class(priority));
            io_priority(GetCurrentProcess(), priority);
        }
    }

    pub fn prepare(command: &mut Command, priority: Priority) {
        command.creation_flags(CREATE_NO_WINDOW | cpu_class(priority));
    }

    /// Ties the decoder to a job that ends when the helper does, however it ends.
    pub fn adopt(child: &Child, priority: Priority) {
        const EXTENDED_LIMITS: i32 = 9;
        const KILL_ON_JOB_CLOSE: u32 = 0x2000;
        let process = child.as_raw_handle() as Handle;
        let limits = JobLimits {
            flags: KILL_ON_JOB_CLOSE,
            ..Default::default()
        };
        // SAFETY: valid handles and a correctly sized structure. The job handle
        // stays open on purpose, so that it closes with this process.
        unsafe {
            let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            let len = size_of::<JobLimits>() as u32;
            SetInformationJobObject(job, EXTENDED_LIMITS, (&raw const limits).cast(), len);
            AssignProcessToJobObject(job, process);
        }
        io_priority(process, priority);
    }

    pub fn parent_executable() -> Option<PathBuf> {
        // SAFETY: every handle is checked and closed, every buffer is sized.
        unsafe {
            let snapshot = CreateToolhelp32Snapshot(2, 0);
            let mut entry: ProcessEntry = std::mem::zeroed();
            entry.size = size_of::<ProcessEntry>() as u32;
            let mut parent = None;
            let mut more = Process32FirstW(snapshot, &mut entry);
            while more != 0 {
                if entry.pid == GetCurrentProcessId() {
                    parent = Some(entry.parent);
                    break;
                }
                more = Process32NextW(snapshot, &mut entry);
            }
            CloseHandle(snapshot);
            let process = OpenProcess(0x1000, 0, parent?);
            if process.is_null() {
                return None;
            }
            let mut name = [0u16; 1024];
            let mut len = name.len() as u32;
            let ok = QueryFullProcessImageNameW(process, 0, name.as_mut_ptr(), &mut len);
            CloseHandle(process);
            (ok != 0).then(|| std::ffi::OsString::from_wide(&name[..len as usize]).into())
        }
    }
}

pub use os::{adopt, lower_priority, prepare};

/// mpv to decode with: the running player when that is mpv, else the one on PATH.
/// Players that only embed libmpv have their own executable, which cannot decode.
pub fn find_mpv() -> PathBuf {
    os::parent_executable()
        .filter(|p| p.file_stem().is_some_and(|s| s.eq_ignore_ascii_case("mpv")))
        .unwrap_or_else(|| "mpv".into())
}
