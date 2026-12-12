/// SHA-256, implemented here because the standard library ships no hash
/// primitive and the report's reproducibility claim rests on a known digest.
/// Operates on UInt64 lanes masked to 32 bits so nothing depends on overflow
/// behaviour of narrower integers.

///|
let sha256_k : Array[UInt64] = [
  0x428a2f98UL, 0x71374491UL, 0xb5c0fbcfUL, 0xe9b5dba5UL, 0x3956c25bUL, 0x59f111f1UL,
  0x923f82a4UL, 0xab1c5ed5UL, 0xd807aa98UL, 0x12835b01UL, 0x243185beUL, 0x550c7dc3UL,
  0x72be5d74UL, 0x80deb1feUL, 0x9bdc06a7UL, 0xc19bf174UL, 0xe49b69c1UL, 0xefbe4786UL,
  0x0fc19dc6UL, 0x240ca1ccUL, 0x2de92c6fUL, 0x4a7484aaUL, 0x5cb0a9dcUL, 0x76f988daUL,
  0x983e5152UL, 0xa831c66dUL, 0xb00327c8UL, 0xbf597fc7UL, 0xc6e00bf3UL, 0xd5a79147UL,
  0x06ca6351UL, 0x14292967UL, 0x27b70a85UL, 0x2e1b2138UL, 0x4d2c6dfcUL, 0x53380d13UL,
  0x650a7354UL, 0x766a0abbUL, 0x81c2c92eUL, 0x92722c85UL, 0xa2bfe8a1UL, 0xa81a664bUL,
  0xc24b8b70UL, 0xc76c51a3UL, 0xd192e819UL, 0xd6990624UL, 0xf40e3585UL, 0x106aa070UL,
  0x19a4c116UL, 0x1e376c08UL, 0x2748774cUL, 0x34b0bcb5UL, 0x391c0cb3UL, 0x4ed8aa4aUL,
  0x5b9cca4fUL, 0x682e6ff3UL, 0x748f82eeUL, 0x78a5636fUL, 0x84c87814UL, 0x8cc70208UL,
  0x90befffaUL, 0xa4506cebUL, 0xbef9a3f7UL, 0xc67178f2UL,
]

///|
let sha256_initial : Array[UInt64] = [
  0x6a09e667UL, 0xbb67ae85UL, 0x3c6ef372UL, 0xa54ff53aUL, 0x510e527fUL, 0x9b05688cUL,
  0x1f83d9abUL, 0x5be0cd19UL,
]

///|
fn mask32(value : UInt64) -> UInt64 {
  value & 0xffffffffUL
}

///|
fn add32(left : UInt64, right : UInt64) -> UInt64 {
  mask32(left + right)
}

///|
fn rotr32(value : UInt64, shift : Int32) -> UInt64 {
  mask32((value >> shift) | (value << (32 - shift)))
}

///|
fn sha256_blocks(state : Array[UInt64], block : BytesView) -> Unit {
  let w : Array[UInt64] = Array::make(64, 0UL)
  for i in 0..<16 {
    let mut word = 0UL
    for j in 0..<4 {
      word = (word << 8) | block[4 * i + j].to_int().to_uint64()
    }
    w[i] = word
  }
  for i in 16..<64 {
    let s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3)
    let s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10)
    w[i] = add32(add32(add32(w[i - 16], s0), w[i - 7]), s1)
  }
  let mut a = state[0]
  let mut b = state[1]
  let mut c = state[2]
  let mut d = state[3]
  let mut e = state[4]
  let mut f = state[5]
  let mut g = state[6]
  let mut h = state[7]
  for i in 0..<64 {
    let s1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)
    let ch = (e & f) ^ (mask32(0xffffffffUL ^ e) & g)
    let temp1 = add32(add32(add32(add32(h, s1), ch), sha256_k[i]), w[i])
    let s0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)
    let maj = (a & b) ^ (a & c) ^ (b & c)
    let temp2 = add32(s0, maj)
    h = g
    g = f
    f = e
    e = add32(d, temp1)
    d = c
    c = b
    b = a
    a = add32(temp1, temp2)
  }
  state[0] = add32(state[0], a)
  state[1] = add32(state[1], b)
  state[2] = add32(state[2], c)
  state[3] = add32(state[3], d)
  state[4] = add32(state[4], e)
  state[5] = add32(state[5], f)
  state[6] = add32(state[6], g)
  state[7] = add32(state[7], h)
}

///|
/// Lowercase hex digest of the SHA-256 of `bytes`.
pub fn sha256_hex(bytes : Bytes) -> String {
  let state : Array[UInt64] = sha256_initial.copy()
  let length = bytes.length()
  let tail = length % 64
  let full = length - tail
  for block in 0..<(full / 64) {
    let offset = block * 64
    sha256_blocks(state, bytes[offset:offset + 64])
  }
  let padded = if tail < 56 { 64 } else { 128 }
  let buffer : Array[Byte] = Array::make(padded, b'\x00')
  for i in 0..<tail {
    buffer[i] = bytes[full + i]
  }
  buffer[tail] = b'\x80'
  let bits = length.to_uint64() * 8UL
  for i in 0..<8 {
    buffer[padded - 1 - i] = mask32(bits >> (8 * i)).to_byte()
  }
  let view = Bytes::from_array(buffer).exact_view()
  let mut offset = 0
  while offset < padded {
    sha256_blocks(state, view[offset:offset + 64])
    offset += 64
  }
  let out = StringBuilder()
  for word in state {
    for i in 0..<4 {
      let byte = mask32(word >> (8 * (3 - i))).to_int()
      out.write_string(@hex.encode(Bytes::from_array([byte.to_byte()])))
    }
  }
  out.to_string()
}
