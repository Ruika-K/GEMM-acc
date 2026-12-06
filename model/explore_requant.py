"""Exploration behind docs/numerics.md: a float MLP 784-128-10 on MNIST, then
the int8 variants (symmetric or asymmetric activations, per-tensor or
per-channel weights, width of M0).

    python3 model/explore_requant.py <directory with the four MNIST .gz files>

The MNIST files: https://storage.googleapis.com/cvdf-datasets/mnist/
"""
import gzip, sys, numpy as np
D = sys.argv[1]
def imgs(f):  return np.frombuffer(gzip.open(f"{D}/{f}").read(), np.uint8, offset=16).reshape(-1, 784)
def labs(f):  return np.frombuffer(gzip.open(f"{D}/{f}").read(), np.uint8, offset=8)
Xtr, ytr = imgs("train-images-idx3-ubyte.gz"), labs("train-labels-idx1-ubyte.gz")
Xte, yte = imgs("t10k-images-idx3-ubyte.gz"), labs("t10k-labels-idx1-ubyte.gz")

# ---- float training (Adam, 8 epochs) ----
rng = np.random.default_rng(0)
W1 = rng.normal(0, np.sqrt(2/784), (784, 128)).astype(np.float32); b1 = np.zeros(128, np.float32)
W2 = rng.normal(0, np.sqrt(2/128), (128, 10)).astype(np.float32);  b2 = np.zeros(10, np.float32)
P = [W1, b1, W2, b2]; m = [np.zeros_like(p) for p in P]; v = [np.zeros_like(p) for p in P]; t = 0
X = Xtr.astype(np.float32) / 255
for ep in range(8):
    idx = rng.permutation(len(X))
    for i in range(0, len(X), 128):
        bi = idx[i:i+128]; x = X[bi]; y = ytr[bi]
        h = np.maximum(x @ W1 + b1, 0); z = h @ W2 + b2
        p = np.exp(z - z.max(1, keepdims=True)); p /= p.sum(1, keepdims=True)
        p[np.arange(len(y)), y] -= 1; dz = p / len(y)
        dh = (dz @ W2.T) * (h > 0)
        G = [x.T @ dh, dh.sum(0), h.T @ dz, dz.sum(0)]
        t += 1
        for k in range(4):
            m[k] = 0.9*m[k] + 0.1*G[k]; v[k] = 0.999*v[k] + 0.001*G[k]**2
            P[k] -= 1e-3 * (m[k]/(1-0.9**t)) / (np.sqrt(v[k]/(1-0.999**t)) + 1e-8)
def fwd(x): h = np.maximum(x @ W1 + b1, 0); return h, h @ W2 + b2
h_tr, z_tr = fwd(X[:10000])
_, z_te = fwd(Xte.astype(np.float32) / 255)
print(f"float top-1: {(z_te.argmax(1) == yte).mean()*100:.2f} %")

# ---- quantisation helpers ----
def m0s(Mr, bits):
    """M_real -> (M0, S): M0 in [2^(bits-1), 2^bits), M_real ~= M0 * 2^-S."""
    e = np.floor(np.log2(Mr)).astype(int)                 # Mr in [2^e, 2^(e+1))
    S = bits - 1 - e
    M0 = np.round(Mr * 2.0**S).astype(np.int64)
    over = M0 == (1 << bits); M0[over] >>= 1; S[over] -= 1
    return M0, S
def requant(acc, M0, S, zp, lo, hi):
    y = (acc * M0 + (np.int64(1) << (S - 1))) >> S        # round half up (towards +inf)
    return np.clip(y + zp, lo, hi)
def qweights(W, per_channel):
    mx = np.abs(W).max(0) if per_channel else np.full(W.shape[1], np.abs(W).max())
    s = mx / 127; return np.clip(np.round(W / s), -127, 127).astype(np.int64), s

stats = {}
def run(asym, per_channel, bits=16, x=Xte, M_float=False):
    q1, sw1 = qweights(W1, per_channel); q2, sw2 = qweights(W2, per_channel)
    if asym: s_in, zp_in, xq = 1/255, -128, x.astype(np.int64) - 128            # exact
    else:    s_in, zp_in, xq = 1/127, 0, np.round(x / 255 * 127).astype(np.int64)
    hmax = h_tr.max()
    if asym: s_h, zp_h, lo_h = hmax / 255, -128, -128
    else:    s_h, zp_h, lo_h = hmax / 127, 0, 0
    zmin, zmax = z_tr.min(), z_tr.max()
    if asym: s_z = (zmax - zmin) / 255; zp_z = int(np.round(-128 - zmin / s_z))
    else:    s_z = np.abs(z_tr).max() / 127; zp_z = 0
    # layer 1
    B1 = np.round(b1 / (s_in * sw1)).astype(np.int64) - zp_in * q1.sum(0)
    acc1 = xq @ q1 + B1
    Mr1 = s_in * sw1 / s_h
    if M_float: hq = np.clip(np.floor(acc1 * Mr1 + 0.5) + zp_h, lo_h, 127).astype(np.int64)
    else:       M0, S = m0s(Mr1, bits); hq = requant(acc1, M0, S, zp_h, lo_h, 127)
    # layer 2
    B2 = np.round(b2 / (s_h * sw2)).astype(np.int64) - zp_h * q2.sum(0)
    acc2 = hq @ q2 + B2
    Mr2 = s_h * sw2 / s_z
    if M_float: zq = np.clip(np.floor(acc2 * Mr2 + 0.5) + zp_z, -128, 127).astype(np.int64)
    else:       M0b, S2 = m0s(Mr2, bits); zq = requant(acc2, M0b, S2, zp_z, -128, 127)
    if not M_float:
        stats.update(Mr1=(Mr1.min(), Mr1.max()), Mr2=(Mr2.min(), Mr2.max()), S1=(S.min(), S.max()),
                     S2=(S2.min(), S2.max()), acc1=np.abs(acc1).max(), acc2=np.abs(acc2).max(),
                     B=(np.abs(B1).max(), np.abs(B2).max()),
                     ties=(((acc1 * M0) & ((np.int64(1) << S) - 1)) == (np.int64(1) << (S - 1))).mean(),
                     sat1=(hq == 127).mean(), zero1=(hq == lo_h).mean(), sat2=((zq == 127) | (zq == -128)).mean())
    return zq, hq

z_float = z_te.argmax(1)
for asym in (False, True):
    for pc in (False, True):
        zq, _ = run(asym, pc)
        acc = (zq.argmax(1) == yte).mean() * 100      # note: argmax ties -> lowest index
        agree = (zq.argmax(1) == z_float).mean() * 100
        print(f"{'asym' if asym else 'sym '} {'per-channel' if pc else 'per-tensor '}: top-1 {acc:.2f} %, agrees with float {agree:.2f} %")
        print("   ", {k: v for k, v in stats.items()})
print("M0 width sweep (asym, per-tensor): outputs differing from float-M reference")
zr, hr = run(True, False, M_float=True)
for bits in (6, 8, 10, 12, 14, 16, 18):
    zq, hq = run(True, False, bits)
    print(f"  M0 {bits:2d} bits: layer-1 outputs differing {(hq != hr).mean()*100:.4f} %, max |diff| {np.abs(hq-hr).max()}, "
          f"logits differing {(zq != zr).mean()*100:.4f} %, top-1 {(zq.argmax(1)==yte).mean()*100:.2f} %")
