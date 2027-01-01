//! Handler installation and the per-OS minidump write. Everything the handler needs is prepared
//! at install time (an open file), so the crash path only duplicates a descriptor and writes.

use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use crash_handler::{CrashContext, CrashEventResult, CrashHandler};

static HANDLER: Mutex<Option<CrashHandler>> = Mutex::new(None);
static FILE: Mutex<Option<(File, PathBuf)>> = Mutex::new(None);

pub fn installed() -> bool {
    HANDLER.lock().is_ok_and(|h| h.is_some())
}

pub fn install(path: &Path) -> io::Result<()> {
    uninstall();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let file = File::create(path)?;
    *FILE.lock().map_err(|_| io::Error::other("lock"))? = Some((file, path.to_owned()));
    // SAFETY: the closure only dups a descriptor and calls the writer, which is designed for
    // crash context (no allocation-free guarantee on every OS; see the guide's limits).
    let event = unsafe { crash_handler::make_crash_event(|cc: &CrashContext| on_crash(cc)) };
    let handler = CrashHandler::attach(event).map_err(|e| io::Error::other(e.to_string()))?;
    *HANDLER.lock().map_err(|_| io::Error::other("lock"))? = Some(handler);
    Ok(())
}

pub fn uninstall() {
    if let Ok(mut h) = HANDLER.lock() {
        *h = None;
    }
    if let Ok(mut f) = FILE.lock() {
        if let Some((_, p)) = f.take() {
            let _ = std::fs::remove_file(p);
        }
    }
}

fn on_crash(cc: &CrashContext) -> CrashEventResult {
    if !crate::enabled() {
        return CrashEventResult::Handled(false);
    }
    // try_lock: never wait inside a crash handler
    let Ok(guard) = FILE.try_lock() else {
        return CrashEventResult::Handled(false);
    };
    let Some(Ok(mut file)) = guard.as_ref().map(|(f, _)| f.try_clone()) else {
        return CrashEventResult::Handled(false);
    };
    CrashEventResult::Handled(write(cc, &mut file))
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn write(cc: &CrashContext, file: &mut File) -> bool {
    use minidump_writer::minidump_writer::MinidumpWriter;
    let mut w = MinidumpWriter::new(cc.pid, cc.tid);
    w.set_crash_context(minidump_writer::crash_context::CrashContext { inner: cc.clone() });
    w.dump(file).is_ok()
}

#[cfg(target_os = "windows")]
fn write(cc: &CrashContext, file: &mut File) -> bool {
    use crash_context::CrashContext as Owned;
    let owned = Owned {
        exception_pointers: cc.exception_pointers,
        exception_code: cc.exception_code,
        process_id: cc.process_id,
        thread_id: cc.thread_id,
    };
    minidump_writer::minidump_writer::MinidumpWriter::dump_crash_context(owned, None, file).is_ok()
}

#[cfg(target_os = "macos")]
fn write(cc: &CrashContext, file: &mut File) -> bool {
    use crash_context::CrashContext as Owned;
    let owned = Owned {
        task: cc.task,
        thread: cc.thread,
        handler_thread: cc.handler_thread,
        exception: cc.exception,
    };
    let mut w = minidump_writer::minidump_writer::MinidumpWriter::with_crash_context(owned);
    w.dump(file).is_ok()
}
