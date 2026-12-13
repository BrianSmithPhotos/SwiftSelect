#!/usr/bin/env -S uv run --no-project --quiet --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["transformers", "torch==2.7.0", "torchvision==0.22.0", "timm", "coremltools", "numpy", "huggingface_hub", "pillow"]
# ///
"""Builds the local bird detector: RT-DETR v2 (COCO) as Core ML, reduced to its "bird" class, so a
photo with several birds can be cropped and classified one bird at a time.

    scripts/build-bird-detector-model.py OUT_DIR BIRD_PHOTO

BIRD_PHOTO is any photo with a bird in it, used to check the Core ML model against PyTorch. Random
noise can't do that: with nothing confident in it, fp16 rounding changes which candidate regions the
model keeps, so the outputs reorder even when the conversion is sound.

torch is pinned to the newest release coremltools is tested with.

Writes to OUT_DIR (the same folder as the BioCLIP files, so one folder holds both models):
    RTDETRBird.mlpackage     fp16, input "pixels" [1, 3, 640, 640]: RGB resized (PIL bilinear) to
                             640x640 (aspect not kept), scaled to 0...1, no normalising.
                             Outputs per query (300): "birdScores" [1, 300] probability and
                             "boxes" [1, 300, 4] centre x, centre y, width, height, all 0...1.
    detector-manifest.json   model id and revision, input size, COCO label index used
"""
import json
import sys
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
from PIL import Image
import transformers.models.rt_detr_v2.modeling_rt_detr_v2 as rtdetr_v2
from huggingface_hub import HfApi
from transformers import RTDetrV2ForObjectDetection

REPO = "PekingU/rtdetr_v2_r50vd"
SIZE = 640
MAX_SCORE_DIFFERENCE = 0.02
MAX_BOX_DIFFERENCE = 0.01
CHECKED_SCORE = 0.5

# Upstream computes sizes from tensor shapes while it runs, which tracing records as tensor-to-int
# casts that coremltools can't convert. The input size is fixed, so every such size is a constant:
# the patches below take them from one eager run before tracing, and the traced graph bakes them in.

_position_cache = {}


def _fixed_size_position_embedding(self, width, height, device, dtype):
    key = (int(height), int(width))
    if key not in _position_cache:
        _position_cache[key] = rtdetr_v2.build_2d_sinusoidal_position_embedding(
            height=key[0], width=key[1], embed_dim=self.embed_dim,
            temperature=self.temperature, device=device, dtype=dtype).unsqueeze(0)
    return _position_cache[key]


_dims = {}


def _fixed_size_deformable_attention(value, value_spatial_shapes, sampling_locations, attention_weights,
                                     num_points_list, method="default"):
    """Upstream's "default" path, with batch, heads, hidden size, queries and level sizes as ints."""
    if not _dims:
        _dims["shapes"] = [(int(h), int(w)) for h, w in value_spatial_shapes]
        _dims["batch"], _, _dims["heads"], _dims["hidden"] = (int(v) for v in value.shape)
        _dims["queries"] = int(sampling_locations.shape[1])
    shapes, batch, heads, hidden, queries = (
        _dims["shapes"], _dims["batch"], _dims["heads"], _dims["hidden"], _dims["queries"])
    value_list = value.permute(0, 2, 3, 1).flatten(0, 1).split([h * w for h, w in shapes], dim=-1)
    sampling_grids = (2 * sampling_locations - 1).permute(0, 2, 1, 3, 4).flatten(0, 1)
    sampling_grids = sampling_grids.split(num_points_list, dim=-2)
    sampled = []
    for level, (h, w) in enumerate(shapes):
        value_level = value_list[level].reshape(batch * heads, hidden, h, w)
        sampled.append(torch.nn.functional.grid_sample(
            value_level, sampling_grids[level], mode="bilinear", padding_mode="zeros", align_corners=False))
    weights = attention_weights.permute(0, 2, 1, 3).reshape(batch * heads, 1, queries, sum(num_points_list))
    output = (torch.concat(sampled, dim=-1) * weights).sum(-1).view(batch, heads * hidden, queries)
    return output.transpose(1, 2).contiguous()


rtdetr_v2.RTDetrV2SinePositionEmbedding.forward = _fixed_size_position_embedding
rtdetr_v2.multi_scale_deformable_attention_v2 = _fixed_size_deformable_attention
# Only asserts the level sizes add up to the sequence length, which a fixed input size guarantees.
rtdetr_v2.torch_compilable_check = lambda *args, **kwargs: None


class BirdDetector(torch.nn.Module):
    def __init__(self, model, bird_label):
        super().__init__()
        self.model = model
        self.bird_label = bird_label

    def forward(self, pixels):
        logits, boxes = self.model(pixel_values=pixels, return_dict=False)[:2]
        return torch.sigmoid(logits[..., self.bird_label]), boxes


def load_detector():
    # anchor_image_size makes the decoder's anchors precomputed constants instead of traced copies.
    model = RTDetrV2ForObjectDetection.from_pretrained(REPO, anchor_image_size=[SIZE, SIZE]).eval()
    bird_label = next(i for i, name in model.config.id2label.items() if name == "bird")
    return BirdDetector(model, bird_label).eval(), bird_label


def load_pixels(photo):
    """The preprocessing the app must repeat: plain resize to SIZE x SIZE, then 0...1."""
    image = Image.open(photo).convert("RGB").resize((SIZE, SIZE), Image.Resampling.BILINEAR)
    return torch.from_numpy(np.asarray(image, dtype=np.float32) / 255).permute(2, 0, 1).unsqueeze(0)


def convert(detector, pixels, out_dir):
    with torch.no_grad():
        expected = detector(pixels)  # the eager run that fills the patches' constants
        traced = torch.jit.trace(detector, pixels)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="pixels", shape=pixels.shape)],
        outputs=[ct.TensorType(name="birdScores"), ct.TensorType(name="boxes")],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS15,
    )
    path = out_dir / "RTDETRBird.mlpackage"
    mlmodel.save(str(path))
    return expected, ct.models.MLModel(str(path))


def check_coreml(pixels, expected, mlmodel):
    """fp16 conversion must stay close to PyTorch on the birds it finds; a new torch/coremltools
    pairing could break it."""
    scores, boxes = (t[0].numpy() for t in expected)
    actual = mlmodel.predict({"pixels": pixels.numpy()})
    birds = np.flatnonzero(scores >= CHECKED_SCORE)
    if birds.size == 0:
        sys.exit(f"no bird scored {CHECKED_SCORE} or more in the check photo; use another photo")
    for query in birds:
        print(f"bird: PyTorch {scores[query]:.3f}, Core ML {actual['birdScores'][0, query]:.3f}, "
              f"box {np.round(boxes[query], 3)}")
    score_difference = float(np.abs(actual["birdScores"][0, birds] - scores[birds]).max())
    box_difference = float(np.abs(actual["boxes"][0, birds] - boxes[birds]).max())
    print(f"Core ML vs PyTorch: max score difference {score_difference:.4f}, max box difference {box_difference:.4f}")
    if score_difference > MAX_SCORE_DIFFERENCE or box_difference > MAX_BOX_DIFFERENCE:
        sys.exit("Core ML output drifted from PyTorch")


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    out_dir = Path(sys.argv[1]).expanduser()
    out_dir.mkdir(parents=True, exist_ok=True)

    detector, bird_label = load_detector()
    pixels = load_pixels(sys.argv[2])
    check_coreml(pixels, *convert(detector, pixels, out_dir))
    (out_dir / "detector-manifest.json").write_text(json.dumps({
        "model": REPO, "revision": HfApi().model_info(REPO).sha, "inputSize": SIZE, "cocoLabel": bird_label,
    }, indent=2))
    print(f"wrote RTDETRBird.mlpackage to {out_dir}")


if __name__ == "__main__":
    main()
