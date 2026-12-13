#!/usr/bin/env -S uv run --no-project --quiet --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["open_clip_torch", "torch", "coremltools", "numpy", "huggingface_hub"]
# ///
"""Builds the local bird classifier files: BioCLIP 2's image encoder as Core ML, plus one text
embedding per eBird species.

    EBIRD_API_KEY=... scripts/build-bioclip-model.py OUT_DIR

Writes to OUT_DIR:
    BioCLIP2Image.mlpackage  image encoder, fp16, input "pixels" [1, 3, 224, 224] already
                             resized/cropped/normalised, output "embedding" (L2-normalised)
    species-codes.json       eBird species codes, one per embedding row
    species-embeddings.f32   float32 little-endian, rows x dim, L2-normalised
    manifest.json            model id and revision, dim, row count, text template

Only the image half ships as Core ML: species names are fixed per eBird taxonomy, so their
embeddings are computed here once and the app never needs a tokenizer or text model. Rows are keyed
by species code so the app can intersect them with an eBird region list directly.
"""
import json
import os
import sys
import urllib.request
from pathlib import Path

import coremltools as ct
import numpy as np
import open_clip
import torch
from huggingface_hub import HfApi

REPO = "imageomics/bioclip-2"
MODEL = f"hf-hub:{REPO}"
# BioCLIP's "mixed" text form (scientific plus common name) scored best in its paper.
TEXT_TEMPLATE = "a photo of {sci} with common name {com}."
MIN_COREML_COSINE = 0.999
TEXT_BATCH = 256


class ImageEncoder(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, pixels):
        features = self.model.encode_image(pixels)
        return features / features.norm(dim=-1, keepdim=True)


def fetch_species():
    """eBird taxonomy rows with category "species" (spuhs, slashes, hybrids and forms dropped)."""
    request = urllib.request.Request(
        "https://api.ebird.org/v2/ref/taxonomy/ebird?fmt=json",
        headers={"X-eBirdApiToken": os.environ["EBIRD_API_KEY"]})
    with urllib.request.urlopen(request, timeout=60) as response:
        rows = json.load(response)
    return [r for r in rows if r.get("category") == "species"]


def convert_image_encoder(model, out_dir):
    encoder = ImageEncoder(model).eval()
    example = torch.rand(1, 3, 224, 224)
    traced = torch.jit.trace(encoder, example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="pixels", shape=example.shape)],
        outputs=[ct.TensorType(name="embedding")],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS15,
    )
    path = out_dir / "BioCLIP2Image.mlpackage"
    mlmodel.save(str(path))
    return encoder, ct.models.MLModel(str(path))


def check_coreml(encoder, mlmodel):
    """fp16 conversion must stay close to PyTorch; a new torch/coremltools pairing could break it."""
    torch.manual_seed(0)
    pixels = torch.randn(1, 3, 224, 224)
    with torch.no_grad():
        expected = encoder(pixels).numpy()[0]
    actual = mlmodel.predict({"pixels": pixels.numpy()})["embedding"][0].astype(np.float32)
    cosine = float(expected @ (actual / np.linalg.norm(actual)))
    print(f"Core ML vs PyTorch cosine: {cosine:.5f}")
    if cosine < MIN_COREML_COSINE:
        sys.exit(f"Core ML output drifted from PyTorch (cosine {cosine:.5f} < {MIN_COREML_COSINE})")


def embed_species(model, species):
    tokenizer = open_clip.get_tokenizer(MODEL)
    texts = [TEXT_TEMPLATE.format(sci=r["sciName"], com=r["comName"]) for r in species]
    batches = []
    with torch.no_grad():
        for start in range(0, len(texts), TEXT_BATCH):
            features = model.encode_text(tokenizer(texts[start:start + TEXT_BATCH]))
            batches.append(features / features.norm(dim=-1, keepdim=True))
            print(f"species embedded: {min(start + TEXT_BATCH, len(texts))}/{len(texts)}", end="\r")
    print()
    return torch.cat(batches).numpy().astype("<f4")


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    out_dir = Path(sys.argv[1]).expanduser()
    out_dir.mkdir(parents=True, exist_ok=True)

    revision = HfApi().model_info(REPO).sha
    model, _, _ = open_clip.create_model_and_transforms(MODEL)
    model.eval()

    encoder, mlmodel = convert_image_encoder(model, out_dir)
    check_coreml(encoder, mlmodel)

    species = fetch_species()
    embeddings = embed_species(model, species)
    embeddings.tofile(out_dir / "species-embeddings.f32")
    (out_dir / "species-codes.json").write_text(json.dumps([r["speciesCode"] for r in species]))
    (out_dir / "manifest.json").write_text(json.dumps({
        "model": REPO, "revision": revision, "dim": int(embeddings.shape[1]),
        "rows": int(embeddings.shape[0]), "textTemplate": TEXT_TEMPLATE,
    }, indent=2))
    print(f"wrote {embeddings.shape[0]} species x {embeddings.shape[1]} to {out_dir}")


if __name__ == "__main__":
    main()
