use aes_gcm::aead::Aead;
use aes_gcm::{Aes128Gcm, Aes256Gcm, KeyInit, Nonce};
use ascon_aead::{AsconAead128, AsconAead128Nonce, Key as AsconKey};
use chacha20poly1305::ChaCha20Poly1305;
use divan::Bencher;

#[divan::bench(args = [1024, 4096, 16384, 65536])]
fn aes256gcm_encrypt(bencher: Bencher, size: usize) {
    let key = [0x42u8; 32];
    let cipher = Aes256Gcm::new(&key.into());
    let nonce = [0u8; 12];
    let nonce = Nonce::from(nonce);
    let payload = vec![0xAAu8; size];

    bencher.bench_local(|| cipher.encrypt(&nonce, payload.as_slice()).unwrap());
}

#[divan::bench(args = [1024, 4096, 16384, 65536])]
fn aes128gcm_encrypt(bencher: Bencher, size: usize) {
    let key = [0x42u8; 16];
    let cipher = Aes128Gcm::new(&key.into());
    let nonce = [0u8; 12];
    let nonce = Nonce::from(nonce);
    let payload = vec![0xAAu8; size];

    bencher.bench_local(|| cipher.encrypt(&nonce, payload.as_slice()).unwrap());
}

#[divan::bench(args = [1024, 4096, 16384, 65536])]
fn ascon128_encrypt(bencher: Bencher, size: usize) {
    let key = [0x42u8; 16];
    let key: AsconKey<AsconAead128> = key.into();
    let cipher = AsconAead128::new(&key);
    let nonce = [0u8; 16];
    let nonce = AsconAead128Nonce::from(nonce);
    let payload = vec![0xAAu8; size];

    bencher.bench_local(|| cipher.encrypt(&nonce, payload.as_slice()).unwrap());
}

#[divan::bench(args = [1024, 4096, 16384, 65536])]
fn chacha20poly1305_encrypt(bencher: Bencher, size: usize) {
    let key = [0x42u8; 32];
    let cipher = ChaCha20Poly1305::new(&key.into());
    let nonce = [0u8; 12];
    let nonce = chacha20poly1305::Nonce::from(nonce);
    let payload = vec![0xAAu8; size];

    bencher.bench_local(|| cipher.encrypt(&nonce, payload.as_slice()).unwrap());
}

fn main() {
    divan::main();
}
