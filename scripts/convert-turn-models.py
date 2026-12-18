"""Convert only the pinned Voxwing speaker models on this Mac.

Each process handles one static shape. No contact data, audio, or network is
needed. The mask is propagated across every time-mixing convolution, segment
attention pool, and unbiased statistics pool. Keep the ONNX files as the CPU
fallback. See docs/providers.md for the reproducible toolchain.
"""

import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

os.umask(0o077)
import coremltools as ct
import numpy as np
import onnx
from coremltools.converters.mil.mil import Builder as mb
from coremltools.converters.mil.mil import types
from onnx import numpy_helper as nh


def build(name, T, root, stage):
    cam = name == "cam"
    src = root / (
        "3dspeaker_speech_"
        + ("campplus" if cam else "eres2netv2")
        + "_sv_zh-cn_16k-common.onnx"
    )
    sha = hashlib.sha256(src.read_bytes()).hexdigest()
    if sha != (
        "e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25"
        if cam
        else "eda0bf86422a9725a3523d5a1d3d75dedf340664e0ba65cfc1c7b2a78b6cf0b5"
    ):
        raise ValueError("Unexpected ONNX checksum")
    g = onnx.load(src).graph
    weights = {x.name: nh.to_array(x).copy() for x in g.initializer}

    def conv(z, w, b, a):
        stride = a["strides"]
        dil = a["dilations"]
        pad = a["pads"]
        assert a["group"] == 1
        if len(stride) == 1:
            w = w[:, :, None, :]
            stride = [1] + stride
            dil = [1] + dil
            pad = [0, pad[0], 0, pad[1]]
        return mb.conv(
            x=z,
            weight=w,
            bias=b,
            strides=stride,
            pad_type="custom",
            pad=[pad[0], pad[2], pad[1], pad[3]],
            dilations=dil,
        )

    def expand_context(z):
        # Ceil-mode average pooling over 100-frame segments, repeated to the original time axis.
        L = z.shape[-1]
        widths = [min(100, L - k) for k in range(0, L, 100)]
        if len(widths) == 1:
            return mb.reduce_mean(x=z, axes=[-1], keep_dims=True)
        parts = mb.split(x=z, axis=-1, split_sizes=widths)
        avgs = [mb.reduce_mean(x=p, axes=[-1], keep_dims=True) for p in parts]
        return mb.concat(
            values=[
                mb.mul(x=p, y=np.ones((1, 1, 1, k), np.float32))
                for p, k in zip(avgs, widths)
            ],
            axis=-1,
        )

    Lmax = T // (2 if cam else 8)
    assert T % 200 == 0
    specs = [
        mb.TensorSpec(shape=(1, 1, 80, T), dtype=types.fp32),
        mb.TensorSpec(shape=(1, 1, 1, T), dtype=types.fp32),
        mb.TensorSpec(shape=(1, 1, 3 if cam else 2, Lmax), dtype=types.fp32),
    ]

    @mb.program(input_specs=specs, opset_version=ct.target.iOS17)
    def program(x, valid, scale):
        masks = {T: valid}
        step = 2 if cam else 8
        for factor in [2, 4, 8]:
            if factor > step:
                break
            masks[T // factor] = mb.slice_by_index(
                x=valid, begin=[0, 0, 0, 0], end=[1, 1, 1, T], stride=[1, 1, 1, factor]
            )
        factors = mb.split(x=scale, axis=2, num_splits=3 if cam else 2)

        def average(z, kind):
            return mb.reduce_mean(
                x=mb.mul(x=z, y=factors[kind]), axes=[-1], keep_dims=True
            )

        env = dict(weights)
        pools = 0
        skip = False
        for i, n in enumerate(g.node):
            op = n.op_type
            if skip:
                if op != "Slice":
                    continue
                env[n.output[0]] = context
                skip = False
                continue
            if i < 2:
                continue
            if i == 2:
                y = x
            elif cam and 29 <= i < 49:
                continue
            elif (cam and 3078 <= i < 3096) or (not cam and 467 <= i < 487):
                if i != (3078 if cam else 467):
                    continue
                z = env[n.input[0]]
                L = z.shape[-1]
                mu = average(z, 0)
                centered = mb.sub(x=z, y=mu)
                var = average(mb.mul(x=centered, y=centered), 1)
                if not cam:
                    var = mb.add(x=var, y=np.float32(1e-8))
                dev = mb.sqrt(x=var)
                pooled = mb.concat(values=[mu, dev], axis=1)
                continue
            elif cam and i in (3097, 3098):
                continue
            else:
                a = {b.name: onnx.helper.get_attribute_value(b) for b in n.attribute}
                v = [env.get(k) for k in n.input]
                z = v[0] if v else None
                if op == "Constant":
                    y = nh.to_array(a["value"]).copy()
                elif op == "Reshape" and i == 49:
                    y = mb.reshape(x=z, shape=[1, 320, 1, T])
                elif op == "Conv":
                    if cam and i == 3096:
                        z = pooled
                    if a["kernel_shape"][-1] > 1:
                        z = mb.mul(x=z, y=masks[z.shape[-1]])
                    y = conv(z, v[1], v[2] if len(v) > 2 else None, a)
                elif op == "BatchNormalization":
                    if cam and i == 3101:
                        z = env[g.node[3096].output[0]]
                    y = mb.batch_norm(
                        x=z,
                        gamma=v[1],
                        beta=v[2],
                        mean=v[3],
                        variance=v[4],
                        epsilon=a["epsilon"],
                    )
                elif op == "Relu":
                    y = mb.relu(x=z)
                elif op == "Clip":
                    y = mb.clip(
                        x=z, alpha=np.float32(v[1].item()), beta=np.float32(v[2].item())
                    )
                elif op == "Split":
                    for key, val in zip(
                        n.output,
                        mb.split(x=z, axis=a["axis"], split_sizes=v[1].astype("int32")),
                    ):
                        env[key] = val
                    continue
                elif op == "Add":
                    y = mb.add(x=z, y=v[1])
                elif op == "Sub":
                    y = mb.sub(x=z, y=v[1])
                elif op == "Mul":
                    y = mb.mul(x=z, y=v[1])
                elif op == "Tanh":
                    y = mb.tanh(x=z)
                elif op == "Sigmoid":
                    y = mb.sigmoid(x=z)
                elif op == "ReduceMean":
                    y = average(z, 0)
                elif op == "AveragePool":
                    assert a["kernel_shape"] == [100] and a["strides"] == [100]
                    context = expand_context(mb.mul(x=z, y=factors[2]))
                    pools += 1
                    skip = True
                    continue
                elif op == "Concat":
                    assert a["axis"] == 1
                    y = mb.concat(values=v, axis=1)
                elif op == "Gemm" and name == "eresconv":
                    # Represent the final 20480 -> 192 projection as an equivalent convolution.
                    y = mb.conv(
                        x=mb.reshape(x=pooled, shape=[1, 4096, 5, 1]),
                        weight=v[1].reshape(192, 4096, 5, 1),
                        bias=v[2],
                    )
                elif op == "Gemm":
                    y = mb.linear(
                        x=mb.reshape(x=pooled, shape=[1, -1]), weight=v[1], bias=v[2]
                    )
                else:
                    raise ValueError((i, op))
            env[n.output[0]] = y
        assert pools == (52 if cam else 0)
        return mb.reshape(x=env["embedding"], shape=[1, 192], name="embedding_out")

    print("MIL", name, T, len(program.functions["main"].operations), flush=True)
    model = ct.convert(
        program,
        source="milinternal",
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS14,
        skip_model_load=True,
    )
    model.user_defined_metadata["source_sha256"] = sha
    model.user_defined_metadata["input_format"] = (
        "NCHW float32, 80-bin mean-normalized Kaldi fbank, 16 kHz"
    )
    package = stage / f"{name}_mask{T}.mlpackage"
    model.save(str(package))
    canonicalize(package)
    print("SAVED", name, T, flush=True)


def canonicalize(package):
    # coremltools chooses random package identifiers. The two entries refer
    # only to the spec and the weights, so make their IDs reproducible.
    manifest = package / "Manifest.json"
    doc = json.loads(manifest.read_bytes())
    files = {v["name"]: v for v in doc["itemInfoEntries"].values()}
    model_id = "80D08C97-CA39-458E-A60E-C3DF676DEE01"
    weight_id = "80D08C97-CA39-458E-A60E-C3DF676DEE02"
    doc["itemInfoEntries"] = {
        model_id: files["model.mlmodel"],
        weight_id: files["weights"],
    }
    doc["rootModelIdentifier"] = model_id
    manifest.write_text(
        json.dumps(doc, sort_keys=True, indent=2) + "\n", encoding="utf-8"
    )
    spec_path = package / "Data/com.apple.CoreML/model.mlmodel"
    spec = ct.proto.Model_pb2.Model()
    spec.ParseFromString(spec_path.read_bytes())
    spec_path.write_bytes(spec.SerializeToString(deterministic=True))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source",
        type=Path,
        default=Path.home() / "Library/Application Support/Voxwing/Models/turnReview",
    )
    parser.add_argument(
        "--output",
        type=Path,
        help="New directory, defaults to CoreML-v1 within the model directory",
    )
    parser.add_argument("--single", nargs=2, help=argparse.SUPPRESS)
    args = parser.parse_args()
    root = args.source.resolve(strict=True)
    dest = args.output or root / "CoreML-v1"
    if args.single:
        name, frames = args.single
        if (
            name not in ("cam", "eresconv")
            or frames not in ("400", "1000")
            or not args.output
        ):
            parser.error("Unexpected build target")
        build(name, int(frames), root, dest)
        return
    if dest.exists() or dest.is_symlink():
        parser.error("Choose a new output directory. Existing models will be kept.")
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp) / "models"
        stage.mkdir(mode=0o700)
        for name in ["cam", "eresconv"]:
            for size in ["400", "1000"]:
                subprocess.run(
                    [
                        sys.executable,
                        __file__,
                        "--source",
                        str(root),
                        "--output",
                        str(stage),
                        "--single",
                        name,
                        size,
                    ],
                    check=True,
                )
        stage.rename(dest)
    print("Core ML packages installed in", dest)


if __name__ == "__main__":
    main()
