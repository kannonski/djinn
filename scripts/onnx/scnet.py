"""SCNet Roformer (MSST's musdb + moises checkpoint) as an ONNX graph for
djinn-stems on ONNX Runtime, one 8 s segment, the STFT outside:
  spec  (1, 4, 2048, 348)   the mix's spectrum, each channel's re then im, as
                            scnet_ort.zig makes it (Nyquist bin dropped)
  -> masks (1, 12, 2048, 348)  drums, bass, vocals: a complex mask per channel
The FFTs along time inside the network become matrix products and the rotary
pair swap a permutation, so the graph needs no DFT op; RMSNorm drops its
float32 cast.

usage: scnet.py CHECKPOINT.ckpt MSST_DIR [OUT.onnx]
       (default OUT: ~/.cache/djinn/scnet_roformer.onnx); MSST_DIR is a clone of
       github.com/ZFTurbo/Music-Source-Separation-Training (tested at 0c0ab10);
       needs torch, einops, onnx and onnxruntime.
"""
import os, sys
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
import onnxruntime as ort

SEGMENT = 352800
T, BINS = 348, 2048
SOURCES = ['drums', 'bass', 'vocals']


def build(R, ck_path):
    m = R.SCNetRoformer(sources=['vocals', 'bass', 'drums', 'other'], audio_channels=2, dims=[16, 32, 64, 128],
                        nfft=4096, hop_size=1024, band_SR=[0.05, 0.2, 0.2, 0.2, 0.35], band_stride=[1, 2, 4, 6, 10],
                        band_kernel=[3, 2, 4, 6, 10], conv_depths=[3, 3, 3, 3, 3], conv_expansion=4, conv_kernel=3,
                        num_dplayer=6, heads=8, dim_head=64, ff_mult=4)
    sd = torch.load(ck_path, map_location='cpu', weights_only=True)
    m.load_state_dict({k: v.float() for k, v in sd.items()})
    return m.eval()


class Core(nn.Module):
    """SCNetRoformer.forward between the STFT and the masking."""

    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, x):
        m = self.m
        x = m.first_conv(x)
        skips, lens, olens = [], [], []
        for sd in m.encoder:
            x, skip, ln, ol = sd(x)
            skips.append(skip), lens.append(ln), olens.append(ol)
        x = m.separation_net(x)
        out = []
        for src in SOURCES:
            y = x
            for level, (fu, su) in enumerate(m.decoders[src]):
                d = len(skips) - 1 - level
                y = su(fu(y, skips[d]), lens[d], olens[d])
            out.append(F.glu(y, dim=1))
        return torch.cat(out, dim=1)


def patch(R):
    def mats(n):
        k = n // 2 + 1
        f = torch.fft.rfft(torch.eye(n, dtype=torch.float64), dim=1, norm='ortho')
        ek = torch.eye(k, dtype=torch.float64)
        z = torch.zeros_like(ek)
        ir = torch.fft.irfft(torch.complex(ek, z), n=n, dim=1, norm='ortho')
        ii = torch.fft.irfft(torch.complex(z, ek), n=n, dim=1, norm='ortho')
        return f.real.float(), f.imag.float(), ir.float(), ii.float()
    FR, FI, IR, II = mats(T)

    def fc(self, x):
        if self.inverse:
            c = self.channels // 2
            return torch.matmul(x[:, :c], IR) + torch.matmul(x[:, c:], II)
        return torch.cat([torch.matmul(x, FR), torch.matmul(x, FI)], dim=1)
    R.FeatureConversion.forward = fc

    P = torch.zeros(64, 64)
    for i in range(0, 64, 2):
        P[i + 1, i] = P[i, i + 1] = 1

    def rot(rotary, q, k, seq_dim=-2):
        c, s = R._exact_rotary_tables(rotary, q.shape[seq_dim], q.device, q.dtype, seq_dim)
        return q * c + torch.matmul(q, P) * s, k * c + torch.matmul(k, P) * s
    R.rotate_queries_and_keys_exact = rot

    def rms(self, x):
        return x * torch.rsqrt((x * x).mean(dim=-1, keepdim=True) + self.eps) * self.gamma
    R.RMSNorm.forward = rms


def snr(ref, x):
    return 10 * np.log10((ref ** 2).sum() / max(((ref - x) ** 2).sum(), 1e-30))


def main():
    ck_path, msst = sys.argv[1], sys.argv[2]
    out = sys.argv[3] if len(sys.argv) > 3 else os.path.expanduser('~/.cache/djinn/scnet_roformer.onnx')
    sys.path.insert(0, msst)
    from models.scnet_roformer import scnet_roformer as R
    torch.set_grad_enabled(False)
    m = build(R, ck_path)
    core = Core(m).eval()
    audio = torch.from_numpy(np.random.default_rng(0).standard_normal((1, 2, SEGMENT), dtype=np.float32) * 0.1)
    x = torch.view_as_real(m.stft(audio, T)).permute(0, 1, 4, 2, 3).reshape(1, 4, BINS, T)
    ref = core(x).numpy()
    patch(R)
    print(f'patched vs MSST: {snr(ref, core(x).numpy()):.1f} dB')
    torch.onnx.export(core, (x,), out, input_names=['spec'], output_names=['masks'], opset_version=17, dynamo=False)
    s = ort.InferenceSession(out, providers=['CPUExecutionProvider'])
    got = s.run(None, {'spec': x.numpy()})[0]
    print(f'onnx vs MSST: {snr(ref, got):.1f} dB, max |diff| {float(np.abs(ref - got).max()):.1e}')
    assert snr(ref, got) > 40  # ORT's CPU kernels give ~51 dB on this noise; the patches alone ~108 dB
    print('wrote', out)


if __name__ == '__main__':
    main()
