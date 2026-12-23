//! Reads mRemoteNG's encryption. Only decrypts; Fairlead never writes this format.
//!
//! Current files: base64 of salt (16) | nonce | ciphertext+tag, with the salt as
//! associated data and a PBKDF2-HMAC-SHA1 key. Files before 2.6: base64 of
//! IV (16) | AES-128-CBC, with an unsalted MD5 of the password as the key.

use aes::cipher::common::{InvalidLength, Key, KeySizeUser};
use aes::cipher::{BlockCipherEncClosure, BlockCipherEncrypt, BlockModeDecrypt, BlockSizeUser, KeyIvInit, block_padding::Pkcs7};
use aes_gcm::aead::consts::{U11, U16, U32};
use aes_gcm::aead::{Aead, KeyInit, Nonce, Payload};
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use md5::{Digest, Md5};
use zeroize::Zeroizing;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Engine_ {
    Aes,
    Twofish,
    Serpent,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Mode {
    Gcm,
    Ccm,
    Eax,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Scheme {
    Legacy,
    Aead { engine: Engine_, mode: Mode, iterations: u32 },
}

pub(crate) const MAX_ITERATIONS: u32 = 5_000_000;
const SALT: usize = 16;

/// mRemoteNG (through BouncyCastle) keeps only the low byte of each UTF-16 unit.
/// Copying that quirk is the only way non-ASCII master passwords work.
fn password_bytes(password: &str) -> Zeroizing<Vec<u8>> {
    Zeroizing::new(password.encode_utf16().map(|u| u as u8).collect())
}

fn derive(password: &str, salt: &[u8], iterations: u32) -> Zeroizing<[u8; 32]> {
    let mut key = Zeroizing::new([0; 32]);
    pbkdf2::pbkdf2_hmac::<sha1::Sha1>(&password_bytes(password), salt, iterations, key.as_mut());
    key
}

/// Serpent with a 256-bit key. The library's own type insists on 128 bits when it
/// is used inside an authenticated mode.
#[derive(Clone)]
struct Serpent256(serpent::Serpent);

impl KeySizeUser for Serpent256 {
    type KeySize = U32;
}

impl KeyInit for Serpent256 {
    fn new(key: &Key<Self>) -> Self {
        Self::new_from_slice(key).expect("a 32-byte key is valid")
    }
    fn new_from_slice(key: &[u8]) -> Result<Self, InvalidLength> {
        serpent::Serpent::new_from_slice(key).map(Self)
    }
}

impl BlockSizeUser for Serpent256 {
    type BlockSize = U16;
}

impl BlockCipherEncrypt for Serpent256 {
    fn encrypt_with_backend(&self, f: impl BlockCipherEncClosure<BlockSize = U16>) {
        self.0.encrypt_with_backend(f);
    }
}

fn open<A: KeyInit + Aead>(key: &[u8], nonce: &[u8], aad: &[u8], msg: &[u8]) -> Option<Vec<u8>> {
    let cipher = A::new_from_slice(key).ok()?;
    let nonce = Nonce::<A>::try_from(nonce).ok()?;
    cipher.decrypt(&nonce, Payload { msg, aad }).ok()
}

/// `None` for a wrong password or damaged data; the two can't be told apart.
pub(crate) fn decrypt(scheme: Scheme, text: &str, password: &str) -> Option<Zeroizing<String>> {
    let compact: String = text.chars().filter(|c| !c.is_ascii_whitespace()).collect();
    let data = STANDARD.decode(compact).ok()?;
    let plain = match scheme {
        Scheme::Legacy => {
            let (iv, body) = data.split_at_checked(16)?;
            let key = Zeroizing::new(<[u8; 16]>::from(Md5::digest(password.as_bytes())));
            cbc::Decryptor::<aes::Aes128>::new_from_slices(key.as_ref(), iv).ok()?.decrypt_padded_vec::<Pkcs7>(body).ok()?
        }
        Scheme::Aead { engine, mode, iterations } => {
            let (salt, rest) = data.split_at_checked(SALT)?;
            let (nonce, body) = rest.split_at_checked(if mode == Mode::Ccm { 11 } else { 16 })?;
            let key = derive(password, salt, iterations);
            let key = key.as_ref();
            match (engine, mode) {
                (Engine_::Aes, Mode::Gcm) => open::<aes_gcm::AesGcm<aes::Aes256, U16>>(key, nonce, salt, body),
                (Engine_::Aes, Mode::Ccm) => open::<ccm::Ccm<aes::Aes256, U16, U11>>(key, nonce, salt, body),
                (Engine_::Aes, Mode::Eax) => open::<eax::Eax<aes::Aes256>>(key, nonce, salt, body),
                (Engine_::Twofish, Mode::Gcm) => open::<aes_gcm::AesGcm<twofish::Twofish, U16>>(key, nonce, salt, body),
                (Engine_::Twofish, Mode::Ccm) => open::<ccm::Ccm<twofish::Twofish, U16, U11>>(key, nonce, salt, body),
                (Engine_::Twofish, Mode::Eax) => open::<eax::Eax<twofish::Twofish>>(key, nonce, salt, body),
                (Engine_::Serpent, Mode::Gcm) => open::<aes_gcm::AesGcm<Serpent256, U16>>(key, nonce, salt, body),
                (Engine_::Serpent, Mode::Ccm) => open::<ccm::Ccm<Serpent256, U16, U11>>(key, nonce, salt, body),
                (Engine_::Serpent, Mode::Eax) => open::<eax::Eax<Serpent256>>(key, nonce, salt, body),
            }?
        }
    };
    match String::from_utf8(plain) {
        Ok(s) => Some(Zeroizing::new(s)),
        Err(e) => {
            drop(Zeroizing::new(e.into_bytes()));
            None
        }
    }
}

#[cfg(test)]
pub(crate) mod seal {
    //! The other direction, only so tests can make fake files.
    use super::*;
    use aes::cipher::BlockModeEncrypt;

    fn close<A: KeyInit + Aead>(key: &[u8], nonce: &[u8], aad: &[u8], msg: &[u8]) -> Vec<u8> {
        A::new_from_slice(key).unwrap().encrypt(&Nonce::<A>::try_from(nonce).unwrap(), Payload { msg, aad }).unwrap()
    }

    pub fn encrypt(scheme: Scheme, text: &str, password: &str) -> String {
        let salt: [u8; 16] = *uuid::Uuid::new_v4().as_bytes();
        let nonce: [u8; 16] = *uuid::Uuid::new_v4().as_bytes();
        let data = match scheme {
            Scheme::Legacy => {
                let key = <[u8; 16]>::from(Md5::digest(password.as_bytes()));
                let body =
                    cbc::Encryptor::<aes::Aes128>::new_from_slices(&key, &salt).unwrap().encrypt_padded_vec::<Pkcs7>(text.as_bytes());
                [&salt[..], &body].concat()
            }
            Scheme::Aead { engine, mode, iterations } => {
                let nonce = if mode == Mode::Ccm { &nonce[..11] } else { &nonce[..] };
                let key = derive(password, &salt, iterations);
                let (k, t) = (key.as_ref(), text.as_bytes());
                let body = match (engine, mode) {
                    (Engine_::Aes, Mode::Gcm) => close::<aes_gcm::AesGcm<aes::Aes256, U16>>(k, nonce, &salt, t),
                    (Engine_::Aes, Mode::Ccm) => close::<ccm::Ccm<aes::Aes256, U16, U11>>(k, nonce, &salt, t),
                    (Engine_::Aes, Mode::Eax) => close::<eax::Eax<aes::Aes256>>(k, nonce, &salt, t),
                    (Engine_::Twofish, Mode::Gcm) => close::<aes_gcm::AesGcm<twofish::Twofish, U16>>(k, nonce, &salt, t),
                    (Engine_::Twofish, Mode::Ccm) => close::<ccm::Ccm<twofish::Twofish, U16, U11>>(k, nonce, &salt, t),
                    (Engine_::Twofish, Mode::Eax) => close::<eax::Eax<twofish::Twofish>>(k, nonce, &salt, t),
                    (Engine_::Serpent, Mode::Gcm) => close::<aes_gcm::AesGcm<Serpent256, U16>>(k, nonce, &salt, t),
                    (Engine_::Serpent, Mode::Ccm) => close::<ccm::Ccm<Serpent256, U16, U11>>(k, nonce, &salt, t),
                    (Engine_::Serpent, Mode::Eax) => close::<eax::Eax<Serpent256>>(k, nonce, &salt, t),
                };
                [&salt[..], nonce, &body].concat()
            }
        };
        STANDARD.encode(data)
    }

    #[test]
    fn every_cipher_opens_only_with_the_right_password() {
        for engine in [Engine_::Aes, Engine_::Twofish, Engine_::Serpent] {
            for mode in [Mode::Gcm, Mode::Ccm, Mode::Eax] {
                let scheme = Scheme::Aead { engine, mode, iterations: 1000 };
                let sealed = encrypt(scheme, "Fake-Passw0rd", "master");
                assert_eq!(decrypt(scheme, &sealed, "master").unwrap().as_str(), "Fake-Passw0rd", "{scheme:?}");
                assert!(decrypt(scheme, &sealed, "Master").is_none(), "{scheme:?}");
                let wrong = Scheme::Aead { engine, mode, iterations: 1001 };
                assert!(decrypt(wrong, &sealed, "master").is_none(), "{scheme:?}");
            }
        }
    }

    /// Published test vectors, so the 256-bit ciphers aren't only checked against themselves.
    #[test]
    fn serpent_and_twofish_match_published_vectors() {
        fn block<C: KeyInit + BlockCipherEncrypt + BlockSizeUser<BlockSize = U16>>() -> String {
            let mut b = Default::default();
            C::new_from_slice(&[0; 32]).unwrap().encrypt_block(&mut b);
            b.iter().map(|x| format!("{x:02x}")).collect()
        }
        assert_eq!(block::<twofish::Twofish>(), "57ff739d4dc92c1bd7fc01700cc8216f");
        assert_eq!(block::<Serpent256>(), "49672ba898d98df95019180445491089");
    }

    #[test]
    fn any_changed_byte_is_noticed() {
        let scheme = Scheme::Aead { engine: Engine_::Aes, mode: Mode::Gcm, iterations: 1000 };
        let good = STANDARD.decode(encrypt(scheme, "Fake", "m")).unwrap();
        for i in 0..good.len() {
            let mut bad = good.clone();
            bad[i] ^= 1;
            assert!(decrypt(scheme, &STANDARD.encode(bad), "m").is_none(), "byte {i}");
        }
    }

    #[test]
    fn rubbish_is_refused() {
        for scheme in [Scheme::Legacy, Scheme::Aead { engine: Engine_::Aes, mode: Mode::Gcm, iterations: 1000 }] {
            for text in ["", "!", "AAAA", "é", &"A".repeat(43), &"A".repeat(64)] {
                assert!(decrypt(scheme, text, "m").is_none(), "{text}");
            }
        }
    }
}
