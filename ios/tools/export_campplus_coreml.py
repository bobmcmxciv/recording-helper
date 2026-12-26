"""Export the existing 3D-Speaker CAM++ checkpoint for the iOS voice library.
Run on macOS in an existing torch/coremltools Python environment.
Weights and generated models are runtime assets; do not commit them.
"""
import argparse
import hashlib
import json
from pathlib import Path
import sys


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--source-dir', type=Path, required=True, help='Directory containing campplus_dtdnn.py and campplus_layers.py')
    parser.add_argument('--checkpoint', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--evidence', type=Path, required=True)
    args = parser.parse_args()
    import numpy as np
    import torch
    import coremltools as ct
    sys.path.insert(0, str(args.source_dir.resolve()))
    from campplus_dtdnn import CAMPPlus, FCM
    from campplus_layers import CAMLayer
    torch.set_num_threads(4)
    torch.manual_seed(71)
    args.output.mkdir(parents=True, exist_ok=True)
    args.evidence.mkdir(parents=True, exist_ok=True)
    model = CAMPPlus(feat_dim=80, embedding_size=192).eval()
    state = torch.load(args.checkpoint, map_location='cpu', weights_only=True)
    state = state.get('state_dict', state)
    state = {(k[6:] if k.startswith('model.') else k): v for k, v in state.items()}
    model.load_state_dict(state, strict=True)
    probes = [torch.randn(1, 148, 80) * s for s in (0.3, 1.0, 2.0)]
    with torch.no_grad():
        original = [model(x).numpy() for x in probes]
    # With the fixed 148-frame input, the TDNN stride leaves 74 frames. The
    # single ceil-mode segment pool is exactly the mean of those 74 frames.
    def fixed_segment_mean(self, x, seg_len=100, stype='avg'):
        if x.shape[-1] > seg_len or stype != 'avg':
            raise ValueError('Fixed CAM++ export requires a single average-pooled segment')
        return x.mean(-1, keepdim=True).expand_as(x)
    CAMLayer.seg_pooling = fixed_segment_mean
    # flatten is the same contiguous reshape, without a traced aten::Int(size)
    # that coremltools 9 cannot cast under the installed NumPy version.
    def flattened_head(self, x):
        out = torch.nn.functional.relu(self.bn1(self.conv1(x.unsqueeze(1))))
        out = self.layer2(self.layer1(out))
        out = torch.nn.functional.relu(self.bn2(self.conv2(out)))
        return out.flatten(1, 2)
    FCM.forward = flattened_head
    with torch.no_grad():
        patched = [model(x).numpy() for x in probes]
        patch_error = max(float(np.max(np.abs(a-b))) for a,b in zip(original,patched))
        if patch_error > 1e-4:
            raise RuntimeError(f'Pooling rewrite changed the checkpoint output: {patch_error}')
        traced = torch.jit.trace(model, probes[1])
    converted = ct.convert(traced, inputs=[ct.TensorType(name='features', shape=(1,148,80), dtype=np.float32)],
                           outputs=[ct.TensorType(name='embedding', dtype=np.float32)],
                           convert_to='mlprogram', minimum_deployment_target=ct.target.iOS16,
                           compute_precision=ct.precision.FLOAT32, compute_units=ct.ComputeUnit.CPU_ONLY)
    weight_sha = hashlib.sha256(args.checkpoint.read_bytes()).hexdigest()
    identity = hashlib.sha256((weight_sha + '|campplus-148-fp32|kaldi-povey-cmn-v1').encode()).hexdigest()
    converted.short_description = 'CAM++ speaker embedding: 16 kHz mono, 1.5s, Kaldi Povey CMN, 192D. Not authentication.'
    converted.author = '3D-Speaker / Alibaba; Core ML packaging by Recording Helper'
    converted.license = 'Apache-2.0 (3D-Speaker CAM++ source and checkpoint)'
    converted.user_defined_metadata['voice_model_id'] = identity
    path = args.output / 'CAMPPlus.mlpackage'
    converted.save(str(path))
    rows=[]
    for i,(x,reference) in enumerate(zip(probes, original)):
        actual = converted.predict({'features':x.numpy()})['embedding']
        cosine=float(np.dot(actual.ravel(),reference.ravel())/(np.linalg.norm(actual)*np.linalg.norm(reference)))
        rel=float(np.linalg.norm(actual-reference)/np.linalg.norm(reference))
        if not np.isfinite(actual).all() or cosine<0.9999 or rel>0.001:
            raise RuntimeError(f'Core ML parity rejected: cosine={cosine}, relative_l2={rel}')
        x.numpy().astype('<f4').tofile(args.evidence/f'features-{i}.bin')
        reference.astype('<f4').tofile(args.evidence/f'embedding-{i}.bin')
        rows.append({'probe':i,'cosine':cosine,'relative_l2':rel})
    metadata={'id':identity,'weights_sha256':weight_sha,'model':'iic/speech_campplus_sv_zh-cn_16k-common',
              'source':'https://modelscope.cn/models/iic/speech_campplus_sv_zh-cn_16k-common',
              'input_shape':[1,148,80],'output_shape':[1,192], 'frontend':'kaldi-povey-cmn-v1',
              'compute_units':'cpuOnly','precision':'float32'}
    (args.output/'voice-model.json').write_text(json.dumps(metadata,indent=2)+'\n')
    (args.evidence/'conversion.json').write_text(json.dumps({'model':metadata,'pooling_rewrite_max_abs':patch_error,
                                                          'coreml_vs_pytorch':rows},indent=2)+'\n')
    print(json.dumps({'status':'verified','model_id':identity,'package':str(path),'parity':rows}),flush=True)


if __name__ == '__main__':
    main()
