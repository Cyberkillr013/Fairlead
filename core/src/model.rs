use std::collections::{BTreeMap, HashMap, HashSet};

use serde::{Deserialize, Serialize, Serializer};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum ItemKind {
    Folder,
    Rdp,
    Ssh,
    Sftp,
    Vnc,
    /// Screen sharing with a Mac: VNC with Apple's sign-in.
    Ard,
    Telnet,
    Https,
    /// The same without encryption.
    Http,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KindInfo {
    /// Such as "SSH".
    pub title: String,
    pub default_port: u16,
    /// Whether the protocol itself keeps others from reading and changing what is sent.
    /// Without that, it doesn't prove who the server is either.
    pub encrypted: bool,
}

/// Every kind of connection, in the order to offer them.
#[uniffi::export]
pub fn connection_kinds() -> Vec<ItemKind> {
    vec![ItemKind::Rdp, ItemKind::Ssh, ItemKind::Sftp, ItemKind::Vnc, ItemKind::Ard, ItemKind::Telnet, ItemKind::Https, ItemKind::Http]
}

#[uniffi::export]
pub fn kind_info(kind: ItemKind) -> KindInfo {
    let (title, default_port, encrypted) = match kind {
        ItemKind::Folder => ("Folder", 3389, true),
        ItemKind::Rdp => ("RDP", 3389, true),
        ItemKind::Ssh => ("SSH", 22, true),
        ItemKind::Sftp => ("SFTP", 22, true),
        ItemKind::Vnc => ("VNC", 5900, false),
        ItemKind::Ard => ("ARD (Mac)", 5900, false),
        ItemKind::Telnet => ("Telnet", 23, false),
        ItemKind::Https => ("Web (HTTPS)", 443, true),
        ItemKind::Http => ("Web (HTTP)", 80, false),
    };
    KindInfo { title: title.into(), default_port, encrypted }
}

/// Settings that a connection can inherit from its folders.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum Field {
    Username,
    Domain,
    /// Only [`PASSWORD_SAVED`] or [`PASSWORD_ASK`]; never the password.
    Password,
    Clipboard,
    Resolution,
    TabColor,
    /// Separated by commas.
    Tags,
    UserField,
    ColorDepth,
    Wallpaper,
    Themes,
    FontSmoothing,
    DesktopComposition,
    WindowDrag,
    MenuAnimations,
    BitmapCache,
    NetworkType,
    Sound,
    SoundQuality,
    Microphone,
    Drives,
    Printers,
    SmartCards,
    KeyCombinations,
    Console,
    /// Stricter ways to sign in that keep the password away from the server.
    CredentialProtection,
    GatewayUsage,
    GatewayHost,
    GatewayLogin,
    GatewayUsername,
    GatewayDomain,
    /// Like [`Field::Password`]: only whether one is saved.
    GatewayPassword,
    LoadBalanceInfo,
    StartProgram,
    StartFolder,
    /// Minutes; 0 means never.
    IdleTimeout,
    /// One "Key=Value" per line. See `parse_ssh_options`.
    SshOptions,
    OpeningCommand,
    /// For VNC and Macs: only look, without keys and clicks.
    ViewOnly,
    ScreenSize,
    /// Apart from [`Field::Clipboard`], because this one travels unencrypted.
    ScreenClipboard,
    /// The folder that a file session starts in. Empty for the server's choice.
    RemoteFolder,
    /// The page to open, such as "/admin". Empty for the start page.
    WebPath,
    /// The id of an SSH connection, nothing, or [`TUNNEL_MISSING`].
    Tunnel,
    /// External tools by name. What a name runs is set up elsewhere.
    ToolBefore,
    ToolAfter,
    ToolMain,
}

pub const PASSWORD_SAVED: &str = "saved";
pub const PASSWORD_ASK: &str = "ask";
/// The tunnel was deleted. The connection must not be opened without it, because
/// it would then reach a different network than the user meant. Can't be an id.
pub const TUNNEL_MISSING: &str = "!missing";

type Choices = &'static [(&'static str, &'static str)];

/// Which values a field accepts.
#[derive(Clone, Copy)]
pub(crate) enum Rule {
    /// Values and what to call them.
    Choice(Choices),
    Resolution,
    Username,
    /// One line of at most this many characters.
    Text(usize),
    /// Like `Text`, but it may run something, so it can't hide characters either.
    Command(usize),
    ToolName,
    WebPath,
    Host,
    Color,
    Minutes,
    SshOptions,
    Tunnel,
}

const ON_OFF: Rule = Rule::Choice(&[("on", "On"), ("off", "Off")]);
const PASSWORD: Rule = Rule::Choice(&[(PASSWORD_SAVED, "In Keychain"), (PASSWORD_ASK, "Ask every time")]);
const RESOLUTIONS: Choices = &[
    ("fit", "Fit to window"),
    ("smart", "Scale to window"),
    ("fullscreen", "Full screen"),
    ("1280x800", "1280 × 800"),
    ("1600x900", "1600 × 900"),
    ("1920x1080", "1920 × 1080"),
    ("2560x1440", "2560 × 1440"),
];

impl Field {
    /// Fields that hold a password state, whose password is in the Keychain.
    pub(crate) const PASSWORDS: [Field; 2] = [Field::Password, Field::GatewayPassword];

    /// Title, default and accepted values. Whatever gives a server access to this
    /// Mac is off unless the user turns it on. (The clipboard was on from the start.)
    pub(crate) fn spec(self) -> (&'static str, &'static str, Rule) {
        use Rule::{Choice, Command, Text};
        match self {
            Field::Username => ("Username", "", Rule::Username),
            Field::Domain => ("Domain", "", Text(256)),
            Field::Password => ("Password", PASSWORD_ASK, PASSWORD),
            Field::Clipboard => ("Clipboard", "on", ON_OFF),
            Field::Resolution => ("Resolution", "fit", Rule::Resolution),
            Field::TabColor => ("Tab color", "", Rule::Color),
            Field::Tags => ("Tags", "", Text(500)),
            Field::UserField => ("User field", "", Text(1000)),
            Field::ColorDepth => (
                "Color depth",
                "32",
                Choice(&[("32", "32-bit"), ("24", "24-bit"), ("16", "16-bit"), ("15", "15-bit"), ("8", "256 colors")]),
            ),
            Field::Wallpaper => ("Wallpaper", "on", ON_OFF),
            Field::Themes => ("Themes", "on", ON_OFF),
            Field::FontSmoothing => ("Font smoothing", "on", ON_OFF),
            Field::DesktopComposition => ("Desktop composition", "on", ON_OFF),
            Field::WindowDrag => ("Show windows while dragging", "on", ON_OFF),
            Field::MenuAnimations => ("Menu animations", "on", ON_OFF),
            Field::BitmapCache => ("Bitmap caching", "on", ON_OFF),
            Field::NetworkType => (
                "Network type",
                "auto",
                Choice(&[
                    ("auto", "Detect automatically"),
                    ("lan", "Local network"),
                    ("wan", "Wide area network"),
                    ("broadband_high", "Fast broadband"),
                    ("satellite", "Satellite"),
                    ("broadband_low", "Slow broadband"),
                    ("modem", "Modem"),
                ]),
            ),
            Field::Sound => {
                ("Sound", "off", Choice(&[("off", "Don't play"), ("local", "Play on this Mac"), ("remote", "Play on the server")]))
            }
            Field::SoundQuality => {
                ("Sound quality", "dynamic", Choice(&[("dynamic", "Automatic"), ("medium", "Medium"), ("high", "High")]))
            }
            Field::Microphone => ("Microphone", "off", ON_OFF),
            Field::Drives => ("Folders", "off", Choice(&[("off", "Not shared")])),
            Field::Printers => ("Printers", "off", ON_OFF),
            Field::SmartCards => ("Smart cards", "off", ON_OFF),
            Field::KeyCombinations => ("Send key combinations", "off", ON_OFF),
            Field::Console => ("Admin session", "off", ON_OFF),
            Field::CredentialProtection => (
                "Credential protection",
                "off",
                Choice(&[("off", "Standard"), ("restricted_admin", "Restricted Admin"), ("remote_guard", "Remote Credential Guard")]),
            ),
            Field::GatewayUsage => ("Use gateway", "never", Choice(&[("never", "Never"), ("detect", "When needed"), ("always", "Always")])),
            Field::GatewayHost => ("Gateway host", "", Rule::Host),
            Field::GatewayLogin => (
                "Gateway sign-in",
                "connection",
                Choice(&[("connection", "Same as the connection"), ("separate", "Separate username and password")]),
            ),
            Field::GatewayUsername => ("Gateway username", "", Rule::Username),
            Field::GatewayDomain => ("Gateway domain", "", Text(256)),
            Field::GatewayPassword => ("Gateway password", PASSWORD_ASK, PASSWORD),
            Field::LoadBalanceInfo => ("Load balance info", "", Text(500)),
            Field::StartProgram => ("Start program", "", Text(500)),
            Field::StartFolder => ("Start folder", "", Text(500)),
            Field::IdleTimeout => ("Disconnect when idle (minutes)", "0", Rule::Minutes),
            Field::SshOptions => ("SSH options", "", Rule::SshOptions),
            Field::OpeningCommand => ("Opening command", "", Command(1000)),
            Field::ViewOnly => ("View only", "off", ON_OFF),
            Field::ScreenSize => ("Screen size", "fit", Choice(&[("fit", "Fit to window"), ("actual", "Actual size")])),
            Field::ScreenClipboard => ("Clipboard without encryption", "off", ON_OFF),
            Field::RemoteFolder => ("Folder on the server", "", Text(1000)),
            Field::WebPath => ("Page", "", Rule::WebPath),
            Field::Tunnel => ("Connect through", "", Rule::Tunnel),
            Field::ToolBefore => ("Tool before connecting", "", Rule::ToolName),
            Field::ToolAfter => ("Tool after disconnecting", "", Rule::ToolName),
            Field::ToolMain => ("Open with tool", "", Rule::ToolName),
        }
    }

    pub(crate) fn title(self) -> &'static str {
        self.spec().0
    }

    pub(crate) fn app_default(self) -> &'static str {
        self.spec().1
    }

    /// Whether the value can make something run or open a way into a network, so
    /// that an imported one stays off until the user has looked at it.
    pub(crate) fn can_run_code(self) -> bool {
        matches!(
            self,
            Field::SshOptions
                | Field::OpeningCommand
                | Field::StartProgram
                | Field::StartFolder
                | Field::ToolBefore
                | Field::ToolAfter
                | Field::ToolMain
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FieldChoice {
    pub value: String,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FieldInfo {
    pub title: String,
    pub default_value: String,
    /// The values to offer. Empty for free text.
    pub choices: Vec<FieldChoice>,
    /// See [`Item::needs_review`].
    pub reviewed_after_import: bool,
}

#[uniffi::export]
pub fn field_info(field: Field) -> FieldInfo {
    let (title, default, rule) = field.spec();
    let choices = match rule {
        Rule::Choice(c) => c,
        Rule::Resolution => RESOLUTIONS,
        _ => &[],
    };
    FieldInfo {
        title: title.into(),
        default_value: default.into(),
        choices: choices.iter().map(|(value, title)| FieldChoice { value: (*value).into(), title: (*title).into() }).collect(),
        reviewed_after_import: field.can_run_code(),
    }
}

/// The basic settings, for the properties panel and the editor.
#[uniffi::export]
pub fn fields_for(kind: ItemKind) -> Vec<Field> {
    match kind {
        ItemKind::Ssh | ItemKind::Sftp | ItemKind::Vnc | ItemKind::Ard | ItemKind::Telnet => vec![Field::Username, Field::Password],
        ItemKind::Https | ItemKind::Http => vec![Field::WebPath, Field::Username, Field::Password],
        ItemKind::Rdp | ItemKind::Folder => {
            vec![Field::Username, Field::Domain, Field::Password, Field::Clipboard, Field::Resolution]
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SettingGroup {
    pub title: String,
    pub fields: Vec<Field>,
}

/// Every setting that applies to this kind of item, for a settings page.
#[uniffi::export]
pub fn setting_groups(kind: ItemKind) -> Vec<SettingGroup> {
    use Field::*;
    let applies = |kinds: &[ItemKind]| kind == ItemKind::Folder || kinds.contains(&kind);
    let (rdp, ssh) = (applies(&[ItemKind::Rdp]), applies(&[ItemKind::Ssh]));
    let sign_in: &[Field] = if rdp { &[Username, Domain, Password] } else { &[Username, Password] };
    let web = applies(&[ItemKind::Https, ItemKind::Http]);
    let sftp = applies(&[ItemKind::Sftp]);
    let ssh_fields: &[Field] = if ssh { &[SshOptions, OpeningCommand] } else { &[SshOptions] };
    let screen = applies(&[ItemKind::Vnc, ItemKind::Ard]);
    let groups: [(bool, &str, &[Field]); 13] = [
        (true, "Sign-in", sign_in),
        (rdp, "Display", &[Resolution, ColorDepth]),
        (rdp, "Performance", &[NetworkType, Wallpaper, Themes, FontSmoothing, DesktopComposition, WindowDrag, MenuAnimations, BitmapCache]),
        (rdp, "Sharing", &[Clipboard, Sound, SoundQuality, Microphone, Drives, Printers, SmartCards, KeyCombinations]),
        (rdp, "Session", &[Console, CredentialProtection, LoadBalanceInfo, StartProgram, StartFolder, IdleTimeout]),
        (rdp, "Gateway", &[GatewayUsage, GatewayHost, GatewayLogin, GatewayUsername, GatewayDomain, GatewayPassword]),
        (screen, "Screen sharing", &[ViewOnly, ScreenSize, ScreenClipboard]),
        (sftp, "Files", &[RemoteFolder]),
        (ssh || sftp, "SSH", ssh_fields),
        (web, "Web", &[WebPath]),
        (true, "Tunnel", &[Tunnel]),
        (true, "External tools", &[ToolBefore, ToolAfter, ToolMain]),
        (true, "Appearance", &[TabColor, Tags, UserField]),
    ];
    let shown = groups.into_iter().filter(|(applies, ..)| *applies);
    shown.map(|(_, title, fields)| SettingGroup { title: title.into(), fields: fields.to_vec() }).collect()
}

pub(crate) fn all_fields(kind: ItemKind) -> Vec<Field> {
    setting_groups(kind).into_iter().flat_map(|g| g.fields).collect()
}

/// The name of the Keychain entry for one of an item's passwords, or `None` if
/// the field isn't a password. Ids have no dots, so the names can't collide.
#[uniffi::export]
pub fn password_key(id: &str, field: Field) -> Option<String> {
    match field {
        Field::Password => Some(id.into()),
        Field::GatewayPassword => Some(format!("{id}.gateway")),
        _ => None,
    }
}

/// The pictures an item can have. `None` on an item means the usual one for its kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum Icon {
    Server,
    Database,
    Web,
    Mail,
    Files,
    Directory,
    Firewall,
    Router,
    Switch,
    Wifi,
    Cloud,
    VirtualMachine,
    Workstation,
    Terminal,
    Build,
    Backup,
    Log,
    Printer,
    Phone,
    Finance,
    Security,
    Production,
    Staging,
    Test,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum MinTls {
    /// A security exception. Never a default.
    #[serde(rename = "1.0")]
    Tls10,
    #[serde(rename = "1.2")]
    Tls12,
    #[serde(rename = "1.3")]
    Tls13,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(deny_unknown_fields)]
pub struct Item {
    pub id: String,
    pub parent: Option<String>,
    pub kind: ItemKind,
    pub name: String,
    pub host: String,
    pub port: u16,
    /// Values set on this item. A missing field is inherited.
    #[serde(serialize_with = "sorted")]
    pub own: HashMap<Field, String>,
    pub favorite: bool,
    /// Security settings belong to one connection and are never inherited.
    pub nla_required: bool,
    pub min_tls: MinTls,
    /// The user's own text, which may have several lines.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    #[uniffi(default = "")]
    pub notes: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[uniffi(default = None)]
    pub icon: Option<Icon>,
    /// For Wake-on-LAN, as "aa:bb:cc:dd:ee:ff", or empty.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    #[uniffi(default = "")]
    pub mac_address: String,
    /// This item came from an import or a backup with settings that can run something.
    /// What is set on it stays off, also for everything that inherits it, and so does
    /// what it inherits itself, until `Store::mark_reviewed`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[uniffi(default = false)]
    pub needs_review: bool,
}

/// Keeps the file stable, so backups and diffs only show real changes.
fn sorted<S: Serializer>(map: &HashMap<Field, String>, s: S) -> Result<S::Ok, S::Error> {
    map.iter().collect::<BTreeMap<_, _>>().serialize(s)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Resolved {
    pub value: String,
    /// The item that supplies the value, or `None` for the app default.
    pub source_id: Option<String>,
}

pub(crate) fn find<'a>(items: &'a [Item], id: &str) -> Option<&'a Item> {
    items.iter().find(|i| i.id == id)
}

/// The item and its folders, nearest first. Stops if a damaged tree loops.
fn chain<'a>(items: &'a [Item], id: &str) -> Vec<&'a Item> {
    let (mut out, mut seen) = (Vec::new(), HashSet::new());
    let mut next = find(items, id);
    while let Some(item) = next {
        if !seen.insert(item.id.as_str()) {
            break;
        }
        out.push(item);
        next = item.parent.as_deref().and_then(|p| find(items, p));
    }
    out
}

pub(crate) fn resolve(items: &[Item], id: &str, field: Field) -> Resolved {
    for item in chain(items, id) {
        if let Some(value) = item.own.get(&field) {
            return Resolved { value: value.clone(), source_id: Some(item.id.clone()) };
        }
    }
    Resolved { value: field.app_default().into(), source_id: None }
}

/// Items by id, for looking up many values at once.
pub(crate) struct Tree<'a>(HashMap<&'a str, &'a Item>);

impl<'a> Tree<'a> {
    pub fn new(items: &'a [Item]) -> Self {
        Self(items.iter().map(|i| (i.id.as_str(), i)).collect())
    }

    pub fn get(&self, id: &str) -> Option<&'a Item> {
        self.0.get(id).copied()
    }

    /// The value that counts for an item, and the item it is set on. `None` is the app default.
    pub fn resolve(&self, item: &'a Item, field: Field) -> Option<(&'a str, &'a Item)> {
        let (mut at, mut left) = (item, self.0.len());
        loop {
            if let Some(value) = at.own.get(&field) {
                return Some((value, at));
            }
            left = left.checked_sub(1)?;
            at = self.get(at.parent.as_deref()?)?;
        }
    }

    pub fn value(&self, item: &'a Item, field: Field) -> &'a str {
        self.resolve(item, field).map_or(field.app_default(), |(value, _)| value)
    }

    /// Settings in effect for an item that can run something, and where they are set.
    /// Also those for another kind of connection, since the kind can be changed later.
    pub fn commands(&self, item: &'a Item) -> BTreeMap<Field, (&'a str, &'a Item)> {
        let fields = all_fields(ItemKind::Folder).into_iter().filter(|f| f.can_run_code());
        fields.filter_map(|f| Some((f, self.resolve(item, f).filter(|(value, _)| !value.is_empty())?))).collect()
    }

    /// Those that are off, because this item or the one they come from needs a review.
    /// What only a folder keeps off is left out if it doesn't apply to this kind.
    pub fn blocked(&self, item: &'a Item) -> BTreeMap<Field, (&'a str, &'a Item)> {
        let mut commands = self.commands(item);
        let applies = all_fields(item.kind);
        commands.retain(|field, (_, source)| item.needs_review || (source.needs_review && applies.contains(field)));
        commands
    }
}

/// Everything set on this item itself that can run something, whatever its kind.
pub(crate) fn own_commands(item: &Item) -> BTreeMap<Field, &str> {
    item.own.iter().filter(|(f, v)| f.can_run_code() && !v.is_empty()).map(|(f, v)| (*f, v.as_str())).collect()
}

/// A setting that stays off until the user has reviewed it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PendingSetting {
    pub field: Field,
    pub value: String,
    /// The item it is set on: the one asked about or a folder it inherits from.
    pub source_id: String,
    pub source_name: String,
    /// Turning it on also turns it on for everything else in that folder.
    pub source_is_folder: bool,
}

/// All commands of every item that a blocked setting comes from, also those that
/// don't apply to the item asked about, because a review covers them all.
pub(crate) fn pending(items: &[Item], id: &str) -> Vec<PendingSetting> {
    let tree = Tree::new(items);
    let Some(item) = tree.get(id) else { return Vec::new() };
    let mut sources: Vec<&Item> = if item.needs_review { vec![item] } else { Vec::new() };
    for (_, source) in tree.blocked(item).into_values() {
        if !sources.iter().any(|s| s.id == source.id) {
            sources.push(source);
        }
    }
    let settings = sources.into_iter().flat_map(|s| own_commands(s).into_iter().map(move |(field, value)| (s, field, value)));
    settings
        .map(|(source, field, value)| PendingSetting {
            field,
            value: value.into(),
            source_id: source.id.clone(),
            source_name: source.name.clone(),
            source_is_folder: source.kind == ItemKind::Folder,
        })
        .collect()
}

/// The item and everything below it.
pub(crate) fn subtree(items: &[Item], id: &str) -> Vec<String> {
    items.iter().filter(|i| chain(items, &i.id).iter().any(|a| a.id == id)).map(|i| i.id.clone()).collect()
}

/// Connections matching a search, plus the folders that lead to them.
pub(crate) fn visible(items: &[Item], query: &str, favorites_only: bool) -> Vec<String> {
    let needle = query.trim().to_lowercase();
    if needle.is_empty() && !favorites_only {
        return items.iter().map(|i| i.id.clone()).collect();
    }
    let mut ids = HashSet::new();
    for item in items.iter().filter(|i| i.kind != ItemKind::Folder) {
        let hit = needle.is_empty() || item.name.to_lowercase().contains(&needle) || item.host.to_lowercase().contains(&needle);
        if hit && (item.favorite || !favorites_only) {
            ids.extend(chain(items, &item.id).iter().map(|i| i.id.clone()));
        }
    }
    ids.into_iter().collect()
}
