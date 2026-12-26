#!/usr/bin/env python3
"""Package existing, licensed model artifacts; never downloads or converts weights.
Run on the authorized Mac. Output contains model assets, not application source.
"""
import argparse
import hashlib
import json
import pathlib
import shutil


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--kind', choices=['senseVoice', 'qwen'], required=True)
    parser.add_argument('--model', type=pathlib.Path, required=True)
    parser.add_argument('--tokens', type=pathlib.Path)
    parser.add_argument('--tables', type=pathlib.Path)
    parser.add_argument('--id', required=True)
    parser.add_argument('--name', required=True)
    parser.add_argument('--version', required=True)
    parser.add_argument('--license', required=True)
    parser.add_argument('--output', type=pathlib.Path, required=True)
    parser.add_argument('--base-url', help='Optional existing HTTPS asset directory; this tool does not publish files')
    args = parser.parse_args()
    if args.output.exists():
        raise SystemExit('Output exists; choose a new destination to preserve existing artifacts')
    if args.base_url and not args.base_url.startswith('https://'):
        raise SystemExit('--base-url must use HTTPS')
    if args.kind == 'senseVoice' and (not args.tokens or not args.tables or args.model.suffix != '.mlpackage'):
        raise SystemExit('SenseVoice requires .mlpackage, tokens.json and matching fbank_tables.bin')
    args.output.mkdir(parents=True)
    if args.kind == 'senseVoice':
        shutil.copytree(args.model, args.output / 'SenseVoice.mlpackage')
        shutil.copy2(args.tokens, args.output / 'tokens.json')
        shutil.copy2(args.tables, args.output / 'fbank_tables.bin')
    else:
        shutil.copy2(args.model, args.output / 'model.gguf')
    files = []
    for path in sorted(args.output.rglob('*')):
        if not path.is_file():
            continue
        relative = path.relative_to(args.output).as_posix()
        item = {'path': relative, 'bytes': path.stat().st_size, 'sha256': digest(path)}
        if args.base_url:
            from urllib.parse import quote
            item['url'] = args.base_url.rstrip('/') + '/' + quote(relative)
        files.append(item)
    manifest = {'schema': 1, 'id': args.id, 'name': args.name, 'version': args.version, 'license': args.license,
                'kind': args.kind, 'runtime': 'sensevoice-coreml-167x560-v1' if args.kind == 'senseVoice' else 'llama-qwen-chatml-v1',
                'minimumOS': 26, 'languages': ['zh-CN'] if args.kind == 'senseVoice' else [], 'files': files}
    (args.output / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print(json.dumps({'output': str(args.output), 'files': len(files), 'bytes': sum(x['bytes'] for x in files)}, ensure_ascii=False))


if __name__ == '__main__':
    main()
