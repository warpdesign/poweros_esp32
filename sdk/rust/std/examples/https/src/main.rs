// SPDX-License-Identifier: MIT
//! HTTPS on PowerOS: rustls, with ring's cryptography, over std::net, and
//! ureq over rustls. Each check prints a line, and the program ends with
//! RETURN_OK only if every one held. A check that cannot be made here
//! prints `n/a`: one that needs the network and finds none, or the clock
//! not set (C:net/TimeSync sets it), which no certificate can be checked
//! against.
//!
//! - **crypto**: ring's digests, HMAC, AES-GCM, ChaCha20-Poly1305, X25519,
//!   Ed25519 and ECDSA P-256, from their standards' test vectors where
//!   there are some; offline;
//! - **clock**: the time, UTC, as `SystemTime` has it;
//! - **tls**: a TLS 1.3 handshake with rustls over a `TcpStream`, a TLS
//!   1.2 one, and a request over each;
//! - **https**: pages with ureq;
//! - **refused**: certificates that are expired, for another name, or
//!   signed by nobody known (badssl.com), each refused for that reason.
//!
//! `RustHttps <name>` runs one check; `RustHttps --get <url>` fetches a
//! page with ureq and prints its status and size.

use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use ring::{aead, agreement, digest, hmac, rand, signature};
use rustls::pki_types::ServerName;

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 36] = *b"\0$VER: RustHttps 1.0 (02.12.2026)\r\n\0";

static FAILED: AtomicUsize = AtomicUsize::new(0);

fn check(what: &str, ok: bool, detail: impl std::fmt::Debug) {
    println!("{} {what}: {detail:?}", if ok { "ok  " } else { "FAIL" });
    if !ok {
        FAILED.fetch_add(1, Ordering::Relaxed);
    }
}

fn not_here(what: &str, why: impl std::fmt::Display) {
    println!("n/a  {what}: {why}");
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(text: &str) -> Vec<u8> {
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap()).collect()
}

/// 1 January 2026: a clock before it has not been set.
const SET_AFTER: u64 = 1_767_225_600;

/// Whether the clock has been set, and why not if not.
fn clock_set() -> Result<(), String> {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    if now >= SET_AFTER { Ok(()) } else { Err(format!("the clock is not set ({}): C:net/TimeSync sets it", utc(now))) }
}

/// Seconds since 1970 as a UTC date, yyyy-mm-dd hh:mm:ss.
fn utc(seconds: u64) -> String {
    // Days to a civil date (Howard Hinnant's days_from_civil, inverted).
    let days = (seconds / 86_400) as i64 + 719_468;
    let era = days.div_euclid(146_097);
    let day_of_era = days.rem_euclid(146_097);
    let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_index = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_index + 2) / 5 + 1;
    let month = if month_index < 10 { month_index + 3 } else { month_index - 9 };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    let time = seconds % 86_400;
    format!("{year:04}-{month:02}-{day:02} {:02}:{:02}:{:02}", time / 3600, time % 3600 / 60, time % 60)
}

fn crypto() {
    let sha256 = digest::digest(&digest::SHA256, b"abc");
    check("SHA-256 of \"abc\" (FIPS 180-2)", hex(sha256.as_ref()) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hex(&sha256.as_ref()[..8]));
    let sha384 = digest::digest(&digest::SHA384, b"abc");
    check(
        "SHA-384 of \"abc\"",
        hex(sha384.as_ref()) == "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7",
        hex(&sha384.as_ref()[..8]),
    );
    let key = hmac::Key::new(hmac::HMAC_SHA256, b"Jefe");
    let tag = hmac::sign(&key, b"what do ya want for nothing?");
    check("HMAC-SHA-256 (RFC 4231, case 2)", hex(tag.as_ref()) == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", hex(&tag.as_ref()[..8]));

    // AES-128-GCM, the GCM paper's test case 2: a key, nonce and block of
    // zeros.
    let key = aead::LessSafeKey::new(aead::UnboundKey::new(&aead::AES_128_GCM, &[0; 16]).unwrap());
    let mut block = vec![0u8; 16];
    key.seal_in_place_append_tag(aead::Nonce::assume_unique_for_key([0; 12]), aead::Aad::empty(), &mut block).unwrap();
    check("AES-128-GCM (test case 2)", hex(&block) == "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf", hex(&block[..8]));

    // ChaCha20-Poly1305: sealed and opened again, and a changed byte
    // refused.
    let key = aead::LessSafeKey::new(aead::UnboundKey::new(&aead::CHACHA20_POLY1305, &[7; 32]).unwrap());
    let text = b"Ladies and Gentlemen of the class of '99".to_vec();
    let mut sealed = text.clone();
    key.seal_in_place_append_tag(aead::Nonce::assume_unique_for_key([1; 12]), aead::Aad::from(b"head"), &mut sealed).unwrap();
    let mut opened = sealed.clone();
    let back = key.open_in_place(aead::Nonce::assume_unique_for_key([1; 12]), aead::Aad::from(b"head"), &mut opened).map(|t| t.to_vec());
    let mut changed = sealed.clone();
    changed[3] ^= 1;
    let refused = key.open_in_place(aead::Nonce::assume_unique_for_key([1; 12]), aead::Aad::from(b"head"), &mut changed).is_err();
    check("ChaCha20-Poly1305: opened, and a changed byte refused", back.as_deref() == Ok(&text[..]) && refused, sealed.len());

    let random = rand::SystemRandom::new();
    let ours = agreement::EphemeralPrivateKey::generate(&agreement::X25519, &random).unwrap();
    let theirs = agreement::EphemeralPrivateKey::generate(&agreement::X25519, &random).unwrap();
    let our_public = ours.compute_public_key().unwrap();
    let their_public = theirs.compute_public_key().unwrap();
    let one = agreement::agree_ephemeral(ours, &agreement::UnparsedPublicKey::new(&agreement::X25519, their_public.as_ref()), |k| k.to_vec()).unwrap();
    let other = agreement::agree_ephemeral(theirs, &agreement::UnparsedPublicKey::new(&agreement::X25519, our_public.as_ref()), |k| k.to_vec()).unwrap();
    check("X25519: both sides agree", one == other && one != [0; 32], hex(&one[..8]));

    // Ed25519, RFC 8032's test 1: an empty message.
    let pair = signature::Ed25519KeyPair::from_seed_unchecked(&unhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")).unwrap();
    let signed = pair.sign(b"");
    let public = signature::UnparsedPublicKey::new(&signature::ED25519, unhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"));
    check(
        "Ed25519 (RFC 8032, test 1)",
        hex(signed.as_ref()) == "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
            && public.verify(b"", signed.as_ref()).is_ok()
            && public.verify(b"x", signed.as_ref()).is_err(),
        hex(&signed.as_ref()[..8]),
    );

    // ECDSA P-256 with SHA-256: a new key, a signature, and the signature
    // refused for another message. ring's table for it is the one aligned
    // to a page (program_std.ld).
    let document = signature::EcdsaKeyPair::generate_pkcs8(&signature::ECDSA_P256_SHA256_ASN1_SIGNING, &random).unwrap();
    let pair = signature::EcdsaKeyPair::from_pkcs8(&signature::ECDSA_P256_SHA256_ASN1_SIGNING, document.as_ref(), &random).unwrap();
    let signed = pair.sign(&random, b"PowerOS").unwrap();
    let public = signature::UnparsedPublicKey::new(&signature::ECDSA_P256_SHA256_ASN1, signature::KeyPair::public_key(&pair).as_ref());
    check(
        "ECDSA P-256: signed, verified, and refused for another message",
        public.verify(b"PowerOS", signed.as_ref()).is_ok() && public.verify(b"PowerOs", signed.as_ref()).is_err(),
        signed.as_ref().len(),
    );
}

fn clock() {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    match clock_set() {
        Ok(()) => check("the clock, UTC", true, utc(now)),
        Err(why) => not_here("the clock", why),
    }
}

/// rustls's client configuration: the Mozilla roots webpki-roots has, and
/// ring's provider, for these protocol versions.
fn config(versions: &[&'static rustls::SupportedProtocolVersion]) -> Arc<rustls::ClientConfig> {
    let roots = rustls::RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
    let config = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_protocol_versions(versions)
        .expect("ring has these versions")
        .with_root_certificates(roots)
        .with_no_client_auth();
    Arc::new(config)
}

/// A connection to `host`'s port 443, or why there is none.
fn connect(host: &str) -> Result<TcpStream, String> {
    let socket = TcpStream::connect((host, 443)).map_err(|e| format!("no connection to {host}: {e}"))?;
    socket.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
    socket.set_write_timeout(Some(Duration::from_secs(20))).unwrap();
    Ok(socket)
}

/// The handshake with `host` over a socket, done; the error rustls gave
/// if it refused.
fn handshake(host: &str, config: Arc<rustls::ClientConfig>) -> Result<Result<rustls::StreamOwned<rustls::ClientConnection, TcpStream>, std::io::Error>, String> {
    let socket = connect(host)?;
    let name = ServerName::try_from(host.to_owned()).unwrap();
    let connection = rustls::ClientConnection::new(config, name).unwrap();
    let mut stream = rustls::StreamOwned::new(connection, socket);
    while stream.conn.is_handshaking() {
        if let Err(e) = stream.conn.complete_io(&mut stream.sock) {
            return Ok(Err(e));
        }
    }
    Ok(Ok(stream))
}

/// A TLS handshake with `host` for `versions`, then a request: the
/// version and suite agreed, and the status line.
fn tls_with(what: &str, host: &str, versions: &[&'static rustls::SupportedProtocolVersion], want: rustls::ProtocolVersion) {
    let mut stream = match handshake(host, config(versions)) {
        Err(why) => return not_here(what, why),
        Ok(Err(e)) => return check(what, false, e),
        Ok(Ok(stream)) => stream,
    };
    let version = stream.conn.protocol_version();
    let suite = stream.conn.negotiated_cipher_suite().map(|s| s.suite());
    let request = format!("GET / HTTP/1.0\r\nHost: {host}\r\nConnection: close\r\n\r\n");
    let mut reply = Vec::new();
    let sent = stream.write_all(request.as_bytes()).and_then(|()| stream.read_to_end(&mut reply));
    // A server may close without close_notify; what came before counts.
    let status = String::from_utf8_lossy(&reply).lines().next().unwrap_or("").to_owned();
    let ok = version == Some(want) && status.starts_with("HTTP/1.") && (sent.is_ok() || !reply.is_empty());
    check(what, ok, (version, suite, status));
}

fn tls() {
    if let Err(why) = clock_set() {
        return not_here("TLS", why);
    }
    tls_with("TLS 1.3 with example.com", "example.com", &[&rustls::version::TLS13], rustls::ProtocolVersion::TLSv1_3);
    tls_with("TLS 1.2 with example.com", "example.com", &[&rustls::version::TLS12], rustls::ProtocolVersion::TLSv1_2);
}

/// A page with ureq: its status and the length of its body.
fn get(url: &str) -> Result<(u16, usize), ureq::Error> {
    let mut reply = ureq::get(url).call()?;
    let status = reply.status().as_u16();
    let body = reply.body_mut().read_to_string()?;
    Ok((status, body.len()))
}

fn https() {
    if let Err(why) = clock_set() {
        return not_here("HTTPS", why);
    }
    for url in ["https://example.com/", "https://www.rust-lang.org/"] {
        match get(url) {
            Ok((status, length)) => check(&format!("ureq: {url}"), status == 200 && length > 0, (status, length)),
            Err(ureq::Error::Io(e)) => not_here(&format!("ureq: {url}"), e),
            Err(e) => check(&format!("ureq: {url}"), false, e.to_string()),
        }
    }
}

fn refused() {
    if let Err(why) = clock_set() {
        return not_here("refused certificates", why);
    }
    use rustls::CertificateError as Why;
    let cases: [(&str, fn(&Why) -> bool); 3] = [
        ("expired.badssl.com", |e| matches!(e, Why::Expired | Why::ExpiredContext { .. })),
        ("wrong.host.badssl.com", |e| matches!(e, Why::NotValidForName | Why::NotValidForNameContext { .. })),
        ("self-signed.badssl.com", |e| matches!(e, Why::UnknownIssuer)),
    ];
    for (host, right) in cases {
        let what = format!("refused: {host}");
        match handshake(host, config(rustls::DEFAULT_VERSIONS)) {
            Err(why) => not_here(&what, why),
            Ok(Ok(_)) => check(&what, false, "accepted"),
            Ok(Err(e)) => {
                let why = e.get_ref().and_then(|inner| inner.downcast_ref::<rustls::Error>()).cloned();
                let held = matches!(&why, Some(rustls::Error::InvalidCertificate(why)) if right(why));
                check(&what, held, why.map(|w| w.to_string()).unwrap_or_else(|| e.to_string()));
            }
        }
    }
}

const CHECKS: [(&str, fn()); 5] = [("crypto", crypto), ("clock", clock), ("tls", tls), ("https", https), ("refused", refused)];

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["--get", url] => match get(url) {
            Ok((status, length)) => println!("{status}, {length} bytes"),
            Err(e) => {
                println!("{url}: {e}");
                std::process::exit(10);
            }
        },
        [] => CHECKS.iter().for_each(|(_, run)| run()),
        [only] if CHECKS.iter().any(|(name, _)| *name == only) => CHECKS.iter().filter(|(name, _)| *name == only).for_each(|(_, run)| run()),
        _ => {
            let names: Vec<&str> = CHECKS.iter().map(|(name, _)| *name).collect();
            println!("RustHttps [{}] | --get <url>", names.join("|"));
            std::process::exit(10);
        }
    }
    let failed = FAILED.load(Ordering::Relaxed);
    println!("{}", if failed == 0 { "all held".to_owned() } else { format!("{failed} failed") });
    if failed != 0 {
        std::process::exit(10);
    }
}
