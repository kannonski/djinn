"""MAEST (discogs-maest-30s-pw-129e-519l) as an ONNX graph for djinn-styles on
ONNX Runtime, from the authors' Hugging Face weights:
  mel        (B, 1876, 96)  normalized log-mel windows, as maest.zig makes them
  -> logits    (B, 519)
     embedding (B, 2304)    after the seventh layer: CLS, distillation token
                            and the patches' mean, as maest.zig's

usage: maest.py WEIGHTS_DIR [OUT.onnx]   (default: WEIGHTS_DIR/model.onnx)
       WEIGHTS_DIR holds model.safetensors and config.json; needs torch,
       transformers, onnx and onnxruntime.
"""
import os, sys
import numpy as np
import torch
import torch.nn as nn
import onnxruntime as ort
from transformers import ASTForAudioClassification

EMBEDDING_LAYER = 7


class Maest(nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, x):
        o = self.m.audio_spectrogram_transformer(x, output_hidden_states=True)
        h, e = o.last_hidden_state, o.hidden_states[EMBEDDING_LAYER]
        logits = self.m.classifier((h[:, 0] + h[:, 1]) / 2)
        return logits, torch.cat([e[:, 0], e[:, 1], e[:, 2:].mean(1)], 1)


def main():
    src = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) > 2 else os.path.join(src, 'model.onnx')
    torch.set_grad_enabled(False)
    net = Maest(ASTForAudioClassification.from_pretrained(src, attn_implementation='eager').eval())
    torch.onnx.export(net, (torch.randn(2, 1876, 96),), out, input_names=['mel'], output_names=['logits', 'embedding'],
                      opset_version=17, dynamo=False,
                      dynamic_axes={'mel': {0: 'B'}, 'logits': {0: 'B'}, 'embedding': {0: 'B'}})
    s = ort.InferenceSession(out, providers=['CPUExecutionProvider'])
    x = torch.randn(3, 1876, 96)
    want = [t.numpy() for t in net(x)]
    got = s.run(None, {'mel': x.numpy()})
    for name, a, b in zip(['logits', 'embedding'], want, got):
        err = float(np.abs(a - b).max())
        print(f'{name}: {b.shape}, max |torch - onnx| {err:.1e}')
        assert err < 1e-3, name
    print('wrote', out)


if __name__ == '__main__':
    main()
