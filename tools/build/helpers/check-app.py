import argparse
import hashlib
import json
import plistlib
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit
from xml.parsers.expat import ExpatError


CODESIGN = '/usr/bin/codesign'
APP_GROUPS = 'com.apple.security.application-groups'
KEYCHAIN_GROUPS = 'keychain-access-groups'


def run(*command):
    result = subprocess.run(command, capture_output=True)
    if result.returncode:
        details = (result.stderr or result.stdout).decode(errors='replace').strip()
        raise ValueError(f'{command[0]} {command[-1]} failed ({result.returncode}): {details}')
    return result


def check(label, actual, expected):
    if type(actual) is not type(expected) or actual != expected:
        raise ValueError(f'{label}: expected {expected!r}, got {actual!r}')


def check_plist(label, actual, expected):
    if plistlib.dumps(actual) != plistlib.dumps(expected):
        raise ValueError(f'{label}: expected {expected!r}, got {actual!r}')


def read_plist(data, label):
    try:
        result = plistlib.loads(data)
    except (plistlib.InvalidFileException, ExpatError) as error:
        raise ValueError(f'{label}: invalid property list: {error}') from error
    if not isinstance(result, dict):
        raise ValueError(f'{label}: expected a property list dictionary')
    return result


def architectures(binary):
    result = run('/usr/bin/lipo', '-archs', binary).stdout.decode().split()
    if not result:
        raise ValueError(f'{binary}: missing Mach-O architecture')
    return result


def signing_certificate(path, arch):
    with tempfile.TemporaryDirectory() as directory:
        prefix = Path(directory) / 'certificate'
        run(CODESIGN, '--display', '--architecture', arch, f'--extract-certificates={prefix}', path)
        leaf = prefix.with_name(prefix.name + '0')
        certificate = leaf.read_bytes() if leaf.is_file() else b''
        if not certificate:
            raise ValueError(f'{path} ({arch}): missing signing certificate')
        return certificate


def check_signature(path, binary, requirement, expected_entitlements, certificate):
    run(CODESIGN, '--verify', '--strict', '-R', '=' + requirement, path)
    for arch in architectures(binary):
        label = f'{path} ({arch})'
        if signing_certificate(path, arch) != certificate:
            raise ValueError(f'{label}: signing certificate does not match the app')
        display = run(CODESIGN, '--display', '--verbose=4', '--architecture', arch, '--entitlements', '-', '--xml', path)
        details = display.stderr.decode(errors='replace')
        flags = next((line.split('flags=', 1)[1].split()[0] for line in details.splitlines()
                      if line.startswith('CodeDirectory ') and 'flags=' in line), '')
        if 'runtime' not in flags.partition('(')[2].rstrip(')').split(','):
            raise ValueError(f'{label}: hardened runtime is off')
        if 'invalid entitlements blob' in details:
            raise ValueError(f'{label}: contains invalid signed entitlements')
        actual = read_plist(display.stdout, label) if display.stdout else {}
        check_plist(f'{label} entitlements', actual, expected_entitlements)


def profile_entitlements(team, identifier):
    return {
        'com.apple.application-identifier': f'{team}.{identifier}',
        'com.apple.developer.team-identifier': team,
    }


def check_profile(path, team, identifier, certificate):
    if path.is_symlink():
        raise ValueError(f'{path}: expected an embedded provisioning profile file')
    profile = read_plist(run('/usr/bin/security', 'cms', '-D', '-i', path).stdout, path)
    check(f'{path} team', profile.get('TeamIdentifier'), [team])
    check(f'{path} application identifier', profile.get('Entitlements', {}).get('com.apple.application-identifier'),
          f'{team}.{identifier}')
    expiration = profile.get('ExpirationDate')
    if not isinstance(expiration, datetime) or expiration.replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc):
        raise ValueError(f'{path}: profile has expired or has no expiration date')
    certificates = profile.get('DeveloperCertificates', [])
    if not isinstance(certificates, list) or certificate not in certificates:
        raise ValueError(f'{path}: profile does not authorize the selected signing certificate')


def check_info(path, info, team, base, identifier):
    for key, expected in (
        ('CFBundleIdentifier', identifier),
        ('ShisaTeamIdentifier', team),
        ('ShisaBaseBundleIdentifier', base),
    ):
        check(f'{path} {key}', info.get(key), expected)


def check_agents(app, team, identifier):
    folder = app / 'Contents/Library/LaunchAgents'
    programs = {
        f'{identifier}.app': 'Contents/MacOS/Shisa',
        f'{identifier}.daemon': 'Contents/Helpers/ShisaDaemon.app/Contents/MacOS/shisad',
    }
    check(f'{folder} agent files', sorted(file.name for file in folder.glob('*.plist')),
          sorted(f'{label}.plist' for label in programs))
    for label, program in programs.items():
        path = folder / f'{label}.plist'
        info = read_plist(path.read_bytes(), path)
        expected = {
            'Label': label,
            'BundleProgram': program,
            'RunAtLoad': True,
            'KeepAlive': label.endswith('.daemon'),
            'MachServices': {f'{team}.{label}': True},
            'AssociatedBundleIdentifiers': [identifier],
        }
        if label.endswith('.app'):
            expected.update(LimitLoadToSessionType='Aqua', AbandonProcessGroup=True)
        check_plist(path, {key: info[key] for key in expected if key in info}, expected)
        executable = app / program
        if not executable.is_file() or not executable.stat().st_mode & 0o111:
            raise ValueError(f'{path}: BundleProgram is not executable: {executable}')


def check_libraries(app):
    frameworks = (app / 'Contents/Frameworks').resolve()
    for binary in app.rglob('*'):
        if binary.is_symlink() or not binary.is_file() or not binary.stat().st_mode & 0o111:
            continue
        if not run('/usr/bin/file', '-b', binary).stdout.startswith(b'Mach-O'):
            continue
        dependencies = run('/usr/bin/otool', '-arch', 'all', '-L', binary).stdout.decode()
        for line in dependencies.splitlines():
            if not line.startswith('\t'):
                continue
            library = line.strip().partition(' (compatibility version ')[0]
            parts = PurePosixPath(library).parts
            if library.startswith(('/usr/lib/', '/System/Library/')) and '..' not in parts:
                continue
            if library.startswith('@rpath/') and len(parts) >= 3 and parts[1].endswith('.framework'):
                target = frameworks.joinpath(*parts[1:]).resolve()
                if target.is_file() and target.is_relative_to(frameworks):
                    continue
            raise ValueError(f'{binary}: linked library is outside the allowed system and bundle paths: {library}')


def validate(args):
    root = Path(__file__).resolve().parents[3]
    app = args.app
    contents = app / 'Contents'
    team = args.team
    base = args.bundle_id
    identifier = base + ('.debug' if args.flavor == 'debug' else '')
    app_group = f'{team}.{identifier}'
    run(CODESIGN, '--verify', '--deep', '--strict', app)
    app_binary = contents / 'MacOS/Shisa'
    certificate = signing_certificate(app, architectures(app_binary)[0])
    if args.certificate_sha256 is not None:
        fingerprint = hashlib.sha256(certificate).hexdigest().upper()
        check(f'{app} signing certificate SHA-256', fingerprint, args.certificate_sha256)
    signer = (
        f'anchor apple generic and certificate leaf[subject.OU] = "{team}" and '
        'certificate leaf[field.1.2.840.113635.100.6.1.13]'
    )

    daemon = contents / 'Helpers/ShisaDaemon.app'
    extension = contents / 'Extensions/ShisaFS.appex'
    launcher = contents / 'Helpers/ShisaLauncher.app'
    cli = contents / 'Helpers/shisa'
    verifier = contents / 'Helpers/shisa-verify-release'
    profiles = [
        (app, identifier, args.flavor == 'release'),
        (daemon, identifier + '.daemon', True),
        (extension, identifier + '.fs', True),
        (launcher, identifier + '.launcher', False),
    ]
    for bundle, bundle_id, required in profiles:
        profile = bundle / 'Contents/embedded.provisionprofile'
        if required:
            check_profile(profile, team, bundle_id, certificate)
        elif profile.exists() or profile.is_symlink():
            raise ValueError(f'{bundle}: unexpected embedded provisioning profile')
        path = bundle / 'Contents/Info.plist'
        check_info(path, read_plist(path.read_bytes(), path), team, base, bundle_id)

    app_entitlements = {APP_GROUPS: [app_group]}
    if args.flavor == 'release':
        app_entitlements.update(profile_entitlements(team, identifier))
    epochs = [epoch for epoch in (args.epoch, args.previous_epoch) if epoch]
    daemon_entitlements = {
        **profile_entitlements(team, identifier + '.daemon'),
        APP_GROUPS: [app_group],
        KEYCHAIN_GROUPS: [f'{app_group}.e{epoch}' for epoch in epochs],
    }
    fs_entitlements = {
        **profile_entitlements(team, identifier + '.fs'),
        APP_GROUPS: [app_group],
        'com.apple.developer.fskit.fsmodule': True,
        'com.apple.security.app-sandbox': True,
    }
    components = [
        (app, app_binary, '', app_entitlements),
        (daemon, daemon / 'Contents/MacOS/shisad', '.daemon', daemon_entitlements),
        (extension, extension / 'Contents/MacOS/ShisaFS', '.fs', fs_entitlements),
        (launcher, launcher / 'Contents/MacOS/ShisaLauncher', '.launcher', {}),
        (cli, cli, '.cli', {}),
        (verifier, verifier, '.verify-release', {}),
    ]
    for path, binary, suffix, entitlements in components:
        check_signature(path, binary, f'{signer} and identifier "{identifier}{suffix}"', entitlements, certificate)

    for arch in architectures(cli):
        info = run('/usr/bin/otool', '-arch', arch, '-P', cli).stdout
        start, end = info.find(b'<plist'), info.find(b'</plist>')
        if start < 0 or end < 0:
            raise ValueError(f'{cli} ({arch}): missing embedded Info.plist')
        check_info(cli, read_plist(info[start:end + len(b'</plist>')], cli), team, base, identifier + '.cli')

    app_info = contents / 'Info.plist'
    fs_info = extension / 'Contents/Info.plist'
    fs = read_plist(fs_info.read_bytes(), fs_info).get('EXAppExtensionAttributes')
    if not isinstance(fs, dict):
        raise ValueError(f'{fs_info}: expected an EXAppExtensionAttributes dictionary')
    check(f'{fs_info} FSShortName', fs.get('FSShortName'), args.fs_name)
    check(f'{fs_info} EXExtensionPointIdentifier', fs.get('EXExtensionPointIdentifier'),
          'com.apple.fskit.fsmodule')

    check_agents(app, team, identifier)

    framework = contents / 'Frameworks/Sparkle.framework'
    sparkle = framework / 'Versions/B'
    for directory in (framework, sparkle):
        xpc_services = directory / 'XPCServices'
        if xpc_services.exists() or xpc_services.is_symlink():
            raise ValueError(f'{xpc_services}: unexpected Sparkle services')
    autoupdate = sparkle / 'Autoupdate'
    updater = sparkle / 'Updater.app'
    check_signature(framework, sparkle / 'Sparkle', signer, {}, certificate)
    check_signature(autoupdate, autoupdate, signer, {}, certificate)
    check_signature(updater, updater / 'Contents/MacOS/Updater', signer, {}, certificate)

    info = read_plist(app_info.read_bytes(), app_info)
    for key in ('SURequireSignedFeed', 'SUVerifyUpdateBeforeExtraction', 'SUEnableAutomaticChecks'):
        check(f'{app_info} {key}', info.get(key), True)
    check(f'{app_info} ShisaReleaseChannel', info.get('ShisaReleaseChannel', ''), args.channel)
    for key, expected in [('ShisaProductionFeedURL', args.production_url), ('ShisaStagingFeedURL', args.staging_url)]:
        check(f'{app_info} {key}', info.get(key, ''), expected)
        if expected:
            url = urlsplit(expected)
            if (url.scheme not in ('https', 'http') or (args.flavor == 'release' and url.scheme != 'https')
                    or not url.hostname or url.username is not None or url.query or url.fragment
                    or not expected.endswith('/appcast.xml')):
                raise ValueError(f'{app_info}: invalid {key}')
    check('Selected feed', args.feed_url, args.production_url if args.channel == 'production' else args.staging_url)
    check(f'{app_info} SUFeedURL', info.get('SUFeedURL', ''), args.feed_url)
    check(f'{app_info} SUPublicEDKey', info.get('SUPublicEDKey', ''), args.feed_key)
    if args.feed_url and args.flavor == 'release':
        url = urlsplit(args.feed_url)
        if url.scheme != 'https' or not url.hostname:
            raise ValueError(f'{app_info}: Release SUFeedURL must be an HTTPS URL')

    manifest = contents / 'Resources/manifest-keys.json'
    keys = manifest.read_bytes()
    if keys != args.manifest_keys.read_bytes():
        raise ValueError(f'{manifest}: differs from {args.manifest_keys}')
    public_keys = json.loads(keys)
    for role in ('manifest', 'recovery'):
        for kind in ('ecdsa', 'mldsa'):
            key = public_keys[role][kind]
            if not isinstance(key, str) or not key:
                raise ValueError(f'{manifest}: missing {role}.{kind}')
    if not args.feed_url:
        check(f'{manifest} placeholder', public_keys.get('placeholder'), True)

    for relative in ('uninstall-root.sh', 'pkg/postinstall-lib.sh'):
        bundled = contents / 'Resources' / relative
        source = root / 'Sources/scripts' / relative
        if bundled.read_bytes() != source.read_bytes():
            raise ValueError(f'{bundled}: differs from {source}')
    if not (contents / 'Resources/uninstall-root.sh').stat().st_mode & 0o111:
        raise ValueError(f'{contents / "Resources/uninstall-root.sh"}: is not executable')

    check_libraries(app)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='Verify the signed Shisa app and its components.')
    parser.add_argument('app', type=Path)
    parser.add_argument('flavor', choices=('debug', 'release'))
    parser.add_argument('team')
    parser.add_argument('bundle_id')
    parser.add_argument('--certificate-sha256')
    parser.add_argument('epoch')
    parser.add_argument('previous_epoch')
    parser.add_argument('--channel', choices=('', 'production', 'staging'), required=True)
    parser.add_argument('--production-url', required=True)
    parser.add_argument('--staging-url', required=True)
    parser.add_argument('--feed-url', required=True)
    parser.add_argument('--feed-key', required=True)
    parser.add_argument('--fs-name', required=True)
    parser.add_argument('--manifest-keys', type=Path, required=True)
    args = parser.parse_args()
    try:
        validate(args)
    except (KeyError, OSError, TypeError, ValueError) as error:
        sys.exit(f'App check failed: {error}')
