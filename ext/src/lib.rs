//! `WatchtowerCrash`: installs an in-process crash handler that writes a standard minidump to a
//! file. The handler never touches the network; the GDScript addon sends the file on the next
//! launch. Android arm64 (Quest), Windows, macOS and Linux.

mod dump;

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};

use godot::prelude::*;

struct Extension;

#[gdextension]
unsafe impl ExtensionLibrary for Extension {}

/// Off means the handler returns without writing (consent withdrawn).
static ENABLED: AtomicBool = AtomicBool::new(true);

#[derive(GodotClass)]
#[class(base = RefCounted)]
struct WatchtowerCrash {
    base: Base<RefCounted>,
}

#[godot_api]
impl IRefCounted for WatchtowerCrash {
    fn init(base: Base<RefCounted>) -> Self {
        Self { base }
    }
}

#[godot_api]
impl WatchtowerCrash {
    /// Install the handler; a crash writes `<dir>/<session>.dmp`. False when it could not attach.
    #[func]
    fn install(&mut self, dir: GString, session: GString) -> bool {
        let session: String = session
            .to_string()
            .chars()
            .filter(char::is_ascii_alphanumeric)
            .collect();
        let path = PathBuf::from(dir.to_string()).join(format!("{session}.dmp"));
        ENABLED.store(true, Ordering::SeqCst);
        dump::install(&path).is_ok()
    }

    /// Clean exit: detach and remove the (empty) dump file.
    #[func]
    fn uninstall(&mut self) {
        dump::uninstall();
    }

    #[func]
    fn set_enabled(enabled: bool) {
        ENABLED.store(enabled, Ordering::SeqCst);
    }

    #[func]
    fn is_installed() -> bool {
        dump::installed()
    }

    /// Where the running platform writes its dump format, for the addon's own report.
    #[func]
    fn platform() -> GString {
        std::env::consts::OS.into()
    }
}

pub(crate) fn enabled() -> bool {
    ENABLED.load(Ordering::SeqCst)
}
