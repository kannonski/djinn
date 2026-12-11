"""All-In-One's folds as ONNX graphs for seyir-sections on ONNX Runtime.

The model in plain torch, with the checkpoints' module names; NATTEN's
neighbourhood attention (0.17) written two ways: by index, the reference, and
as nine shifts of the keys under an additive mask, which exports. The masks
are inputs, made by seyir (allin1_ort.zig), so one graph takes any length:
  spec  (1, 4, T, 81)     the stems' spectrograms: bass, drums, other, vocals
  mask0 … mask10          (2, L_i, 9): block i's two time attentions, dilation
                          2^i and 2^(i+1), over L_i = max(T, 10 * 2^i) frames
                          (short tracks padded, as allin1 does)
  inst  (T, 9)            the instrument layer's, dilation 1
  -> logits (T, outs): beat, downbeat, section, the labels (Raveform's in the
     joint checkpoint), then its two dataset logits if it has them.

usage: allin1.py DIR_OF_PTH [OUT_DIR]   (default OUT_DIR: DIR_OF_PTH)
       writes each NAME.pth as NAME.onnx, checked on ONNX Runtime against the
       index version at a short and a long length.
"""
import glob, math, os, sys
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

K_INST, DIM, HEADS, KS, DEPTH = 4, 24, 2, 5, 11
NEG = -1e4


def na_index(L, k, d):
    """For each position: its k keys and their relative-bias indices (natten_cpu_commons.h)."""
    nh = k // 2
    i = np.arange(L)
    g, j = i % d, i // d
    Lg = (L - g + d - 1) // d
    start = np.maximum(j - nh, 0) + (j + nh >= Lg) * (Lg - j - nh - 1)
    kp = start[:, None] + np.arange(k)[None, :]
    return torch.from_numpy(kp * d + g[:, None]), torch.from_numpy(kp - j[:, None] + k - 1)


def time_mask(L, d):
    idx, _ = na_index(L, KS, d)
    off = (idx - torch.arange(L)[:, None]) // d
    mask = torch.full((L, 2 * KS - 1), NEG)
    mask.scatter_(1, off + KS - 1, 0.0)
    return mask


def masks_for(T):
    """The graph's mask inputs for T frames."""
    out = {}
    for i in range(DEPTH):
        L = max(T, KS * 2 ** i * 2)
        out[f'mask{i}'] = torch.stack([time_mask(L, 2 ** i), time_mask(L, 2 ** (i + 1))])
    out['inst'] = time_mask(T, 1)
    return out


def shift_t(x, s):
    """y[..., i, :] = x[..., i + s, :], zeros outside."""
    if s == 0:
        return x
    if s > 0:
        return F.pad(x[..., s:, :], (0, 0, 0, s))
    return F.pad(x[..., :s, :], (0, 0, -s, 0))


class Attn(nn.Module):
    mode = 'index'

    def __init__(self, two_d, dilation):
        super().__init__()
        self.two_d, self.dilation = two_d, dilation
        self.query = nn.Linear(DIM, DIM)
        self.key = nn.Linear(DIM, DIM)
        self.value = nn.Linear(DIM, DIM)
        self.rpb = nn.Parameter(torch.zeros(HEADS, 2 * KS - 1, 2 * KS - 1) if two_d else torch.zeros(HEADS, 2 * KS - 1))

    def split(self, x):
        x = x.view(*x.shape[:-1], HEADS, DIM // HEADS)
        return x.permute(0, 3, 1, 2, 4) if self.two_d else x.permute(0, 2, 1, 3)

    def forward(self, x, mask=None):
        q = self.split(self.query(x)) / math.sqrt(DIM // HEADS)
        k, v = self.split(self.key(x)), self.split(self.value(x))
        if self.mode == 'index':
            o = self.na2d(q, k, v) if self.two_d else self.na1d(q, k, v)
        else:
            o = self.na2d_shift(q, k, v, mask) if self.two_d else self.na1d_shift(q, k, v, mask)
        o = o.permute(0, 2, 3, 1, 4) if self.two_d else o.permute(0, 2, 1, 3)
        return o.reshape(*o.shape[:-2], DIM)

    def na1d(self, q, k, v):
        idx, bidx = na_index(q.shape[2], KS, self.dilation)
        a = (q[:, :, :, None, :] * k[:, :, idx]).sum(-1) + self.rpb[:, bidx][None]
        return (a.softmax(-1)[..., None] * v[:, :, idx]).sum(3)

    def na2d(self, q, k, v):
        B, h, H, W, c = q.shape
        ih, bh = na_index(H, KS, 1)
        iw, bw = na_index(W, KS, 1)
        kk = k[:, :, ih[:, :, None, None], iw[None, None, :, :]].permute(0, 1, 2, 4, 3, 5, 6)
        bias = self.rpb[:, bh[:, None, :, None], bw[None, :, None, :]]
        a = (q[:, :, :, :, None, None, :] * kk).sum(-1) + bias[None]
        p = a.reshape(B, h, H, W, KS * KS).softmax(-1).reshape(B, h, H, W, KS, KS)
        vv = v[:, :, ih[:, :, None, None], iw[None, None, :, :]].permute(0, 1, 2, 4, 3, 5, 6)
        return (p[..., None] * vv).sum((4, 5))

    def na1d_shift(self, q, k, v, mask):
        d = self.dilation
        logits = torch.stack([(q * shift_t(k, m * d)).sum(-1) for m in range(-4, 5)], -1)
        p = (logits + self.rpb[None, :, None, :] + mask[None, None]).softmax(-1)
        return sum(p[..., m + 4:m + 5] * shift_t(v, m * d) for m in range(-4, 5))

    def na2d_shift(self, q, k, v, mask):
        # q, k, v: 1, h, 5 (instruments, padded), T, c; every row sees all five rows.
        H = q.shape[2]
        logits = torch.stack([(q * shift_t(k[:, :, p:p + 1], m)).sum(-1) for p in range(H) for m in range(-4, 5)], -1)
        j = torch.arange(H)
        bias = torch.stack([self.rpb[:, p - j + 4, m + 4] for p in range(H) for m in range(-4, 5)], -1)
        p = (logits + bias[None, :, :, None, :] + mask.repeat(1, H)[None, None, None]).softmax(-1)
        pairs = [(pp, m) for pp in range(H) for m in range(-4, 5)]
        return sum(p[..., n:n + 1] * shift_t(v[:, :, pp:pp + 1], m) for n, (pp, m) in enumerate(pairs))


class AttnModule(nn.Module):
    def __init__(self, two_d, dilation):
        super().__init__()
        self.self = Attn(two_d, dilation)
        self.output = nn.Module()
        self.output.dense = nn.Linear(DIM, DIM)

    def forward(self, x, mask=None):
        return self.output.dense(self.self(x, mask))


class Layer(nn.Module):
    def __init__(self, two_d, dilation):
        super().__init__()
        self.two_d = two_d
        self.double = not two_d
        self.window = KS * dilation * (2 if self.double else 1)
        self.layernorm_before = nn.LayerNorm(DIM)
        dim_after = DIM * 2 if self.double else DIM
        self.layernorm_after = nn.LayerNorm(dim_after)
        self.intermediate = nn.Module()
        self.intermediate.dense = nn.Linear(dim_after, dim_after * 4)
        self.output = nn.Module()
        self.output.dense = nn.Linear(dim_after * 4, DIM)
        self.attention = AttnModule(two_d, dilation)
        if self.double:
            self.attention2 = AttnModule(two_d, dilation * 2)

    def forward(self, x, masks=None):
        shortcut = x
        h = self.layernorm_before(x)
        if self.two_d:
            _, Kn, T, _ = h.shape
            h = F.pad(h, (0, 0, 0, 0 if masks is not None else max(0, self.window - T), 0, max(0, self.window - Kn)))
        else:
            T = h.shape[1]
            if masks is None:
                h = F.pad(h, (0, 0, 0, max(0, self.window - T)))
            else:
                # Up to the masks' length, which seyir makes max(T, window).
                zeros = (masks[0, T:, :1] * 0)[None].expand(h.shape[0], -1, DIM)
                h = torch.cat([h, zeros], 1)
        outs = []
        atts = [self.attention] + ([self.attention2] if self.double else [])
        for a, att in enumerate(atts):
            o = att(h, None if masks is None else (masks if self.two_d else masks[a]))
            o = o[:, :Kn, :T] if self.two_d else o[:, :T]
            outs.append(shortcut + o)
        if self.double:
            hidden = torch.cat(outs, -1)
            shortcut = (outs[0] + outs[1]) / 2
        else:
            hidden = shortcut = outs[0]
        return shortcut + self.output.dense(F.gelu(self.intermediate.dense(self.layernorm_after(hidden))))


class Block(nn.Module):
    def __init__(self, dilation):
        super().__init__()
        self.timelayer = Layer(False, dilation)
        self.instlayer = Layer(True, 1)

    def forward(self, x, N, mask=None, inst=None):
        x = self.timelayer(x, mask)
        NK, T, C = x.shape
        return self.instlayer(x.reshape(N, K_INST, T, C), inst).reshape(NK, T, C)


class AllInOne(nn.Module):
    """One fold; `outs` from its checkpoint, its heads as seyir's allin1.zig joins them."""

    def __init__(self, sd):
        super().__init__()
        e = self.embeddings = nn.Module()
        e.conv0 = nn.Conv2d(1, DIM // 2, (3, 3), padding=(1, 0))
        e.conv1 = nn.Conv2d(DIM // 2, DIM, (1, 12))
        e.conv2 = nn.Conv2d(DIM, DIM, (3, 3), padding=(1, 0))
        e.norm = nn.LayerNorm(DIM)
        self.encoder = nn.Module()
        self.encoder.layers = nn.ModuleList([Block(2 ** i) for i in range(DEPTH)])
        self.norm = nn.LayerNorm(DIM)
        joint = 'function_classifier.raveform.classifier.weight' in sd
        names = ['beat_classifier.classifier', 'downbeat_classifier.classifier', 'section_classifier.classifier',
                 'function_classifier.raveform.classifier' if joint else 'function_classifier.classifier']
        if 'dataset_classifier.weight' in sd:
            names.append('dataset_classifier')
        w = torch.cat([sd[n + '.weight'] for n in names]); b = torch.cat([sd[n + '.bias'] for n in names])
        self.head = nn.Linear(K_INST * DIM, w.shape[0])
        own = {k: v for k, v in sd.items() if not ('classifier' in k)}
        own['head.weight'], own['head.bias'] = w, b
        self.load_state_dict(own, strict=True)
        self.eval()

    def forward(self, spec, *masks):
        N, K, T, Fq = spec.shape
        e = self.embeddings
        x = spec.reshape(-1, 1, T, Fq)
        x = F.elu(F.max_pool2d(e.conv0(x), (1, 3)))
        x = F.elu(F.max_pool2d(e.conv1(x), (1, 3)))
        x = F.elu(F.max_pool2d(e.conv2(x), (1, 3)))
        x = e.norm(x.squeeze(-1).permute(0, 2, 1))
        for i, b in enumerate(self.encoder.layers):
            x = b(x, N, masks[i] if masks else None, masks[DEPTH] if masks else None)
        h = self.norm(x.reshape(N, K, T, -1))
        return self.head(h.permute(0, 2, 1, 3).reshape(N, T, K * DIM))[0]


def mode(m):
    for mod in m.modules():
        if isinstance(mod, Attn):
            mod.mode = m.attn_mode


if __name__ == '__main__':
    import onnxruntime as ort
    torch.set_grad_enabled(False)
    src = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) > 2 else src
    os.makedirs(out, exist_ok=True)
    names = [f'mask{i}' for i in range(DEPTH)] + ['inst']
    rng = np.random.default_rng(0)
    for path in sorted(glob.glob(os.path.join(src, '*.pth'))):
        m = AllInOne(torch.load(path, map_location='cpu', weights_only=True)['state_dict'])
        for mod in m.modules():
            if isinstance(mod, Attn):
                mod.mode = 'shift'
        T0 = 12000
        x = torch.from_numpy(rng.random((1, 4, T0, 81), dtype=np.float32) * 3)
        mk = masks_for(T0)
        dst = os.path.join(out, os.path.basename(path)[:-4] + '.onnx')
        dyn = {'spec': {2: 'T'}, 'inst': {0: 'T'}, 'logits': {0: 'T'}}
        dyn.update({f'mask{i}': {1: f'L{i}'} for i in range(DEPTH)})
        torch.onnx.export(m, (x, *[mk[n] for n in names]), dst, input_names=['spec'] + names, output_names=['logits'],
                          opset_version=17, dynamo=False, dynamic_axes=dyn)
        s = ort.InferenceSession(dst, providers=['CPUExecutionProvider'])
        worst = 0.0
        for T in (3000, 15000):
            xi = torch.from_numpy(rng.random((1, 4, T, 81), dtype=np.float32) * 3)
            for mod in m.modules():
                if isinstance(mod, Attn):
                    mod.mode = 'index'
            ref = m(xi).numpy()
            mi = masks_for(T)
            y = s.run(None, {'spec': xi.numpy(), **{n: mi[n].numpy() for n in names}})[0]
            worst = max(worst, float(np.abs(y - ref).max()))
        print(f'{os.path.basename(dst)}: {m.head.out_features} outputs a frame, max |diff| vs the index version {worst:.1e} (T 3000 and 15000)', flush=True)
