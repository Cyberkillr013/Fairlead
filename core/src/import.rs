//! Import of mRemoteNG's confCons.xml. The file is untrusted: it is size-limited,
//! may not define entities, and everything taken from it passes the same checks
//! as something typed by hand. Settings that weaken security are not taken over.

use std::collections::{BTreeSet, HashMap};
use std::fs::File;
use std::io::Read;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use roxmltree::{Document, Node, ParsingOptions};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::model::{
    Field, Icon, Item, ItemKind, MinTls, PASSWORD_ASK, PASSWORD_SAVED, TUNNEL_MISSING, Tree, all_fields, kind_info, password_key,
};
use crate::mrcrypt::{Engine_, MAX_ITERATIONS, Mode, Scheme, decrypt};
use crate::sshopts::from_putty;
use crate::store::{CoreError, Store};
use crate::validate::{MAX_ITEMS, MAX_NOTES, hides_text, host_ok, mac_address, tunnel_loops, tunnels, value_ok};
use crate::web::parse_web_address;

/// What mRemoteNG uses when the user never set a master password.
const DEFAULT_PASSWORD: &str = "mR3m";
const MAX_FILE: u64 = 64 * 1024 * 1024;
const MAX_DEPTH: usize = 30;
/// mRemoteNG writes about 200 attributes.
const MAX_ATTRIBUTES: usize = 400;
/// Longer than any value that is accepted, so cutting here only saves time.
const MAX_VALUE: usize = 4_500;
const MAX_NAME: usize = 200;
const MAX_PATH: usize = 400;
/// All notes together. Every connection can inherit the notes of its folder.
const MAX_ALL_NOTES: usize = 16 * 1024 * 1024;
/// Key derivation rounds for all passwords together: a minute or two.
const MAX_WORK: u64 = 1_000_000_000;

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
    #[error("The import was cancelled.")]
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RowPassword {
    Own,
    Inherited,
    /// The connection asks for it, even if the app has a default sign-in.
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
    cancelled: AtomicBool,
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
                Ok(Self { text, header: None, protected: String::new(), cancelled: AtomicBool::new(false) })
            } else {
                Err(ImportError::NotMRemoteNG)
            };
        }
        let (header, protected) = {
            let document = parse(&text)?;
            let root = document.root_element();
            (header(root)?, root.attribute("Protected").unwrap_or_default().to_owned())
        };
        Ok(Self { text, header: Some(header), protected, cancelled: AtomicBool::new(false) })
    }

    /// Whether the user has to type a master password.
    pub fn needs_password(&self) -> bool {
        !self.opens_with(DEFAULT_PASSWORD)
    }

    /// Makes a running [`ImportFile::unlock`] stop, and any later one. To try again,
    /// open the file again.
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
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
            return Plan::new(self::header(root)?, password, &self.cancelled).run(root);
        };
        check(&self.cancelled)?;
        if !self.opens_with(password) {
            return Err(ImportError::WrongPassword);
        }
        check(&self.cancelled)?;
        let document = parse(&self.text)?;
        let root = document.root_element();
        if !header.full {
            return Plan::new(header, password, &self.cancelled).run(root);
        }
        let inner = decrypt(header.scheme, root.text().unwrap_or_default(), password)
            .ok_or_else(|| damaged("its contents don't match its password"))?;
        let namespaces: String = root
            .namespaces()
            .filter_map(|n| Some(format!(" xmlns:{}=\"{}\"", n.name().filter(|n| *n != "xml")?, n.uri().replace(['"', '<', '&'], ""))))
            .collect();
        let wrapped = Zeroizing::new(format!("<Connections{namespaces}>{}</Connections>", inner.as_str()));
        let document = parse(&wrapped)?;
        Plan::new(header, password, &self.cancelled).run(document.root_element())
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

fn check(cancelled: &AtomicBool) -> Result<(), ImportError> {
    if cancelled.load(Ordering::Relaxed) { Err(ImportError::Cancelled) } else { Ok(()) }
}

struct Sealed {
    item: usize,
    field: Field,
    text: String,
}

struct Plan<'p> {
    header: Header,
    password: &'p str,
    cancelled: &'p AtomicBool,
    items: Vec<Item>,
    /// The size of all notes so far.
    notes_size: usize,
    rows: Vec<ImportRow>,
    sealed: Vec<Sealed>,
    /// Item index, the name of the connection to go through, and whether the item
    /// says so itself rather than its folder.
    tunnels: Vec<(usize, String, bool)>,
    /// The row of each connection, by item index.
    row_of: HashMap<usize, usize>,
    left_out: BTreeSet<&'static str>,
}

/// What the children of a folder see. Shared by all of them, because it can be large.
struct Around<'a, 'i> {
    parent: Option<String>,
    path: String,
    /// The folders above, nearest last, for values Fairlead doesn't inherit itself.
    nodes: Vec<Node<'a, 'i>>,
    /// The values children inherit from here.
    values: HashMap<Field, String>,
    /// The name of the connection they go through.
    tunnel: String,
}

impl Around<'_, '_> {
    fn value(&self, field: Field) -> &str {
        self.values.get(&field).map_or(field.app_default(), String::as_str)
    }
}

impl<'p> Plan<'p> {
    fn new(header: Header, password: &'p str, cancelled: &'p AtomicBool) -> Self {
        Self {
            header,
            password,
            cancelled,
            items: Vec::new(),
            notes_size: 0,
            rows: Vec::new(),
            sealed: Vec::new(),
            tunnels: Vec::new(),
            row_of: HashMap::new(),
            left_out: BTreeSet::new(),
        }
    }

    fn run<'a, 'i>(mut self, root: Node<'a, 'i>) -> Result<ImportPlan, ImportError> {
        // A stack rather than recursion, so deep nesting can't crash the app.
        let mut todo: Vec<(Node<'a, 'i>, Rc<Around<'a, 'i>>)> = Vec::new();
        let top = Around { parent: None, path: String::new(), nodes: Vec::new(), values: HashMap::new(), tunnel: String::new() };
        let mut found = 0;
        let mut queue = |todo: &mut Vec<_>, folder: Node<'a, 'i>, around: Around<'a, 'i>| {
            let nodes = |n: Node<'a, 'i>| n.children().filter(|c| c.is_element() && c.tag_name().name() == "Node");
            found += nodes(folder).count();
            if found > MAX_ITEMS {
                return Err(ImportError::Unsupported { message: "The file has too many connections.".into() });
            }
            let (around, first) = (Rc::new(around), todo.len());
            todo.extend(nodes(folder).map(|n| (n, around.clone())));
            todo[first..].reverse();
            Ok(())
        };
        queue(&mut todo, root, top)?;
        while let Some((node, around)) = todo.pop() {
            check(self.cancelled)?;
            if around.nodes.len() > MAX_DEPTH {
                return Err(ImportError::Unsupported { message: "The folders in this file are nested too deeply.".into() });
            }
            if node.attributes().len() > MAX_ATTRIBUTES {
                return Err(damaged("a connection has too many settings"));
            }
            if node.attribute("Type").is_some_and(|t| t.eq_ignore_ascii_case("Container")) {
                self.note_left_out(node, None);
                let index = self.add(node, &around, ItemKind::Folder, String::new(), 3389, None);
                let item = &self.items[index];
                let mut values = around.values.clone();
                values.extend(item.own.clone());
                let path = if around.path.is_empty() { item.name.clone() } else { format!("{} › {}", around.path, item.name) };
                let tunnel = self.tunnel_name(node, &around);
                let mut above = around.nodes.clone();
                above.push(node);
                queue(&mut todo, node, Around { parent: Some(item.id.clone()), path: shorten(path), nodes: above, values, tunnel })?;
            } else {
                self.connection(node, &around);
            }
            if self.notes_size > MAX_ALL_NOTES {
                return Err(ImportError::Unsupported { message: "The notes in this file are too large to import.".into() });
            }
        }
        self.finish()
    }

    /// The value mRemoteNG would use, following its inheritance. Top-level items can't inherit there.
    fn effective<'a, 'i>(&self, node: Node<'a, 'i>, around: &Around<'a, 'i>, name: &str) -> Option<&'a str> {
        let inherit = match name {
            "ConnectToConsole" => "InheritUseConsoleSession".into(),
            "Descr" => "InheritDescription".into(),
            _ => format!("Inherit{name}"),
        };
        let mut at = node;
        for above in around.nodes.iter().rev() {
            if !flag(at, &inherit) {
                break;
            }
            at = *above;
        }
        let value = at.attribute(name)?;
        // Four bytes are the most a character can take.
        let max = if name == "Descr" { MAX_NOTES * 4 + 4 } else { MAX_VALUE };
        let end = (0..=max.min(value.len())).rev().find(|i| value.is_char_boundary(*i))?;
        Some(&value[..end])
    }

    fn tunnel_name<'a, 'i>(&self, node: Node<'a, 'i>, around: &Around<'a, 'i>) -> String {
        let name = self.effective(node, around, "SSHTunnelConnectionName").unwrap_or_default();
        name.trim().chars().take(MAX_NAME).collect()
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
        self.note_left_out(node, Some(&protocol));
        let mut kind = match protocol.as_str() {
            "RDP" => ItemKind::Rdp,
            "SSH1" | "SSH2" => ItemKind::Ssh,
            "TELNET" => ItemKind::Telnet,
            "VNC" => ItemKind::Vnc,
            "ARD" => ItemKind::Ard,
            "HTTPS" => ItemKind::Https,
            "HTTP" => ItemKind::Http,
            _ => {
                row.skipped = true;
                row.notes.push(format!("{} isn't supported yet", row.protocol));
                self.rows.push(row);
                return;
            }
        };
        // mRemoteNG takes a whole web address as the host name.
        let typed = node.attribute("Hostname").unwrap_or_default().trim();
        let web = if matches!(kind, ItemKind::Https | ItemKind::Http) { parse_web_address(typed) } else { None };
        let named = kind;
        kind = web.as_ref().and_then(|w| w.kind).unwrap_or(kind);
        row.protocol = kind_info(kind).title;
        if protocol == "SSH1" {
            row.notes.push("Uses SSH 2, because SSH 1 is broken".into());
        }
        let host = web.as_ref().map_or(typed, |w| w.host.as_str());
        let host = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(host);
        if !host_ok(host) {
            row.skipped = true;
            row.notes.push(if host.is_empty() { "It has no host name" } else { "Its host name isn't valid" }.into());
            self.rows.push(row);
            return;
        }
        if !kind_info(kind).encrypted {
            row.notes.push("Not encrypted".into());
        }
        let default_port = kind_info(kind).default_port;
        let port = self.effective(node, around, "Port").and_then(|p| p.trim().parse().ok()).filter(|p| *p > 0).unwrap_or_else(|| {
            row.notes.push(format!("Its port wasn't valid, now {default_port}"));
            default_port
        });
        // The port of "http" next to an address with "https" is only the unchanged default.
        let port = if kind != named && port == kind_info(named).default_port { default_port } else { port };
        let port = web.as_ref().and_then(|w| w.port).unwrap_or(port);
        if kind == ItemKind::Rdp {
            if self.effective(node, around, "RDPAuthenticationLevel").is_some_and(|v| v.eq_ignore_ascii_case("NoAuth") || v.trim() == "0") {
                row.notes.push("Certificate check was off, now on".into());
            }
            if self.effective(node, around, "UseCredSsp").is_some_and(|v| v.trim().eq_ignore_ascii_case("false")) {
                row.notes.push("NLA was off, now required".into());
            }
        }
        if kind == ItemKind::Vnc
            && self.effective(node, around, "VNCProxyType").is_some_and(|v| !matches!(v.trim(), "" | "ProxyNone" | "0"))
        {
            row.notes.push("Its proxy isn't supported, so it connects directly".into());
        }
        self.rows.push(row);
        let at = self.rows.len() - 1;
        let index = self.add(node, around, kind, host.to_owned(), port, Some(at));
        if let Some(path) = web.map(|w| w.path).filter(|p| !p.is_empty()) {
            self.items[index].own.insert(Field::WebPath, path);
        }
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
        let mut own = HashMap::new();
        let mut notes = Vec::new();

        for field in all_fields(kind) {
            if let Some(key) = sign_in_key(field) {
                let mut value = node.attribute(key).unwrap_or_default().trim();
                if inherits(key) {
                    continue;
                }
                if !value_ok(field, value) {
                    notes.push(format!("Its {} wasn't valid and is left out", lower_title(field)));
                    value = "";
                }
                if !value.is_empty() || !around.value(field).is_empty() {
                    own.insert(field, value.to_owned());
                }
                continue;
            }
            let Some(mut value) = self.setting(field, &|name| self.effective(node, around, name), &mut notes) else { continue };
            // Shown for a review, so it has to look like what it is.
            let disguised = field.can_run_code() && field != Field::SshOptions && value.chars().any(hides_text);
            if disguised || !value_ok(field, &value) {
                notes.push(format!("Its {} wasn't valid and is left out", lower_title(field)));
                value = field.app_default().into();
            }
            if value != around.value(field) {
                own.insert(field, value);
            }
        }

        let index = self.items.len();
        for (field, key) in PASSWORD_KEYS {
            if !matches!(kind, ItemKind::Rdp | ItemKind::Folder) && field == Field::GatewayPassword {
                continue;
            }
            let sealed = node.attribute(key).unwrap_or_default();
            let mut state = RowPassword::Inherited;
            if !inherits(key) {
                state = if sealed.is_empty() { RowPassword::None } else { RowPassword::Own };
                if !sealed.is_empty() {
                    self.sealed.push(Sealed { item: index, field, text: sealed.to_owned() });
                } else if has_sealed_above(around, key) {
                    own.insert(field, PASSWORD_ASK.into());
                }
            } else if !has_sealed_above(around, key) {
                state = RowPassword::None;
            }
            if let Some(row) = row.filter(|_| field == Field::Password) {
                self.rows[row].password = state;
            }
        }

        let tunnel = self.tunnel_name(node, around);
        if !tunnel.is_empty() || !around.tunnel.is_empty() {
            let own = tunnel != around.tunnel;
            self.tunnels.push((index, tunnel, own));
        }

        let text = self.effective(node, around, "Descr").unwrap_or_default().replace("\r\n", "\n");
        let clean: String = text.trim().chars().filter(|c| !c.is_control() || matches!(c, '\n' | '\t')).collect();
        let user_notes: String = clean.chars().take(MAX_NOTES).collect();
        if user_notes.len() < clean.len() {
            notes.push("Its notes were too long and are shortened".into());
        }
        self.notes_size += user_notes.len();
        let mac = self.effective(node, around, "MacAddress").unwrap_or_default().trim();
        let mac_address = if kind == ItemKind::Folder { None } else { mac_address(mac) };
        if mac_address.is_none() && !mac.is_empty() && kind != ItemKind::Folder {
            notes.push("Its MAC address wasn't valid and is left out".into());
        }

        if let Some(row) = row {
            let value = |field| own.get(&field).map_or(around.value(field), String::as_str);
            let titles = |list: Vec<Field>| list.into_iter().map(lower_title).collect::<Vec<_>>().join(", ");
            if kind == ItemKind::Rdp {
                let shared: Vec<_> =
                    [Field::Microphone, Field::Printers, Field::SmartCards].into_iter().filter(|f| value(*f) == "on").collect();
                if !shared.is_empty() {
                    notes.push(format!("Shares with the server: {}", titles(shared)));
                }
                if value(Field::GatewayUsage) != "never" && !value(Field::GatewayHost).is_empty() {
                    notes.push(format!("Uses the gateway {}", value(Field::GatewayHost)));
                }
            }
            let waiting: Vec<_> = all_fields(kind).into_iter().filter(|f| f.can_run_code() && !value(*f).is_empty()).collect();
            if !waiting.is_empty() {
                notes.push(format!("Off until you review it: {}", titles(waiting)));
            }
            self.rows[row].notes.extend(notes);
            self.row_of.insert(index, row);
        }
        self.items.push(Item {
            // Never the id from the file: it could point at an existing item's password.
            id: Uuid::new_v4().to_string(),
            parent: around.parent.clone(),
            kind,
            name: name(node),
            host,
            port,
            needs_review: own.iter().any(|(f, v)| f.can_run_code() && !v.is_empty()),
            own,
            favorite: kind != ItemKind::Folder && flag(node, "Favorite"),
            nla_required: true,
            min_tls: MinTls::Tls12,
            notes: user_notes,
            icon: self.effective(node, around, "Icon").and_then(icon),
            mac_address: mac_address.unwrap_or_default(),
        });
        index
    }

    /// Fairlead's value for a setting, or `None` if it is handled elsewhere. What
    /// the file doesn't say gets Fairlead's default.
    fn setting<'v>(&self, field: Field, get: &dyn Fn(&str) -> Option<&'v str>, notes: &mut Vec<String>) -> Option<String> {
        let text = |name: &str| get(name).unwrap_or_default().trim();
        let is_on = |name: &str| text(name).eq_ignore_ascii_case("true");
        let on = |name: &str| Some(if is_on(name) { "on" } else { "off" });
        // For what Fairlead shows by default: only an explicit answer counts.
        let explicit = |name: &str, yes: &str| {
            let v = text(name);
            Some(if v.is_empty() || v.eq_ignore_ascii_case(yes) { "on" } else { "off" })
        };
        // mRemoteNG writes names, and reads numbers as well.
        let one_of = |name: &str, list: &[(&str, &'static str)]| {
            let v = text(name);
            list.iter().find(|(names, _)| names.split('|').any(|n| n.eq_ignore_ascii_case(v))).map(|(_, value)| *value)
        };
        let value = match field {
            // Before 2.7 the clipboard was always shared.
            Field::Clipboard if self.header.version < (2, 7) => Some("on"),
            Field::Clipboard => on("RedirectClipboard"),
            Field::Resolution => match text("Resolution") {
                "SmartSize" => Some("smart"),
                "Fullscreen" => Some("fullscreen"),
                other => other.strip_prefix("Res").filter(|r| value_ok(Field::Resolution, r)),
            },
            Field::TabColor => {
                let color = text("TabColor");
                let known = color_value(color);
                if known.is_none() && !color.is_empty() {
                    notes.push("Its tab color isn't known and is left out".into());
                }
                return Some(known.unwrap_or_default());
            }
            Field::Tags => {
                let tags: Vec<_> = text("EnvironmentTags").split([',', ';']).map(str::trim).filter(|t| !t.is_empty()).collect();
                return Some(tags.join(", "));
            }
            Field::UserField => Some(text("UserField")),
            Field::ColorDepth => one_of(
                "Colors",
                &[
                    ("Colors256|8", "8"),
                    ("Colors15Bit|15", "15"),
                    ("Colors16Bit|16", "16"),
                    ("Colors24Bit|24", "24"),
                    ("Colors32Bit|32", "32"),
                ],
            ),
            Field::Wallpaper => explicit("DisplayWallpaper", "true"),
            Field::Themes => explicit("DisplayThemes", "true"),
            Field::FontSmoothing => explicit("EnableFontSmoothing", "true"),
            Field::DesktopComposition => explicit("EnableDesktopComposition", "true"),
            Field::WindowDrag => explicit("DisableFullWindowDrag", "false"),
            Field::MenuAnimations => explicit("DisableMenuAnimations", "false"),
            Field::BitmapCache => explicit("CacheBitmaps", "true"),
            Field::NetworkType => one_of(
                "NetworkConnectionType",
                &[
                    ("Modem|1", "modem"),
                    ("BroadbandLow|2", "broadband_low"),
                    ("Satellite|3", "satellite"),
                    ("BroadbandHigh|4", "broadband_high"),
                    ("Wan|5", "wan"),
                    ("Lan|6", "lan"),
                    ("AutoDetect|7", "auto"),
                ],
            ),
            Field::Sound => one_of(
                "RedirectSound",
                &[("BringToThisComputer|0", "local"), ("LeaveAtRemoteComputer|1", "remote"), ("DoNotPlay|2", "off")],
            ),
            Field::SoundQuality => one_of("SoundQuality", &[("Dynamic|0", "dynamic"), ("Medium|1", "medium"), ("High|2", "high")]),
            Field::Microphone => on("RedirectAudioCapture"),
            Field::Printers => on("RedirectPrinters"),
            Field::SmartCards => on("RedirectSmartCards"),
            Field::KeyCombinations => on("RedirectKeys"),
            Field::Console => on("ConnectToConsole"),
            Field::CredentialProtection if is_on("UseRestrictedAdmin") => Some("restricted_admin"),
            Field::CredentialProtection if is_on("UseRCG") => Some("remote_guard"),
            Field::GatewayUsage => one_of("RDGatewayUsageMethod", &[("Never|0", "never"), ("Always|1", "always"), ("Detect|2", "detect")]),
            Field::GatewayHost => Some(text("RDGatewayHostname")),
            Field::GatewayLogin => match text("RDGatewayUseConnectionCredentials") {
                "" | "1" => None,
                v if v.eq_ignore_ascii_case("Yes") => None,
                _ => Some("separate"),
            },
            Field::LoadBalanceInfo => Some(text("LoadBalanceInfo")),
            Field::StartProgram => Some(text("StartProgram")),
            Field::StartFolder => Some(text("StartProgramWorkDir")),
            Field::IdleTimeout => Some(text("RDPMinutesToIdleTimeout")).filter(|v| !v.is_empty()),
            Field::ViewOnly => on("VNCViewOnly"),
            Field::ScreenSize => one_of("VNCSmartSizeMode", &[("SmartSNo|0", "actual"), ("SmartSFree|1|SmartSAspect|2", "fit")]),
            // Not encrypted, so only if the user turns it on.
            Field::ScreenClipboard => None,
            Field::SshOptions if text("SSHOptions").len() > 4000 => {
                notes.push("Its SSH options are too long and are left out".into());
                None
            }
            Field::SshOptions => {
                let (options, left_out) = from_putty(text("SSHOptions"));
                notes.extend(left_out);
                return Some(options);
            }
            Field::OpeningCommand => Some(text("OpeningCommand")),
            Field::ToolBefore => Some(text("PreExtApp")),
            Field::ToolAfter => Some(text("PostExtApp")),
            Field::ToolMain => Some(text("ExtApp")),
            // Folders are never shared by an import.
            Field::Drives | Field::CredentialProtection => None,
            Field::Username | Field::Domain | Field::GatewayUsername | Field::GatewayDomain => return None,
            Field::Password | Field::GatewayPassword | Field::Tunnel | Field::WebPath | Field::RemoteFolder => return None,
        };
        Some(value.unwrap_or(field.app_default()).into())
    }

    /// Replaces the names of tunnels with ids. One that can't work is marked as
    /// missing, so the connection isn't opened without it by accident.
    fn connect_tunnels(&mut self) {
        let mut by_name: HashMap<&str, (String, usize)> = HashMap::new();
        for i in self.items.iter().filter(|i| i.kind == ItemKind::Ssh) {
            // Like mRemoteNG, the first one with that name.
            by_name.entry(&i.name).or_insert_with(|| (i.id.clone(), 0)).1 += 1;
        }
        let mut found = Vec::new();
        for (item, name, own) in &self.tunnels {
            let (value, note) = match by_name.get(name.as_str()) {
                _ if name.is_empty() => (String::new(), None),
                Some((id, 1)) => (id.clone(), None),
                Some((id, _)) => (id.clone(), Some("Several connections have the name of its tunnel, so it uses the first")),
                None => (TUNNEL_MISSING.into(), Some("The SSH connection it tunnels through isn't in this file")),
            };
            found.push((*item, own.then_some(value), note));
        }
        for (item, value, note) in found {
            if let Some(value) = value {
                self.items[item].own.insert(Field::Tunnel, value);
            }
            if let (Some(row), Some(note)) = (self.row_of.get(&item), note) {
                self.rows[*row].notes.push(note.into());
            }
        }
        let mut routes = tunnels(&self.items);
        for (index, item) in self.items.iter_mut().enumerate().filter(|(_, i)| i.kind != ItemKind::Folder) {
            if tunnel_loops(&routes, &item.id) {
                routes.remove(&item.id);
                item.own.insert(Field::Tunnel, TUNNEL_MISSING.into());
                if let Some(row) = self.row_of.get(&index) {
                    self.rows[*row].notes.push("Its tunnel would lead back to itself and is left out".into());
                }
            }
        }
    }

    /// Settings Fairlead doesn't have. A folder counts, because it passes its settings on.
    fn note_left_out(&mut self, node: Node, protocol: Option<&str>) {
        // The values that mean "not used", for each attribute.
        const RDP: [(&str, &[&str], &str); 13] = [
            ("RedirectDiskDrives", &["None", "false", "0"], "shared drives"),
            ("RedirectPorts", &["false"], "shared serial ports"),
            ("RedirectWebAuthn", &["false"], "shared security keys"),
            ("AutomaticResize", &["true"], "turning off automatic resizing"),
            ("DisableCursorShadow", &["false"], "pointer effects"),
            ("DisableCursorBlinking", &["false"], "pointer effects"),
            ("RDPAlertIdleTimeout", &["false"], "idle warnings"),
            ("RDGatewayAccessToken", &[], "gateway access tokens"),
            ("RDGatewayExternalCredentialProvider", &["None", "0"], "external password managers"),
            ("RDGatewayUseConnectionCredentials", &["No", "Yes", "0", "1"], "other ways to sign in to a gateway"),
            ("UseVmId", &["false"], "Hyper-V consoles"),
            ("UseEnhancedMode", &["false"], "Hyper-V consoles"),
            ("UseRedirectionServerName", &["false"], "redirection server names"),
        ];
        const ALL: [(&str, &[&str], &str); 4] = [
            ("ExternalCredentialProvider", &["None", "0"], "external password managers"),
            ("ExternalAddressProvider", &["None", "0"], "cloud address lookup"),
            ("ConnectionFrameColor", &["None", "0"], "frame and tree colors"),
            ("Color", &[], "frame and tree colors"),
        ];
        const SSH: [(&str, &[&str], &str); 1] = [("PuttySession", &["Default Settings"], "PuTTY sessions")];
        const VNC: [(&str, &[&str], &str); 3] = [
            ("VNCProxyType", &["ProxyNone", "0"], "VNC proxies"),
            ("VNCAuthMode", &["AuthVNC", "0"], "Windows sign-in for VNC"),
            ("VNCColors", &["ColNormal", "0"], "fewer colors for VNC"),
        ];
        let (rdp, ssh): (&[_], &[_]) = match protocol {
            None => (&RDP, &VNC),
            Some("RDP") => (&RDP, &[]),
            Some("VNC" | "ARD") => (&[], &VNC),
            Some("SSH1" | "SSH2" | "TELNET") => (&[], &SSH),
            Some(_) => (&[], &[]),
        };
        for (key, unused, what) in ALL.iter().chain(rdp).chain(ssh) {
            let value = node.attribute(*key).unwrap_or_default().trim();
            if !value.is_empty() && !unused.iter().any(|u| u.eq_ignore_ascii_case(value)) {
                self.left_out.insert(what);
            }
        }
    }

    fn finish(mut self) -> Result<ImportPlan, ImportError> {
        let secrets = decrypt_all(self.header.scheme, self.password, &self.sealed, self.cancelled)?;
        let mut opened = Vec::new();
        for (Sealed { item, field, .. }, secret) in self.sealed.iter().zip(secrets) {
            let row = self.row_of.get(item);
            let item = &mut self.items[*item];
            match (secret, password_key(&item.id, *field)) {
                (Some(s), Some(key)) if !s.is_empty() => opened.push((key, s)),
                _ => {
                    if let Some(row) = row {
                        let row = &mut self.rows[*row];
                        if *field == Field::Password {
                            row.password = RowPassword::None;
                        }
                        row.notes.push(format!("Its {} couldn't be read", lower_title(*field)));
                    }
                }
            }
            // Until the Keychain has it. See `Store::passwords_saved`.
            item.own.insert(*field, PASSWORD_ASK.into());
        }
        // The app's default sign-in isn't for servers that a file names.
        let tree = Tree::new(&self.items);
        let undecided = self.items.iter().map(|i| i.kind != ItemKind::Folder && tree.resolve(i, Field::Password).is_none());
        let undecided: Vec<bool> = undecided.collect();
        for (item, _) in self.items.iter_mut().zip(undecided).filter(|(_, undecided)| *undecided) {
            item.own.insert(Field::Password, PASSWORD_ASK.into());
        }
        self.connect_tunnels();
        check(self.cancelled)?;
        crate::validate::tree(&self.items).map_err(|e| damaged(e.to_string()))?;
        Ok(ImportPlan {
            items: self.items,
            secrets: opened,
            rows: self.rows,
            left_out: self.left_out.into_iter().map(Into::into).collect(),
        })
    }
}

const PASSWORD_KEYS: [(Field, &str); 2] = [(Field::Password, "Password"), (Field::GatewayPassword, "RDGatewayPassword")];

/// Keeps the end of a long folder path.
fn shorten(path: String) -> String {
    let extra = path.chars().count().saturating_sub(MAX_PATH);
    if extra == 0 { path } else { format!("…{}", path.chars().skip(extra + 1).collect::<String>()) }
}

/// For the middle of a sentence. "SSH options" stays as it is.
fn lower_title(field: Field) -> String {
    let title = field.title();
    if title.starts_with("SSH") { title.into() } else { title.to_lowercase() }
}

/// Names a connection keeps even when they match the folder's, as mRemoteNG does.
fn sign_in_key(field: Field) -> Option<&'static str> {
    match field {
        Field::Username => Some("Username"),
        Field::Domain => Some("Domain"),
        Field::GatewayUsername => Some("RDGatewayUsername"),
        Field::GatewayDomain => Some("RDGatewayDomain"),
        _ => None,
    }
}

/// Whether the nearest folder that decides has a password.
fn has_sealed_above(around: &Around, key: &str) -> bool {
    let inherit = format!("Inherit{key}");
    let mut above = around.nodes.iter().enumerate().rev();
    above
        .find(|(depth, folder)| *depth == 0 || !flag(**folder, &inherit))
        .is_some_and(|(_, f)| f.attribute(key).is_some_and(|p| !p.is_empty()))
}

/// "#RRGGBB", "#AARRGGBB" or a common color name, as "#rrggbb".
fn color_value(text: &str) -> Option<String> {
    let name = text.to_ascii_lowercase();
    if let Some(hex) = name.strip_prefix('#').filter(|h| h.is_ascii()) {
        let color = format!("#{}", if hex.len() == 8 { &hex[2..] } else { hex });
        return Some(color).filter(|c| value_ok(Field::TabColor, c));
    }
    let hex = match name.as_str() {
        "red" => "#ff0000",
        "darkred" => "#8b0000",
        "crimson" => "#dc143c",
        "orange" => "#ffa500",
        "darkorange" => "#ff8c00",
        "gold" => "#ffd700",
        "yellow" => "#ffff00",
        "green" => "#008000",
        "lime" => "#00ff00",
        "darkgreen" => "#006400",
        "lightgreen" => "#90ee90",
        "teal" => "#008080",
        "cyan" | "aqua" => "#00ffff",
        "blue" => "#0000ff",
        "lightblue" => "#add8e6",
        "darkblue" => "#00008b",
        "navy" => "#000080",
        "purple" => "#800080",
        "violet" => "#ee82ee",
        "magenta" | "fuchsia" => "#ff00ff",
        "pink" => "#ffc0cb",
        "brown" => "#a52a2a",
        "black" => "#000000",
        "gray" => "#808080",
        "silver" => "#c0c0c0",
        "white" => "#ffffff",
        _ => return None,
    };
    Some(hex.into())
}

/// The closest of Fairlead's icons. mRemoteNG's plain one and unknown ones get the usual icon.
fn icon(name: &str) -> Option<Icon> {
    Some(match name.trim() {
        "File Server" => Icon::Files,
        "Terminal Server" | "Infrastructure" => Icon::Server,
        "Database" => Icon::Database,
        "Web Server" | "SharePoint" => Icon::Web,
        "Mail Server" => Icon::Mail,
        "Domain Controller" => Icon::Directory,
        "Firewall" => Icon::Firewall,
        "Router" => Icon::Router,
        "Switch" => Icon::Switch,
        "WiFi" => Icon::Wifi,
        "ESX" | "Virtual Machine" => Icon::VirtualMachine,
        "Workstation" | "Windows" | "Remote Desktop" | "Apple" => Icon::Workstation,
        "Console" | "Linux" | "PowerShell" | "PuTTY" | "SSH" | "Telnet" | "WSL" | "RaspberryPi" => Icon::Terminal,
        "Build Server" => Icon::Build,
        "Backup" => Icon::Backup,
        "Log" => Icon::Log,
        "Fax" => Icon::Printer,
        "Tel" => Icon::Phone,
        "Finance" => Icon::Finance,
        "Admin" | "Anti Virus" => Icon::Security,
        "Production" => Icon::Production,
        "Staging" => Icon::Staging,
        "Test Server" => Icon::Test,
        _ => return None,
    })
}

fn name(node: Node) -> String {
    let clean: String = node.attribute("Name").unwrap_or_default().chars().filter(|c| !c.is_control()).take(MAX_NAME).collect();
    match clean.trim() {
        "" => "Unnamed".into(),
        n => n.into(),
    }
}

/// Each password has its own salt, so each needs a slow key derivation. Leaves
/// two cores for everything else.
fn decrypt_all(
    scheme: Scheme,
    password: &str,
    sealed: &[Sealed],
    cancelled: &AtomicBool,
) -> Result<Vec<Option<Zeroizing<String>>>, ImportError> {
    if let Scheme::Aead { iterations, .. } = scheme
        && u64::from(iterations) * sealed.len() as u64 > MAX_WORK
    {
        return Err(ImportError::Unsupported {
            message: format!(
                "Decrypting the {} passwords in this file would take too long. In mRemoteNG, choose fewer key derivation rounds under Options, Security, save, and import again.",
                sealed.len()
            ),
        });
    }
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get().saturating_sub(2)).clamp(1, sealed.len().max(1));
    let next = AtomicUsize::new(0);
    let mut out: Vec<Option<Zeroizing<String>>> = (0..sealed.len()).map(|_| None).collect();
    std::thread::scope(|scope| {
        let workers: Vec<_> = (0..threads)
            .map(|_| {
                scope.spawn(|| {
                    let mut done = Vec::new();
                    loop {
                        if cancelled.load(Ordering::Relaxed) {
                            return done;
                        }
                        let i = next.fetch_add(1, Ordering::Relaxed);
                        let Some(Sealed { text, .. }) = sealed.get(i) else { return done };
                        done.push((i, decrypt(scheme, text, password)));
                    }
                })
            })
            .collect();
        for (i, secret) in workers.into_iter().flat_map(|w| w.join().unwrap_or_default()) {
            out[i] = secret;
        }
    });
    check(cancelled)?;
    Ok(out)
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

    /// The Keychain entries to make, named as by `password_key`.
    pub fn password_ids(&self) -> Vec<String> {
        self.secrets.iter().map(|(id, _)| id.clone()).collect()
    }

    /// One password, to go straight into the Keychain.
    pub fn password(&self, key: String) -> Option<String> {
        self.secrets.iter().find(|(k, _)| *k == key).map(|(_, s)| s.to_string())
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

    /// Call once the Keychain holds these entries, named as by `password_key`.
    pub fn passwords_saved(&self, keys: Vec<String>) -> Result<(), CoreError> {
        let keys: BTreeSet<String> = keys.into_iter().collect();
        self.commit(false, |state| {
            for item in &mut state.items {
                for field in Field::PASSWORDS {
                    if password_key(&item.id, field).is_some_and(|k| keys.contains(&k)) {
                        item.own.insert(field, PASSWORD_SAVED.into());
                    }
                }
            }
            Ok(())
        })
    }
}

#[cfg(test)]
#[path = "import_tests.rs"]
mod tests;
