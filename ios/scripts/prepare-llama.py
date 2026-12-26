#!/usr/bin/env python3
"""Stage an already-built llama runtime with its matching headers. Run on the build Mac.
Does not fetch code, compile, or alter the supplied library/source. Native artifacts stay out of Git.
"""
import argparse
import hashlib
import json
import pathlib
import shutil
import tempfile


def sha(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', type=pathlib.Path, required=True, help='Matching llama.cpp source tree')
    parser.add_argument('--library', type=pathlib.Path, required=True, help='Combined static archive built for this platform')
    parser.add_argument('--platform', choices=['iphoneos', 'iphonesimulator'], required=True)
    parser.add_argument('--sha256', required=True, help='Expected static archive SHA-256')
    args = parser.parse_args()
    root = pathlib.Path(__file__).resolve().parent.parent
    header = args.source / 'include/llama.h'
    text = header.read_text()
    if 'llama_batch_ext_init' not in text or 'llama_process(' not in text:
        raise SystemExit('Incompatible llama API: this bridge uses the batch_ext/process ABI')
    if sha(args.library) != args.sha256.lower():
        raise SystemExit('Native archive SHA-256 does not match; existing runtime unchanged')
    native = root / 'Native'
    native.mkdir(exist_ok=True)
    destination = native / args.platform
    if destination.exists():
        raise SystemExit('Runtime already exists; keep it or move it aside explicitly before installing another build')
    with tempfile.TemporaryDirectory(prefix='llama-stage-', dir=native) as temp:
        stage = pathlib.Path(temp) / args.platform
        stage.mkdir()
        shutil.copy2(args.library, stage / 'libllama.a')
        shutil.copytree(args.source / 'include', stage / 'include')
        shutil.copytree(args.source / 'ggml/include', stage / 'ggml-include')
        shutil.copy2(args.source / 'LICENSE', stage / 'LICENSE')
        receipt = {'platform': args.platform, 'library_sha256': args.sha256.lower(),
                   'headers': {str(p.relative_to(stage)): sha(p) for p in stage.rglob('*.h')},
                   'source_provenance': 'Supplied source snapshot; no upstream revision is inferred from an unversioned tree.'}
        (stage / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
        stage.rename(destination)
    print(json.dumps({'installed': str(destination), 'sha256': args.sha256.lower()}))


if __name__ == '__main__':
    main()
