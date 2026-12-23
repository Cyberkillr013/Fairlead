//! Import of mRemoteNG's confCons.xml. The file is untrusted: it is size-limited,
//! may not define entities, and everything taken from it passes the same checks
//! as something typed by hand. Settings that weaken security are not taken over.

use std::collections::{BTreeSet, HashMap};
use std::fs::File;
use std::io::Read;
use std::sync::atomic::{AtomicUsize, Ordering};

use roxmltree::{Document, Node, ParsingOptions};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::model::{Field, Item, ItemKind, MinTls, PASSWORD_ASK, PASSWORD_SAVED, resolve_from};
use crate::mrcrypt::{Engine_, MAX_ITERATIONS, Mode, Scheme, decrypt};
use crate::store::{CoreError, Store};
use crate::validate::{MAX_ITEMS, host_ok, username_ok};

/// What mRemoteNG uses when the user never set a master password.
const DEFAULT_PASSWORD: &str = "mR3m";
const MAX_FILE: u64 = 64 * 1024 * 1024;
const MAX_DEPTH: usize = 30;

#[derive(Debug, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum ImportError {
    #[error("That master password doesn't unlock this file.")]
    WrongPassword,
    #[error("This isn't an mRemoteNG connection file.")]
    NotMRemoteNG,
    #[error("{message}")]
    Unsupported { message: String },
    #[error("The file is damaged: {message}")]
    Damaged { message: String },
    #[error("The file couldn't be opened: {message}")]
    Io { message: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RowPassword {
    Own,
    Inherited,
    None,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ImportRow {
    pub name: String,
    pub folder: String,
    pub protocol: String,
    pub password: RowPassword,
    pub skipped: bool,
    /// What is different from the file, or why it is skipped.
    pub notes: Vec<String>,
}

#[derive(Clone, Copy)]
struct Header {
    scheme: Scheme,
    version: (u32, u32),
    full: bool,
}

/// An opened file that hasn't been unlocked yet.
#[derive(uniffi::Object)]
pub struct ImportFile {
    text: String,
    /// `None` for old files that are encrypted from the first byte.
    header: Option<Header>,
    protected: String,
}

/// An unlocked file, ready to look at and import.
#[derive(uniffi::Object)]
pub struct ImportPlan {
    pub(crate) items: Vec<Item>,
    secrets: Vec<(String, Zeroizing<String>)>,
    rows: Vec<ImportRow>,
    left_out: Vec<String>,
}

fn damaged(message: impl Into<String>) -> ImportError {
    ImportError::Damaged { message: message.into() }
}

fn parse(text: &str) -> Result<Document<'_>, ImportError> {
    let options = ParsingOptions { allow_dtd: false, nodes_limit: 2_000_000, ..ParsingOptions::default() };
    Document::parse_with_options(text, options).map_err(|e| match e {
        roxmltree::Error::DtdDetected => {
            ImportError::Unsupported { message: "Files that define their own XML entities aren't accepted.".into() }
        }
        e => damaged(format!("there is a problem at line {}", e.pos().row)),
    })
}

fn flag(node: Node, name: &str) -> bool {
    node.attribute(name).is_some_and(|v| v.trim().eq_ignore_ascii_case("true"))
}

fn header(root: Node) -> Result<Header, ImportError> {
    if root.tag_name().name() != "Connections" {
        return Err(ImportError::NotMRemoteNG);
    }
    let unsupported = |message: &str| ImportError::Unsupported { message: message.into() };
    let version = root.attribute("ConfVersion").ok_or(ImportError::NotMRemoteNG)?.replace(',', ".");
    let (major, minor) = version.split_once('.').unwrap_or((&version, "0"));
    let version: (u32, u32) = major.parse().ok().zip(minor.parse().ok()).ok_or(ImportError::NotMRemoteNG)?;
    if version > (2, 9) {
        return Err(unsupported("This file was made by a newer mRemoteNG than Fairlead knows."));
    }
    if version < (1, 3) {
        return Err(unsupported("This file is from a very old mRemote. Open and save it in mRemoteNG first."));
    }
    if root.attribute("KeyProtection").is_some_and(|k| k == "Dpapi") {
        return Err(unsupported(
            "This file is locked to a Windows account, so only that account can read it. In mRemoteNG, turn off DPAPI protection under Options, Security, save, and import again.",
        ));
    }
    if version < (2, 6) {
        return Ok(Header { scheme: Scheme::Legacy, version, full: false });
    }
    let attribute = |name| root.attribute(name).unwrap_or_default().to_ascii_lowercase();
    let engine = match attribute("EncryptionEngine").as_str() {
        "aes" | "" => Engine_::Aes,
        "twofish" => Engine_::Twofish,
        "serpent" => Engine_::Serpent,
        _ => return Err(unsupported("This file uses an unknown kind of encryption.")),
    };
    let mode = match attribute("BlockCipherMode").as_str() {
        "gcm" | "" => Mode::Gcm,
        "ccm" => Mode::Ccm,
        "eax" => Mode::Eax,
        _ => return Err(unsupported("This file uses an unknown kind of encryption.")),
    };
    let iterations = attribute("KdfIterations").parse().unwrap_or(0);
    if !(1..=MAX_ITERATIONS).contains(&iterations) {
        return Err(damaged("its encryption settings make no sense"));
    }
    Ok(Header { scheme: Scheme::Aead { engine, mode, iterations }, version, full: flag(root, "FullFileEncryption") })
}

#[uniffi::export]
impl ImportFile {
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Self, ImportError> {
        let io = |e: std::io::Error| ImportError::Io { message: e.to_string() };
        let file = File::open(path).map_err(io)?;
        if !file.metadata().map_err(io)?.is_file() {
            return Err(ImportError::NotMRemoteNG);
        }
        let mut bytes = Vec::new();
        file.take(MAX_FILE + 1).read_to_end(&mut bytes).map_err(io)?;
        if bytes.len() as u64 > MAX_FILE {
            return Err(ImportError::Unsupported { message: "The file is too large.".into() });
        }
        let text = String::from_utf8(bytes).map_err(|_| ImportError::NotMRemoteNG)?;
        let text = text.trim_start_matches('\u{feff}').trim().to_owned();
        if !text.starts_with('<') {
            let looks_encrypted = text.len() >= 64 && text.bytes().all(|b| b.is_ascii_alphanumeric() || b"+/=\r\n".contains(&b));
            return if looks_encrypted {
                Ok(Self { text, header: None, protected: String::new() })
            } else {
                Err(ImportError::NotMRemoteNG)
            };
        }
        let (header, protected) = {
            let document = parse(&text)?;
            let root = document.root_element();
            (header(root)?, root.attribute("Protected").unwrap_or_default().to_owned())
        };
        Ok(Self { text, header: Some(header), protected })
    }

    /// Whether the user has to type a master password.
    pub fn needs_password(&self) -> bool {
        !self.opens_with(DEFAULT_PASSWORD)
    }

    /// Decrypts the file. An empty password means mRemoteNG's built-in one.
    /// This can take a few seconds for a large file.
    pub fn unlock(&self, password: String) -> Result<ImportPlan, ImportError> {
        let password = Zeroizing::new(password);
        let password = if password.is_empty() { DEFAULT_PASSWORD } else { password.as_str() };
        let Some(header) = self.header else {
            let xml =
                decrypt(Scheme::Legacy, &self.text, password).filter(|x| x.contains("<Connections")).ok_or(ImportError::WrongPassword)?;
            let document = parse(xml.trim_start_matches('\u{feff}').trim())?;
            let root = document.root_element();
            return Plan::new(self::header(root)?, password).run(root);
        };
        if !self.opens_with(password) {
            return Err(ImportError::WrongPassword);
        }
        let document = parse(&self.text)?;
        let root = document.root_element();
        if !header.full {
            return Plan::new(header, password).run(root);
        }
        let inner = decrypt(header.scheme, root.text().unwrap_or_default(), password)
            .ok_or_else(|| damaged("its contents don't match its password"))?;
        let namespaces: String = root
            .namespaces()
            .filter_map(|n| Some(format!(" xmlns:{}=\"{}\"", n.name().filter(|n| *n != "xml")?, n.uri().replace(['"', '<', '&'], ""))))
            .collect();
        let wrapped = Zeroizing::new(format!("<Connections{namespaces}>{}</Connections>", inner.as_str()));
        let document = parse(&wrapped)?;
        Plan::new(header, password).run(document.root_element())
    }
}

impl ImportFile {
    fn opens_with(&self, password: &str) -> bool {
        match self.header {
            None => decrypt(Scheme::Legacy, &self.text, password).is_some_and(|x| x.contains("<Connections")),
            // The old scheme can "succeed" with a wrong password, so check the words too.
            Some(h) => {
                decrypt(h.scheme, &self.protected, password).is_some_and(|w| matches!(w.as_str(), "ThisIsProtected" | "ThisIsNotProtected"))
            }
        }
    }
}

struct Plan<'p> {
    header: Header,
    password: &'p str,
    items: Vec<Item>,
    rows: Vec<ImportRow>,
    /// Item index, row index and encrypted password.
    sealed: Vec<(usize, Option<usize>, String)>,
    left_out: BTreeSet<&'static str>,
}

/// What the children of a folder see.
#[derive(Clone)]
struct Around<'a, 'i> {
    parent: Option<String>,
    path: String,
    /// The folders above, nearest last, for values Fairlead doesn't inherit itself.
    nodes: Vec<Node<'a, 'i>>,
}

impl<'p> Plan<'p> {
    fn new(header: Header, password: &'p str) -> Self {
        Self { header, password, items: Vec::new(), rows: Vec::new(), sealed: Vec::new(), left_out: BTreeSet::new() }
    }

    fn run<'a, 'i>(mut self, root: Node<'a, 'i>) -> Result<ImportPlan, ImportError> {
        // A stack rather than recursion, so deep nesting can't crash the app.
        let mut todo: Vec<(Node<'a, 'i>, Around<'a, 'i>)> = Vec::new();
        let top = Around { parent: None, path: String::new(), nodes: Vec::new() };
        let nodes = |n: Node<'a, 'i>| n.children().filter(|c| c.is_element() && c.tag_name().name() == "Node").collect::<Vec<_>>();
        todo.extend(nodes(root).into_iter().rev().map(|n| (n, top.clone())));
        while let Some((node, around)) = todo.pop() {
            if self.items.len() + self.rows.len() > MAX_ITEMS {
                return Err(ImportError::Unsupported { message: "The file has too many connections.".into() });
            }
            if around.nodes.len() > MAX_DEPTH {
                return Err(ImportError::Unsupported { message: "The folders in this file are nested too deeply.".into() });
            }
            self.note_left_out(node);
            if node.attribute("Type").is_some_and(|t| t.eq_ignore_ascii_case("Container")) {
                let index = self.add(node, &around, ItemKind::Folder, String::new(), 3389, None);
                let item = &self.items[index];
                let path = if around.path.is_empty() { item.name.clone() } else { format!("{} › {}", around.path, item.name) };
                let mut above = around.nodes.clone();
                above.push(node);
                let inside = Around { parent: Some(item.id.clone()), path, nodes: above };
                todo.extend(nodes(node).into_iter().rev().map(|n| (n, inside.clone())));
            } else {
                self.connection(node, &around);
            }
        }
        self.finish()
    }

    /// The value mRemoteNG would use, following its inheritance. Top-level items can't inherit there.
    fn effective<'a, 'i>(&self, node: Node<'a, 'i>, around: &Around<'a, 'i>, name: &str) -> Option<&'a str> {
        let inherit = format!("Inherit{name}");
        let mut at = node;
        for above in around.nodes.iter().rev() {
            if !flag(at, &inherit) {
                break;
            }
            at = *above;
        }
        at.attribute(name)
    }

    fn connection<'a, 'i>(&mut self, node: Node<'a, 'i>, around: &Around<'a, 'i>) {
        let protocol = self.effective(node, around, "Protocol").unwrap_or("RDP").trim().to_ascii_uppercase();
        let mut row = ImportRow {
            name: name(node),
            folder: around.path.clone(),
            protocol: protocol.chars().filter(|c| c.is_ascii_alphanumeric()).take(16).collect(),
            password: RowPassword::None,
            skipped: false,
            notes: Vec::new(),
        };
        let kind = match protocol.as_str() {
            "RDP" => ItemKind::Rdp,
            "SSH1" | "SSH2" => ItemKind::Ssh,
            _ => {
                row.skipped = true;
                row.notes.push(format!("{} isn't supported yet", row.protocol));
                self.rows.push(row);
                return;
            }
        };
        row.protocol = if kind == ItemKind::Rdp { "RDP".into() } else { "SSH".into() };
        if protocol == "SSH1" {
            row.notes.push("Uses SSH 2, because SSH 1 is broken".into());
        }
        let host = node.attribute("Hostname").unwrap_or_default().trim();
        let host = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(host);
        if !host_ok(host) {
            row.skipped = true;
            row.notes.push(if host.is_empty() { "It has no host name" } else { "Its host name isn't valid" }.into());
            self.rows.push(row);
            return;
        }
        let default_port = if kind == ItemKind::Rdp { 3389 } else { 22 };
        let port = self.effective(node, around, "Port").and_then(|p| p.trim().parse().ok()).filter(|p| *p > 0).unwrap_or_else(|| {
            row.notes.push(format!("Its port wasn't valid, now {default_port}"));
            default_port
        });
        if kind == ItemKind::Rdp {
            if self.effective(node, around, "RDPAuthenticationLevel").is_some_and(|v| v.eq_ignore_ascii_case("NoAuth") || v.trim() == "0") {
                row.notes.push("Certificate check was off, now on".into());
            }
            if self.effective(node, around, "UseCredSsp").is_some_and(|v| v.trim().eq_ignore_ascii_case("false")) {
                row.notes.push("NLA was off, now required".into());
            }
        }
        self.rows.push(row);
        let at = self.rows.len() - 1;
        self.add(node, around, kind, host.to_owned(), port, Some(at));
    }

    fn add<'a, 'i>(
        &mut self,
        node: Node<'a, 'i>,
        around: &Around<'a, 'i>,
        kind: ItemKind,
        host: String,
        port: u16,
        row: Option<usize>,
    ) -> usize {
        let inherits = |field: &str| !around.nodes.is_empty() && flag(node, &format!("Inherit{field}"));
        let above = |field| resolve_from(&self.items, around.parent.as_deref(), field);
        let mut own = HashMap::new();
        let mut notes = Vec::new();

        for (field, key) in [(Field::Username, "Username"), (Field::Domain, "Domain")] {
            if inherits(key) || (kind == ItemKind::Ssh && field == Field::Domain) {
                continue;
            }
            let value = node.attribute(key).unwrap_or_default().trim();
            if !username_ok(value) {
                notes.push(format!("Its {} wasn't valid and is left out", key.to_lowercase()));
            } else if !value.is_empty() || !above(field).is_empty() {
                own.insert(field, value.to_owned());
            }
        }
        if kind != ItemKind::Ssh {
            // Before 2.7 the clipboard was always shared.
            let clipboard = if self.header.version < (2, 7) || flag(node, "RedirectClipboard") { "on" } else { "off" };
            if !inherits("RedirectClipboard") && above(Field::Clipboard) != clipboard {
                own.insert(Field::Clipboard, clipboard.into());
            }
            let resolution = node.attribute("Resolution").and_then(|r| r.strip_prefix("Res")).filter(|r| {
                r.split_once('x').is_some_and(|(w, h)| {
                    [w, h].iter().all(|n| n.parse().is_ok_and(|n: u32| (200..=8192).contains(&n)) && !n.starts_with('+'))
                })
            });
            let resolution = resolution.unwrap_or("fit");
            if !inherits("Resolution") && above(Field::Resolution) != resolution {
                own.insert(Field::Resolution, resolution.into());
            }
        }
        let mut state = RowPassword::Inherited;
        let sealed = node.attribute("Password").unwrap_or_default();
        if !inherits("Password") {
            let above = above(Field::Password);
            state = if sealed.is_empty() { RowPassword::None } else { RowPassword::Own };
            if !sealed.is_empty() {
                self.sealed.push((self.items.len(), row, sealed.to_owned()));
            } else if above == PASSWORD_SAVED || self.has_sealed_above(around) {
                own.insert(Field::Password, PASSWORD_ASK.into());
            }
        } else if !self.has_sealed_above(around) {
            state = RowPassword::None;
        }
        if let Some(row) = row {
            self.rows[row].password = state;
            self.rows[row].notes.extend(notes);
        }
        self.items.push(Item {
            // Never the id from the file: it could point at an existing item's password.
            id: Uuid::new_v4().to_string(),
            parent: around.parent.clone(),
            kind,
            name: name(node),
            host,
            port,
            own,
            favorite: kind != ItemKind::Folder && flag(node, "Favorite"),
            nla_required: true,
            min_tls: MinTls::Tls12,
        });
        self.items.len() - 1
    }

    /// Whether the nearest folder that decides has a password.
    fn has_sealed_above(&self, around: &Around) -> bool {
        let mut depth = around.nodes.len();
        while depth > 0 {
            let folder = around.nodes[depth - 1];
            if depth == 1 || !flag(folder, "InheritPassword") {
                return !folder.attribute("Password").unwrap_or_default().is_empty();
            }
            depth -= 1;
        }
        false
    }

    /// Settings Fairlead doesn't have yet. Commands are listed so nobody expects them to run.
    fn note_left_out(&mut self, node: Node) {
        for (key, what) in [
            ("Descr", "notes"),
            ("SSHOptions", "SSH options"),
            ("OpeningCommand", "opening commands"),
            ("PreExtApp", "external tools"),
            ("PostExtApp", "external tools"),
            ("ExtApp", "external tools"),
            ("SSHTunnelConnectionName", "SSH tunnels"),
            ("RDGatewayHostname", "RD Gateway settings"),
            ("LoadBalanceInfo", "load balancing"),
            ("MacAddress", "Wake-on-LAN addresses"),
            ("EnvironmentTags", "tags"),
        ] {
            if node.attribute(key).is_some_and(|v| !v.trim().is_empty()) {
                self.left_out.insert(what);
            }
        }
    }

    fn finish(mut self) -> Result<ImportPlan, ImportError> {
        let secrets = decrypt_all(self.header.scheme, self.password, &self.sealed);
        let mut opened = Vec::new();
        for ((item, row, _), secret) in self.sealed.iter().zip(secrets) {
            match secret {
                Some(s) if !s.is_empty() => opened.push((self.items[*item].id.clone(), s)),
                _ => {
                    if let Some(row) = row {
                        self.rows[*row].password = RowPassword::None;
                        self.rows[*row].notes.push("Its password couldn't be read".into());
                    }
                }
            }
            // Until the Keychain has it. See `Store::passwords_saved`.
            self.items[*item].own.insert(Field::Password, PASSWORD_ASK.into());
        }
        crate::validate::tree(&self.items).map_err(|e| damaged(e.to_string()))?;
        Ok(ImportPlan {
            items: self.items,
            secrets: opened,
            rows: self.rows,
            left_out: self.left_out.into_iter().map(Into::into).collect(),
        })
    }
}

fn name(node: Node) -> String {
    let clean: String = node.attribute("Name").unwrap_or_default().chars().filter(|c| !c.is_control()).take(200).collect();
    match clean.trim() {
        "" => "Unnamed".into(),
        n => n.into(),
    }
}

/// Each password has its own salt, so each needs a slow key derivation. Use every core.
fn decrypt_all(scheme: Scheme, password: &str, sealed: &[(usize, Option<usize>, String)]) -> Vec<Option<Zeroizing<String>>> {
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get()).min(sealed.len().max(1));
    let next = AtomicUsize::new(0);
    let mut out: Vec<Option<Zeroizing<String>>> = (0..sealed.len()).map(|_| None).collect();
    std::thread::scope(|scope| {
        let workers: Vec<_> = (0..threads)
            .map(|_| {
                scope.spawn(|| {
                    let mut done = Vec::new();
                    loop {
                        let i = next.fetch_add(1, Ordering::Relaxed);
                        let Some((.., text)) = sealed.get(i) else { return done };
                        done.push((i, decrypt(scheme, text, password)));
                    }
                })
            })
            .collect();
        for (i, secret) in workers.into_iter().flat_map(|w| w.join().unwrap_or_default()) {
            out[i] = secret;
        }
    });
    out
}

#[uniffi::export]
impl ImportPlan {
    pub fn rows(&self) -> Vec<ImportRow> {
        self.rows.clone()
    }

    pub fn folder_count(&self) -> u32 {
        self.items.iter().filter(|i| i.kind == ItemKind::Folder).count() as u32
    }

    pub fn connection_count(&self) -> u32 {
        self.items.len() as u32 - self.folder_count()
    }

    pub fn password_count(&self) -> u32 {
        self.secrets.len() as u32
    }

    /// Kinds of settings in the file that Fairlead doesn't import yet.
    pub fn left_out(&self) -> Vec<String> {
        self.left_out.clone()
    }

    /// Ids of the items that have a password to put in the Keychain.
    pub fn password_ids(&self) -> Vec<String> {
        self.secrets.iter().map(|(id, _)| id.clone()).collect()
    }

    /// One password, to go straight into the Keychain.
    pub fn password(&self, id: String) -> Option<String> {
        self.secrets.iter().find(|(i, _)| *i == id).map(|(_, s)| s.to_string())
    }
}

#[uniffi::export]
impl Store {
    /// Adds everything in the plan at once, after a backup. Items ask for their
    /// password until [`Store::passwords_saved`] says the Keychain has it.
    pub fn import(&self, plan: &ImportPlan) -> Result<(), CoreError> {
        self.commit(true, |state| {
            state.items.extend(plan.items.iter().cloned());
            Ok(())
        })
    }

    /// Call once the Keychain holds these passwords.
    pub fn passwords_saved(&self, ids: Vec<String>) -> Result<(), CoreError> {
        let ids: BTreeSet<String> = ids.into_iter().collect();
        self.commit(false, |state| {
            for item in state.items.iter_mut().filter(|i| ids.contains(&i.id)) {
                item.own.insert(Field::Password, PASSWORD_SAVED.into());
            }
            Ok(())
        })
    }
}

#[cfg(test)]
#[path = "import_tests.rs"]
mod tests;
