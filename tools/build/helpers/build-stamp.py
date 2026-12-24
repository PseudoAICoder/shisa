import argparse
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path


SOURCE_PATHS = (
    'Apps', 'Sources', 'Package.swift', 'Package.resolved',
    'project.yml', 'project-compile.yml',
    'docs/user-guide.html', 'tools/build',
)


def source_files(root: Path) -> set[bytes]:
    if (root / '.git').exists():
        paths = subprocess.check_output(
            ['git', '-C', str(root), 'ls-files', '-z', '--cached', '--others',
             '--exclude-standard', '--', *SOURCE_PATHS]
        )
        return set(paths.split(b'\0')) - {b''}

    paths = set()
    for name in SOURCE_PATHS:
        path = root / name
        candidates = path.rglob('*') if path.is_dir() else (path,)
        for candidate in candidates:
            relative = candidate.relative_to(root)
            if candidate.is_file() and '.DS_Store' not in relative.parts and '__pycache__' not in relative.parts:
                paths.add(os.fsencode(relative))
    return paths


def source_digest(root: Path, signing_config: Path) -> str:
    digest = hashlib.sha256(hashlib.sha256(signing_config.read_bytes()).digest())
    for name in sorted(source_files(root)):
        path = root / os.fsdecode(name)
        digest.update(name + b'\0')
        try:
            mode = path.stat().st_mode
        except FileNotFoundError:
            digest.update(b'missing\0')
            continue
        if not stat.S_ISREG(mode):
            raise ValueError(f'Build input is not a regular file: {path}')
        digest.update(b'executable\0' if mode & 0o111 else b'file\0')
        file_digest = hashlib.sha256()
        with path.open('rb') as source:
            while chunk := source.read(1 << 20):
                file_digest.update(chunk)
        digest.update(file_digest.digest())
    return digest.hexdigest()


def write_stamp(args):
    if re.fullmatch(r'[0-9a-f]{64}', args.before) is None or args.before != args.after:
        raise ValueError('The build inputs changed during the build. Run the build again.')
    if not args.app.is_dir():
        raise ValueError(f'The built app is missing: {args.app}')
    stamp = args.app.with_suffix('.app.sources')
    payload = {
        'schema': 1,
        'sources': args.before,
        'configuration': args.configuration,
        'team': args.team,
        'bundleID': args.bundle_id,
        'epoch': int(args.epoch),
        'previousEpoch': int(args.previous_epoch) if args.previous_epoch else None,
        'overrides': args.overrides,
    }
    output = tempfile.NamedTemporaryFile(
        mode='w', encoding='utf-8', dir=stamp.parent, prefix=f'.{stamp.name}.', delete=False
    )
    temporary = Path(output.name)
    try:
        with output:
            json.dump(payload, output, indent=2)
            output.write('\n')
        temporary.replace(stamp)
    finally:
        temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest='command', required=True)
    snapshot = commands.add_parser('snapshot')
    snapshot.add_argument('root', type=Path)
    snapshot.add_argument('signing_config', type=Path)
    write = commands.add_parser('write')
    write.add_argument('app', type=Path)
    for name in ('before', 'after', 'configuration', 'team', 'bundle_id', 'epoch', 'previous_epoch'):
        write.add_argument(name)
    write.add_argument('overrides', nargs='*')
    args = parser.parse_args()

    try:
        if args.command == 'snapshot':
            print(source_digest(args.root, args.signing_config))
        else:
            write_stamp(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'Build stamp: {error}')


if __name__ == '__main__':
    main()
