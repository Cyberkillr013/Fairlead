//! Fairlead's core: the connection tree, its rules and its file.
//!
//! Passwords never pass through this crate. An item only records *whether* a
//! password is saved; the secret itself lives in the macOS Keychain.

mod backup;
mod model;
mod quick;
mod store;
mod validate;

pub use backup::*;
pub use model::*;
pub use quick::*;
pub use store::*;

uniffi::setup_scaffolding!();
