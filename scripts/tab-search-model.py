# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy==2.3.5", "onnx==1.20.0"]
# ///
"""Writes Resources/TabSearch/bge.bin, the tab search model Sources/BGE/BGE.c reads.

    uv run scripts/tab-search-model.py [bge.onnx vocab.txt]

Without arguments it downloads the two pinned files of Xenova/bge-small-en-v1.5 (MIT). The
8-bit weights are the ONNX model's own, only laid out for the integer dot product instructions;
the word embeddings take 4 to 8 bits a value instead of 8, without loss. Same input, same bytes.

Layout (little-endian, every offset from the start of the file):
  header      "KITEBGE1", file size, offsets of the seven parts below, scale of the word embeddings
  buckets     8193 offsets into words: the WordPieces whose hash is i are in buckets[i]..<buckets[i + 1]
  words       length, id (2 bytes), UTF-8 (NFC) text
  rows        per token: offset in embeddings / 48 (20 bits), lowest value (8), bits per value (4)
  embeddings  384 values less the lowest one, packed from the lowest bit
  positions   128 x 384 floats, the first segment's embedding added
  floats      per matrix scales, biases, and sums of the weights (int32); per norm weights and biases
  weights     per matrix: panels of 16 outputs, [inputs / 4][16][4] (page-aligned)
"""
import hashlib
import struct
import sys
import unicodedata
import urllib.request
from pathlib import Path

import numpy as np
import onnx
from onnx import numpy_helper

SOURCE = "https://huggingface.co/Xenova/bge-small-en-v1.5/resolve/ea104dacec62c0de699686887e3f920caeb4f3e3/"
FILES = {"onnx/model_quantized.onnx": "6c9c6101a956d62dfb5e7190c538226c0c5bb9cb27b651234b6df063ee7dbfe4",
         "vocab.txt": "07eced375cec144d27c900241f3e339478dec958f92fddbc551f295c992038a3"}
OUT = Path(__file__).resolve().parent.parent / "Resources/TabSearch/bge.bin"
LAYERS, BUCKETS, TOKENS, PAGE = 12, 8192, 128, 16384


def inputs():
    for index, (name, digest) in enumerate(FILES.items()):
        if len(sys.argv) > 2:
            data = Path(sys.argv[1 + index]).read_bytes()
        else:
            with urllib.request.urlopen(SOURCE + name) as response:
                data = response.read()
        if hashlib.sha256(data).hexdigest() != digest:
            sys.exit(f"error: {name} is not the expected file")
        yield data


def vocabulary(text):
    buckets = [bytearray() for _ in range(BUCKETS)]
    words = {unicodedata.normalize("NFC", word): i for i, word in enumerate(text.decode().split("\n")) if word}
    for word, index in words.items():
        word, value = word.encode(), 2166136261
        for byte in word:
            value = (value ^ byte) * 16777619 & 0xFFFFFFFF
        buckets[(value ^ value >> 15) % BUCKETS] += struct.pack("<BH", len(word), index) + word
    offsets = np.cumsum([0] + [len(b) for b in buckets]).astype("<u4")
    return offsets.tobytes(), b"".join(buckets)


def embeddings(values):
    """Each row in the fewest bits that hold its range (48 bytes per bit)."""
    rows, packed = [], bytearray()
    for row in values.astype(int):
        low, bits = int(row.min()), max(1, int(row.max() - row.min()).bit_length())
        rows.append(len(packed) // 48 << 12 | low << 4 | bits)
        packed += np.packbits((row - low)[:, None] >> np.arange(bits) & 1, bitorder="little").tobytes()
    return np.array(rows, "<u4").tobytes(), bytes(packed)


def main():
    model, words = inputs()
    graph = onnx.load_from_string(model).graph
    tensors = {i.name: numpy_helper.to_array(i) for i in graph.initializer}
    # The exporter named the matrices by number; their bias names say which layer they are of.
    matrix = {}
    for node in graph.node:
        if node.op_type == "MatMulInteger":
            matrix[node.output[0].removesuffix("/MatMul_output_0_output_quantized")] = node.input[1].removesuffix("_quantized")

    def table(name):
        name = f"embeddings.{name}_embeddings.weight"
        scale, zero = tensors[name + "_scale"], tensors[name + "_zero_point"]
        return tensors[name + "_quantized"], scale, (tensors[name + "_quantized"].astype(np.float32) - np.float32(zero)) * scale

    floats, weights = bytearray(), bytearray()

    def norm(name):
        nonlocal floats
        floats += tensors[name + ".weight"].astype("<f4").tobytes() + tensors[name + ".bias"].astype("<f4").tobytes()

    def dense(layer, name):
        nonlocal floats, weights
        source = matrix[f"/encoder/layer.{layer}/{name}"]
        values = tensors[source + "_quantized"]
        assert values.dtype == np.int8 and abs(values.astype(int)).max() <= 64 and not tensors[source + "_zero_point"].any()
        floats += tensors[source + "_scale"].astype("<f4").tobytes()
        floats += tensors[f"encoder.layer.{layer}.{name.replace('/', '.')}.bias"].astype("<f4").tobytes()
        floats += values.sum(0, dtype=np.int32).astype("<i4").tobytes()
        count, outputs = values.shape
        weights += values.reshape(count // 4, 4, outputs // 16, 16).transpose(2, 0, 3, 1).tobytes()

    norm("embeddings.LayerNorm")
    for layer in range(LAYERS):
        for name in ("query", "key", "value"):
            dense(layer, "attention/self/" + name)
        dense(layer, "attention/output/dense")
        norm(f"encoder.layer.{layer}.attention.output.LayerNorm")
        dense(layer, "intermediate/dense")
        dense(layer, "output/dense")
        norm(f"encoder.layer.{layer}.output.LayerNorm")

    quantized, scale, _ = table("word")
    assert tensors["embeddings.word_embeddings.weight_zero_point"] == 128
    positions = table("position")[2][:TOKENS] + table("token_type")[2][0]
    parts = [*vocabulary(words), *embeddings(quantized), positions.astype("<f4").tobytes(), bytes(floats), bytes(weights)]
    body, offsets, size = bytearray(), [], 8 + 4 * 9
    for part in parts:
        step = PAGE if part is parts[-1] else 8
        padding = -(size + len(body)) % step
        body += bytes(padding)
        offsets.append(size + len(body))
        body += part
    data = struct.pack("<8sI7If", b"KITEBGE1", size + len(body), *offsets, float(scale)) + body
    OUT.write_bytes(data)
    print(f"{OUT}: {len(data)} bytes, sha256 {hashlib.sha256(data).hexdigest()}")


main()
