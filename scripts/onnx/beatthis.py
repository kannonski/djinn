"""Beat This! (final0) as an ONNX graph for seyir-beats on ONNX Runtime:
  mel    (1, T, 128)  log-mel frames, as beatthis_ort.zig makes them
  -> logits (2, 1, T)  beat, then downbeat
T is dynamic; seyir sends chunks of 1500 frames.

usage: beatthis.py CHECKPOINT.ckpt [OUT.onnx]
       (default OUT: ~/.cache/seyir/beat_this-final0.onnx); needs torch, onnx,
       onnxruntime and the beat_this package (github.com/CPJKU/beat_this).
"""
import inspect, os, sys
import numpy as np
import torch
import torch.nn as nn
import onnxruntime as ort
from beat_this.model.beat_tracker import BeatThis


class Logits(nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, x):
        y = self.m(x)
        return torch.stack([y['beat'], y['downbeat']])


def main():
    ck_path = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser('~/.cache/seyir/beat_this-final0.onnx')
    ck = torch.load(ck_path, map_location='cpu', weights_only=True)
    hp = {k: v for k, v in ck['hyper_parameters'].items() if k in set(inspect.signature(BeatThis).parameters)}
    m = BeatThis(**hp)
    m.load_state_dict({k[len('model.'):]: v for k, v in ck['state_dict'].items() if k.startswith('model.')})
    net = Logits(m.eval()).eval()
    torch.set_grad_enabled(False)
    x = torch.rand(1, 1500, 128) * 4
    torch.onnx.export(net, (x,), out, input_names=['mel'], output_names=['logits'], opset_version=17, dynamo=False,
                      dynamic_axes={'mel': {1: 'T'}, 'logits': {2: 'T'}})
    s = ort.InferenceSession(out, providers=['CPUExecutionProvider'])
    for t in (1500, 900):
        err = float(np.abs(s.run(None, {'mel': x[:, :t].numpy()})[0] - net(x[:, :t]).numpy()).max())
        print(f'T={t}: max |torch - onnx| {err:.1e}')
        assert err < 1e-3
    print('wrote', out)


if __name__ == '__main__':
    main()
