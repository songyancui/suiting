"""Suiting's local MRT2 Small worker. Model source and license in NOTICE.txt.

One JSON line in, one second of interleaved 48 kHz stereo PCM16 out.
Pull-based generation bounds the queue and stops GPU work when paused.
"""
import hashlib
import json
from pathlib import Path
import sys

root = Path(sys.argv[1]).resolve()
manifest = json.loads(sys.argv[2])
if len(manifest) != 6:
    raise ValueError("incomplete manifest")
for name, expected in manifest.items():
    path = (root / name).resolve()
    if not path.is_relative_to(root):
        raise ValueError("invalid model path")
    with path.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != expected:
            sys.exit("invalid model digest: " + name)

import mlx.core as mx
import numpy as np
import sentencepiece as spm
from ai_edge_litert.interpreter import Interpreter
from safetensors import safe_open

class Conditioning:
    def __init__(self, folder):
        self.tokenizer = spm.SentencePieceProcessor(model_file=str(folder/"spm.model"))
        def load(filename):
            model = Interpreter(model_path=str(folder/filename))
            model.allocate_tensors()
            return model
        self.embed = load("text_encoder.tflite")
        self.map = load("mapper.tflite")
        self.vq = load("pretrained_vector_quantizer.tflite")

    @staticmethod
    def predict(model, *values):
        for tensor, value in zip(model.get_input_details(), values, strict=True):
            model.set_tensor(tensor["index"], np.array(value, dtype=tensor["dtype"]).reshape(tensor["shape"]))
        model.invoke()
        return model.get_tensor(model.get_output_details()[0]["index"]).ravel()

    def tokens(self, text):
        ids = [1] + self.tokenizer.encode(text.lower(), out_type=int)[:127]
        padded = np.pad(ids,(0,128-len(ids)))
        padding = np.arange(128) >= len(ids)
        values = [padded if t["dtype"] == np.int32 else padding for t in self.embed.get_input_details()]
        vector = self.predict(self.embed,*values)
        mapped = self.predict(self.map,vector,np.random.RandomState(0).standard_normal(vector.shape))
        normalized = mapped / np.linalg.norm(mapped)
        return self.predict(self.vq, normalized)[:12].astype(np.int32)

def controls(tokens, negative_count):
    # The exported standard graph expects style, 128 piano-roll channels and one drum
    # channel. Missing MIDI values occupy the graph's reserved symbol at index 6.
    context = np.full((1,1,141),6,dtype=np.int32)
    context[0,0,:12] = tokens + 7
    empty = np.full_like(context,6)
    return [mx.array(context),mx.array([1.3]),mx.array([40],dtype=mx.int32),
            mx.array([3.0]),mx.array([1.0]),mx.array([1.0]),
            *[mx.array(empty),mx.array(context)][:negative_count],
            mx.full((1,12),-1,dtype=mx.int32)]

if mx.__version__ != "0.32.1":
    raise SystemExit("This exported .mlxfn needs MLX 0.32.1. Please use the pinned requirements.")
model = root/"models"/"mrt2_small"
graph = mx.import_function(str(model/"mrt2_small.mlxfn"))
state_file = str(model/"mrt2_small_state.safetensors")
with safe_open(state_file,framework="numpy") as f:
    config = f.metadata() or {}
negative_count = int(config.get("signature_num_negative_inputs",2))
offset = 2 if config.get("output_tokens","false") == "true" else 1
saved = mx.load(state_file)
initial = [saved[f"state_{i}"] for i in range(len(saved))]
mx.eval(initial)
encoder = Conditioning(root/"resources"/"musiccoca")

state = initial
dummy = controls(np.full(12, -1), negative_count)
for _ in range(5):
    result = graph(dummy + state)
    mx.eval(result)
    state = list(result[offset:])

out = sys.stdout.buffer
out.write(b"MRT2")
out.flush()
previous = None
for line in sys.stdin.buffer:
    command = json.loads(line)
    if command["reset"]:
        state = initial
        mx.random.seed(command["seed"])
    prompt = command["prompt"]
    if prompt != previous:
        feed = controls(encoder.tokens(prompt), negative_count)
        previous = prompt
    pcm = np.empty((25, 1920, 2), dtype="<i2")
    for frame in pcm:
        result = graph(feed + state)
        mx.eval(result)
        state = list(result[offset:])
        frame[:] = np.asarray(result[0])[0].T
    out.write(pcm.tobytes())
    out.flush()
