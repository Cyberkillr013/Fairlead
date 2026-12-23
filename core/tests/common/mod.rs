#![allow(dead_code)]
use std::collections::HashMap;
use std::path::PathBuf;

use fairlead_core::*;
use tempfile::{TempDir, tempdir};

pub fn item(kind: ItemKind, name: &str, parent: Option<&str>) -> Item {
    Item {
        id: String::new(),
        parent: parent.map(Into::into),
        kind,
        name: name.into(),
        host: if kind == ItemKind::Folder { "".into() } else { format!("{name}.corp.example") },
        port: if kind == ItemKind::Ssh { 22 } else { 3389 },
        own: HashMap::new(),
        favorite: false,
        nla_required: true,
        min_tls: MinTls::Tls12,
        notes: String::new(),
        icon: None,
        mac_address: String::new(),
        needs_review: false,
    }
}

pub struct Fixture {
    pub dir: TempDir,
    pub store: Store,
}

impl Fixture {
    pub fn new() -> Self {
        let dir = tempdir().unwrap();
        let store = Store::open(dir.path().join("f/connections.json").to_string_lossy().into()).unwrap();
        Self { dir, store }
    }
    pub fn path(&self) -> PathBuf {
        self.dir.path().join("f/connections.json")
    }
    pub fn reopen(&self) -> Result<Store, CoreError> {
        Store::open(self.path().to_string_lossy().into())
    }
    pub fn add(&self, kind: ItemKind, name: &str, parent: Option<&str>) -> String {
        self.store.add(item(kind, name, parent)).unwrap()
    }
    pub fn get(&self, id: &str) -> Item {
        self.store.items().into_iter().find(|i| i.id == id).unwrap()
    }
    pub fn set(&self, id: &str, field: Field, value: &str) -> Result<(), CoreError> {
        let mut i = self.get(id);
        i.own.insert(field, value.into());
        self.store.update(i)
    }
}
