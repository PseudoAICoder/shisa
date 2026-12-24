import json
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path
from xml.parsers.expat import ExpatError


BUNDLE_SUFFIXES = {
    'Shisa': '',
    'ShisaDaemon': '.daemon',
    'ShisaFS': '.fs',
    'ShisaLauncher': '.launcher',
    'ShisaCLI': '.cli',
    'ShisaVerifyRelease': '.verify-release',
}
GROUPS = 'com.apple.security.application-groups'
FS_MODULE = 'com.apple.developer.fskit.fsmodule'
BUILD_REFERENCE = re.compile(r'\$\(([A-Z_][A-Z_0-9]*)\)')
GENERATOR_REFERENCE = re.compile(r'\$\{(?:SHISA_GEN_[^}]+|SHISA_PACKAGE_ROOT|SHISA_GENERATED_SETTINGS)\}')


def check(label, actual, expected):
    if type(actual) is not type(expected) or actual != expected:
        raise ValueError(f'{label}: expected {expected!r}, got {actual!r}')


def expand(value, settings, chain=()):
    if not isinstance(value, str):
        raise ValueError(f'expected an Xcode build setting string, got {value!r}')

    def resolve(match):
        name = match[1]
        if name not in settings or name in chain:
            raise ValueError(f'cannot resolve {match[0]} in {value!r}')
        return expand(settings[name], settings, chain + (name,))

    return BUILD_REFERENCE.sub(resolve, value)


def read_plist(path):
    try:
        data = path.read_bytes()
        if GENERATOR_REFERENCE.search(data.decode('utf-8', errors='replace')):
            raise ValueError('contains an unresolved XcodeGen setting')
        value = plistlib.loads(data)
        if not isinstance(value, dict):
            raise ValueError('expected a property list dictionary')
        return value
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError) as error:
        raise ValueError(f'{path}: {error}') from error


def validate_target(name, app_id, settings, expected, profile, directory):
    label = f'{settings["CONFIGURATION"]} {name}'
    for key in ('PRODUCT_BUNDLE_IDENTIFIER', 'DEVELOPMENT_TEAM', 'CODE_SIGN_STYLE'):
        check(f'{label} {key}', expand(settings[key], settings), expected[key])
    check(f'{label} provisioning profile', expand(settings.get('PROVISIONING_PROFILE_SPECIFIER', ''), settings), profile)

    if name != 'ShisaVerifyRelease':
        path = directory / f'{name}-Info.plist'
        check(f'{label} Info.plist path', Path(expand(settings['INFOPLIST_FILE'], settings)), path)
        info = read_plist(path)
        for key in ('CFBundleIdentifier', 'ShisaTeamIdentifier', 'ShisaBaseBundleIdentifier'):
            check(f'{label} {path.name} {key}', expand(info[key], settings), expected[key])
        for key in ('CFBundleExecutable', 'CFBundleName', 'CFBundleShortVersionString', 'CFBundleVersion'):
            if not isinstance(info.get(key), str) or not info[key].strip():
                raise ValueError(f'{label} {path.name} {key}: expected a nonempty string')

    if name in ('Shisa', 'ShisaDaemon'):
        check(f'{label} security epoch', expand(info['ShisaSecurityEpoch'], settings), expected['ShisaSecurityEpoch'])
        if name == 'ShisaDaemon':
            check(f'{label} previous security epoch', expand(info['ShisaPreviousSecurityEpoch'], settings),
                  expected['ShisaPreviousSecurityEpoch'])

    if name == 'ShisaCLI':
        check(f'{label} embedded Info.plist', settings.get('CREATE_INFOPLIST_SECTION_IN_BINARY'), 'YES')
    elif name == 'Shisa':
        for key in ('SUFeedURL', 'SUPublicEDKey', 'ShisaReleaseChannel', 'ShisaProductionFeedURL', 'ShisaStagingFeedURL'):
            check(f'{label} {key}', expand(info[key], settings), expected[key])
    elif name == 'ShisaFS':
        fs = info.get('EXAppExtensionAttributes')
        if not isinstance(fs, dict):
            raise ValueError(f'{label} {path.name} EXAppExtensionAttributes: expected a property list dictionary')
        check(f'{label} extension point', fs.get('EXExtensionPointIdentifier'), 'com.apple.fskit.fsmodule')
        check(f'{label} FSShortName', expand(fs['FSShortName'], settings), expected['FSShortName'])

    if name in ('Shisa', 'ShisaDaemon', 'ShisaFS'):
        entitlement_path = Path(expand(settings['CODE_SIGN_ENTITLEMENTS'], settings))
        if name != 'ShisaDaemon':
            check(f'{label} entitlement path', entitlement_path, directory / f'{name}.entitlements')
        entitlements = read_plist(entitlement_path)
        group = f'{expected["ShisaTeamIdentifier"]}.{app_id}'
        actual_groups = [expand(value, settings) for value in entitlements[GROUPS]]
        check(f'{label} application groups', actual_groups, [group])
        if name == 'ShisaFS':
            check(f'{label} FSKit entitlement', entitlements.get(FS_MODULE), True)
            check(f'{label} App Sandbox entitlement', entitlements.get('com.apple.security.app-sandbox'), True)
        elif name == 'ShisaDaemon':
            epochs = [settings['SHISA_EPOCH']]
            if settings['SHISA_PREVIOUS_EPOCH']:
                epochs.append(settings['SHISA_PREVIOUS_EPOCH'])
            keychain_groups = [expand(value, settings) for value in entitlements['keychain-access-groups']]
            check(f'{label} keychain groups', keychain_groups, [f'{group}.e{epoch}' for epoch in epochs])


def validate_project(project, env):
    project_file = project / 'project.pbxproj'
    if placeholder := GENERATOR_REFERENCE.search(project_file.read_text()):
        raise ValueError(f'{project_file}: unresolved XcodeGen setting {placeholder[0]}')
    converted = subprocess.run(
        ['/usr/bin/plutil', '-convert', 'json', '-o', '-', str(project_file)],
        check=True, capture_output=True, text=True,
    )
    project_definition = json.loads(converted.stdout)
    objects = project_definition['objects']
    root_object = objects[project_definition['rootObject']]

    def configurations(obj):
        keys = objects[obj['buildConfigurationList']]['buildConfigurations']
        settings = {objects[key]['name']: objects[key]['buildSettings'] for key in keys}
        check('build configurations', sorted(settings), ['Debug', 'Release'])
        return settings

    targets = {objects[key]['name']: configurations(objects[key]) for key in root_object['targets']}
    check('project targets', sorted(targets), sorted(BUNDLE_SUFFIXES))
    project_settings = configurations(root_object)
    directory = Path(env['SHISA_GENERATED_SETTINGS'])
    team = env['SHISA_GEN_TEAM']
    bundle_id = env['SHISA_GEN_BUNDLE_ID']

    for configuration, project_values in project_settings.items():
        variant = configuration.upper()
        app_id = bundle_id + ('.debug' if configuration == 'Debug' else '')
        profiles = {
            'Shisa': env['SHISA_GEN_RELEASE_APP_PROFILE'] if configuration == 'Release' else '',
            'ShisaDaemon': env[f'SHISA_GEN_{variant}_DAEMON_PROFILE'],
            'ShisaFS': env[f'SHISA_GEN_{variant}_FS_PROFILE'],
        }
        expected = {
            'ShisaSecurityEpoch': env[f'SHISA_GEN_{variant}_EPOCH'],
            'ShisaPreviousSecurityEpoch': env[f'SHISA_GEN_{variant}_PREVIOUS_EPOCH'],
            'ShisaTeamIdentifier': team,
            'ShisaBaseBundleIdentifier': bundle_id,
            'DEVELOPMENT_TEAM': team,
            'CODE_SIGN_STYLE': 'Manual',
            'FSShortName': env[f'SHISA_GEN_{variant}_FS_NAME'],
            'ShisaReleaseChannel': env['SHISA_GEN_CHANNEL'],
            'ShisaProductionFeedURL': env[f'SHISA_GEN_{variant}_PRODUCTION_URL'],
            'ShisaStagingFeedURL': env[f'SHISA_GEN_{variant}_STAGING_URL'],
            'SUFeedURL': env[f'SHISA_GEN_{variant}_FEED_URL'],
            'SUPublicEDKey': env[f'SHISA_GEN_{variant}_FEED_KEY'],
        }

        for name, suffix in BUNDLE_SUFFIXES.items():
            settings = {**project_values, **targets[name][configuration], 'CONFIGURATION': configuration}
            check(f'{configuration} {name} signing keychain',
                  expand(settings['SHISA_CODESIGN_KEYCHAIN'], settings),
                  env[f'SHISA_GEN_{variant}_APPLICATION_KEYCHAIN'])
            for key in ('CODE_SIGNING_ALLOWED', 'CODE_SIGNING_REQUIRED'):
                enabled = 'NO' if project.stem == 'ShisaCompile' else 'YES'
                check(f'{configuration} {name} {key}', settings.get(key, 'YES'), enabled)
            identifier = app_id + suffix
            target_expected = {**expected, 'PRODUCT_BUNDLE_IDENTIFIER': identifier, 'CFBundleIdentifier': identifier}
            try:
                validate_target(name, app_id, settings, target_expected, profiles.get(name, ''), directory)
            except (KeyError, TypeError) as error:
                raise ValueError(f'{configuration} {name}: invalid property list or build setting: {error}') from error


if __name__ == '__main__':
    project = Path(sys.argv[1])
    try:
        validate_project(project, os.environ)
    except subprocess.CalledProcessError as error:
        diagnostic = error.stderr.strip() or error.stdout.strip()
        sys.exit(f'{project}: cannot parse Xcode project: {diagnostic}')
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f'{project}: invalid generated settings: {error}')
