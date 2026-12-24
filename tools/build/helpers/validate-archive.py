import stat
import subprocess
import sys
from pathlib import Path
from xml.etree import ElementTree


SCRIPT_MODES = {
    'preinstall': 0o755,
    'postinstall': 0o755,
    'postinstall-lib.sh': 0o644,
    'pkg.conf': 0o644,
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate_package_info(path, identifier, location, minimum_macos, version, payload_count):
    info = ElementTree.parse(path).getroot()
    require(info.tag == 'pkg-info', 'PackageInfo has no pkg-info root element')
    for attribute, expected in {
        'identifier': identifier,
        'install-location': location,
        'minimumSystemVersion': minimum_macos,
        'version': version,
        'relocatable': 'false',
        'auth': 'root',
    }.items():
        value = info.get(attribute)
        require(value == expected, f'PackageInfo {attribute} is {value!r}, expected {expected!r}')
    relocations = info.findall('relocate')
    require(len(relocations) == 1 and not len(relocations[0]), 'PackageInfo permits relocation')
    payload = info.findall('payload')
    require(len(payload) == 1 and payload[0].get('numberOfFiles') == str(payload_count),
            f'PackageInfo must count all {payload_count} payload paths')
    scripts = info.findall('scripts')
    require(len(scripts) == 1, 'PackageInfo must have one scripts element')
    hooks = [(hook.tag, hook.get('file')) for hook in scripts[0]]
    require(sorted(hooks, key=lambda hook: hook[0]) == [('postinstall', './postinstall'), ('preinstall', './preinstall')],
            'PackageInfo must reference exactly ./preinstall and ./postinstall')


def validate_scripts(directory, staged_scripts, source_scripts):
    entries = {path.name for path in directory.iterdir()}
    require(entries == SCRIPT_MODES.keys(), f'Package script entries differ: {sorted(entries ^ SCRIPT_MODES.keys())}')
    for name, permissions in SCRIPT_MODES.items():
        script = directory / name
        mode = script.lstat().st_mode
        require(stat.S_ISREG(mode) and stat.S_IMODE(mode) == permissions,
                f'Package script {name} must be a regular file with mode {permissions:04o}')
        expected = staged_scripts / name if name == 'pkg.conf' else source_scripts / name
        require(script.read_bytes() == expected.read_bytes(), f'Package script {name} differs from {expected}')


def read_bom(path):
    report = subprocess.check_output(['/usr/bin/lsbom', str(path)], text=True)
    entries = {}
    for line in report.splitlines():
        name, mode_text, owner, *_ = line.split('\t')
        mode = int(mode_text, 8)
        require(name not in entries, f'Duplicate BOM path {name!r}')
        require(owner == '0/0', f'BOM entry {name!r} is owned by {owner}, expected root:wheel')
        require(not mode & 0o022, f'BOM entry {name!r} permits group or other write access')
        if stat.S_ISDIR(mode):
            require(mode & 0o005 == 0o005, f'BOM directory {name!r} is not readable and searchable by all users')
        elif stat.S_ISREG(mode):
            require(mode & 0o004 and bool(mode & 0o100) == bool(mode & 0o001),
                    f'BOM file {name!r} has incorrect read or execute permissions')
        else:
            require(stat.S_ISLNK(mode), f'BOM entry {name!r} has an unexpected file type')
        entries[name] = mode
    return entries


def validate_payload(directory, incoming, app_agent, daemon_agent, commands):
    listing = subprocess.check_output(['/usr/bin/tar', '-tf', str(directory / 'Payload')], text=True)
    paths = listing.splitlines()
    require(len(paths) == len(set(paths)), 'Payload contains duplicate paths')
    bom = read_bom(directory / 'Bom')
    require(set(paths) == bom.keys(), 'Payload and BOM list different paths')

    incoming_path = f'./{incoming}'
    app_path = f'{incoming_path}/Shisa.app'
    for name in paths:
        require(name in ('.', incoming_path, app_path) or name.startswith(app_path + '/'),
                f'Payload path {name!r} is outside {app_path}')
        parts = name.split('/')[1:]
        require(all(part not in ('', '.', '..') and not part.startswith('._') for part in parts),
                f'Payload path {name!r} contains an invalid component or AppleDouble file')
    for directory_path in ('.', incoming_path, app_path):
        require(stat.S_ISDIR(bom.get(directory_path, 0)), f'Payload is missing directory {directory_path}')

    resources = (
        'Contents/Info.plist',
        f'Contents/Library/LaunchAgents/{app_agent}.plist',
        f'Contents/Library/LaunchAgents/{daemon_agent}.plist',
        'Contents/Resources/pkg/postinstall-lib.sh',
        'Contents/Resources/shisa.1',
    )
    executables = (
        'Contents/MacOS/Shisa',
        'Contents/Helpers/ShisaLauncher.app/Contents/MacOS/ShisaLauncher',
        'Contents/Helpers/ShisaDaemon.app/Contents/MacOS/shisad',
        'Contents/Extensions/ShisaFS.appex/Contents/MacOS/ShisaFS',
        'Contents/Helpers/shisa-verify-release',
        'Contents/Resources/uninstall-root.sh',
        *(f'Contents/Helpers/{command}' for command in commands.split()),
    )
    for relative_path in (*resources, *executables):
        mode = bom.get(f'{app_path}/{relative_path}', 0)
        require(stat.S_ISREG(mode), f'Payload is missing regular file {relative_path}')
    for relative_path in executables:
        require(bom[f'{app_path}/{relative_path}'] & 0o111 == 0o111,
                f'Payload file {relative_path} must be executable by all users')
    return len(paths)


def main():
    expanded, staged_scripts, source_scripts, identifier, location, minimum_macos, version, incoming, app_agent, daemon_agent, commands = sys.argv[1:]
    directory = Path(expanded)
    try:
        validate_scripts(directory / 'Scripts', Path(staged_scripts), Path(source_scripts))
        count = validate_payload(directory, incoming, app_agent, daemon_agent, commands)
        validate_package_info(directory / 'PackageInfo', identifier, location, minimum_macos, version, count)
    except (OSError, ValueError, ElementTree.ParseError, subprocess.CalledProcessError) as error:
        sys.exit(f'Invalid installer archive: {error}')


if __name__ == '__main__':
    main()
