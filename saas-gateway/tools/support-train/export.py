"""Обученная модель → support-sense.bin (int8, gzip). python export.py <папка модели> <куда>"""
import gzip, json, struct, sys
import torch
from transformers import AutoModel, AutoTokenizer

src, out = sys.argv[1], sys.argv[2]
m = AutoModel.from_pretrained(src).eval(); tok = AutoTokenizer.from_pretrained(src); head = torch.load(src + "/head.pt"); c = m.config
vocab = [w for w, _ in sorted(tok.get_vocab().items(), key=lambda x: x[1])]
S = m.state_dict(); data = bytearray(); T = {}

def f32(name, x):
    x = x.contiguous().float(); T[name] = {"at": len(data), "len": x.numel()}; data.extend(x.numpy().tobytes())

def i8(name, x):
    s = x.abs().amax(1).clamp_min(1e-9) / 127; q = (x / s[:, None]).round().clamp(-127, 127).to(torch.int8)
    T[name] = {"at": len(data), "rows": x.shape[0], "cols": x.shape[1], "int8": True}; data.extend(q.contiguous().numpy().tobytes()); data.extend(s.float().numpy().tobytes())
    while len(data) % 4: data.append(0)

i8("words", S["embeddings.word_embeddings.weight"]); f32("pos", S["embeddings.position_embeddings.weight"][:64]); f32("type", S["embeddings.token_type_embeddings.weight"][0])
f32("embG", S["embeddings.LayerNorm.weight"]); f32("embB", S["embeddings.LayerNorm.bias"])
for l in range(c.num_hidden_layers):
    p = f"encoder.layer.{l}."
    for a, b in (("q", "attention.self.query"), ("k", "attention.self.key"), ("v", "attention.self.value"), ("o", "attention.output.dense"), ("f", "intermediate.dense"), ("g", "output.dense")):
        i8(f"l{l}.{a}", S[p + b + ".weight"]); f32(f"l{l}.{a}b", S[p + b + ".bias"])
    for a, b in (("o", "attention.output.LayerNorm"), ("g", "output.LayerNorm")):
        f32(f"l{l}.{a}g", S[p + b + ".weight"]); f32(f"l{l}.{a}n", S[p + b + ".bias"])
i8("head", torch.nn.functional.normalize(head["W"], dim=1))
h = {"hidden": c.hidden_size, "inner": c.intermediate_size, "heads": c.num_attention_heads, "layers": c.num_hidden_layers, "eps": c.layer_norm_eps, "scale": 20,
     "cls": tok.cls_token_id, "sep": tok.sep_token_id, "unk": tok.unk_token_id, "names": head["names"], "vocab": vocab, "tensors": T}
j = json.dumps(h, ensure_ascii=False).encode(); j += b" " * (-(4 + len(j)) % 4)
blob = gzip.compress(struct.pack("<I", len(j)) + j + bytes(data), 9, mtime=0)
open(out, "wb").write(blob); print(len(blob))
