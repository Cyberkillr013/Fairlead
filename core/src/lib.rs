//! Fairlead's core: the connection tree, its rules and its file.
//!
//! Nothing in this crate writes a password to disk. An item only records
//! *whether* one is saved; the secret itself lives in the macOS Keychain. The one
//! place that handles passwords is the mRemoteNG import, which decrypts them in
//! memory, hands them to the app for the Keychain, and wipes its copies.

mod backup;
mod certs;
mod hostkeys;
mod import;
mod model;
mod mrcrypt;
mod quick;
mod sshopts;
mod store;
mod telnet;
mod validate;
mod vnc;
mod web;
mod wire;

pub use backup::*;
pub use certs::*;
pub use hostkeys::*;
pub use import::*;
pub use model::*;
pub use quick::*;
pub use sshopts::*;
pub use store::*;
pub use telnet::*;
pub use vnc::*;
pub use web::*;
pub use wire::Endpoint;

uniffi::setup_scaffolding!();
