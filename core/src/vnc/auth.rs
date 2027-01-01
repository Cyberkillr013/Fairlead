//! The two ways to sign in that VNC servers and Macs have in common with other clients.

use aes::cipher::{Array, BlockCipherEncrypt, KeyInit};
use md5::{Digest, Md5};
use num_bigint::BigUint;
use sha2::Sha256;
use zeroize::Zeroizing;

/// The server's challenge, encrypted with the password. Only its first eight bytes
/// count. That is how the protocol is, and one reason why VNC needs protection.
pub(super) fn vnc_response(password: &str, challenge: [u8; 16]) -> [u8; 16] {
    let mut key = Zeroizing::new([0u8; 8]);
    // Latin-1, as other clients do it, with the bits of every byte in reverse.
    for (k, c) in key.iter_mut().zip(password.chars()) {
        *k = u8::try_from(u32::from(c)).unwrap_or(b'?').reverse_bits();
    }
    let des = des::Des::new(&Array::from(*key));
    let mut out = challenge;
    for block in out.as_chunks_mut::<8>().0 {
        let mut one = Array::from(*block);
        des.encrypt_block(&mut one);
        *block = one.into();
    }
    out
}

/// Bytes nobody can guess, from the system's random numbers behind each UUID.
fn random(count: usize) -> Zeroizing<Vec<u8>> {
    let mut out = Zeroizing::new(Vec::with_capacity(count + 32));
    while out.len() < count {
        let seed =
            Zeroizing::new([*uuid::Uuid::new_v4().as_bytes(), *uuid::Uuid::new_v4().as_bytes(), *uuid::Uuid::new_v4().as_bytes()].concat());
        out.extend_from_slice(&Sha256::digest(&*seed));
    }
    out.truncate(count);
    out
}

/// Apple's sign-in: a key agreement, then the name and password encrypted with its result.
/// It protects them from people who only listen. Nothing proves who the server is.
///
/// Returns what to send, or `None` if the server's numbers make no sense or the name or
/// password is too long.
pub(super) fn apple_response(username: &str, password: &str, generator: u16, prime: &[u8], server: &[u8]) -> Option<Vec<u8>> {
    if username.len() > 63 || password.len() > 63 || username.contains('\0') || password.contains('\0') {
        return None;
    }
    let size = prime.len();
    let (p, theirs) = (BigUint::from_bytes_be(prime), BigUint::from_bytes_be(server));
    let one = BigUint::from(1u8);
    // With a tiny prime or a trivial number, everyone could compute the key.
    if p.bits() < 512 || !p.bit(0) || generator < 2 || theirs <= one || theirs >= &p - &one {
        return None;
    }
    let secret = BigUint::from_bytes_be(&random(size));
    let sized = |n: BigUint| {
        let bytes = n.to_bytes_be();
        let mut out = vec![0; size - bytes.len()];
        out.extend(bytes);
        out
    };
    let ours = sized(BigUint::from(generator).modpow(&secret, &p));
    let shared = Zeroizing::new(sized(theirs.modpow(&secret, &p)));
    let key = Md5::digest(&*shared);

    let mut plain = random(128);
    for (text, at) in [(username, 0), (password, 64)] {
        plain[at..at + text.len()].copy_from_slice(text.as_bytes());
        plain[at + text.len()] = 0;
    }
    let aes = aes::Aes128::new(&Array::try_from(&key[..]).ok()?);
    let mut out = Vec::with_capacity(128 + size);
    for block in plain.as_chunks::<16>().0 {
        let mut one = Array::from(*block);
        aes.encrypt_block(&mut one);
        out.extend_from_slice(&one);
    }
    out.extend(ours);
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vnc_passwords() {
        // From: printf 0123456789abcdef | openssl enc -des-ecb -nopad -K <the reversed bits>
        let challenge = *b"0123456789abcdef";
        let answer = vnc_response("Fake-Pas", challenge);
        assert_eq!(answer, [0x2d, 0x3e, 0xac, 0xe6, 0x91, 0x2e, 0x50, 0xc5, 0x54, 0x97, 0xa4, 0x62, 0x08, 0x2f, 0x40, 0x29]);
        assert_eq!(answer, vnc_response("Fake-Passw0rd", challenge), "only eight characters count");
        assert_ne!(answer, vnc_response("fake-Pas", challenge));
        assert_ne!(answer[..8], answer[8..]);
    }

    #[test]
    fn apple_refuses_weak_numbers() {
        let mut prime = vec![0xff; 128];
        let good = apple_response("ann", "Fake", 2, &prime, &[5; 128]).unwrap();
        assert_eq!(good.len(), 256);
        assert_ne!(good, apple_response("ann", "Fake", 2, &prime, &[5; 128]).unwrap(), "random every time");
        for server in [vec![0; 128], [vec![0; 127], vec![1]].concat(), vec![0xff; 128], [vec![0xff; 127], vec![0xfe]].concat()] {
            assert!(apple_response("ann", "Fake", 2, &prime, &server).is_none());
        }
        assert!(apple_response("ann", &"x".repeat(64), 2, &prime, &[5; 128]).is_none());
        assert!(apple_response("ann", "Fake", 1, &prime, &[5; 128]).is_none());
        assert!(apple_response("ann", "Fake", 2, &[0xff; 16], &[5; 16]).is_none());
        prime[127] = 0xfe;
        assert!(apple_response("ann", "Fake", 2, &prime, &[5; 128]).is_none());
        assert_ne!(random(40), random(40));
    }
}
