#!/usr/bin/env python3
import hashlib
import plistlib
import re
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from uuid import UUID


def select_signing_inputs(keychain: str, output: Path, team: str, app: str, names: list[str]) -> str:
    expected = {app + suffix: name for suffix, name in zip(('', '.daemon', '.fs'), names) if name}
    if len(set(expected.values())) != len(expected):
        raise ValueError('Each target needs a different provisioning profile name')

    listing = subprocess.check_output(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning', keychain], text=True)
    developer_ids = set(re.findall(rf'([0-9A-F]{{40}}) "Developer ID Application: [^\n]* \({team}\)"', listing))
    if not developer_ids:
        raise ValueError(f'The keychain has no usable Developer ID Application identity for team {team}')

    folders = ('Library/Developer/Xcode/UserData/Provisioning Profiles', 'Library/MobileDevice/Provisioning Profiles')
    profiles = {}
    now = datetime.now(timezone.utc)
    for folder in folders:
        for path in (Path.home() / folder).glob('*.provisionprofile'):
            decoded = subprocess.run(['/usr/bin/security', 'cms', '-D', '-i', str(path)], capture_output=True)
            if decoded.returncode:
                continue
            profile = plistlib.loads(decoded.stdout)
            if profile.get('TeamIdentifier') != [team]:
                continue
            full_id = profile.get('Entitlements', {}).get('com.apple.application-identifier', '')
            if not full_id.startswith(team + '.'):
                continue
            identifier = full_id[len(team) + 1:]
            if identifier not in expected or profile.get('Name') != expected[identifier]:
                continue
            if profile['ExpirationDate'].replace(tzinfo=timezone.utc) <= now:
                continue
            certificates = {hashlib.sha1(cert).hexdigest().upper() for cert in profile['DeveloperCertificates']}
            usable = developer_ids & certificates
            if not usable:
                continue
            uuid = str(UUID(profile['UUID'])).upper()
            if identifier in profiles and profiles[identifier][0] != uuid:
                raise ValueError(f'Multiple usable profiles named {expected[identifier]} for {identifier}')
            profiles[identifier] = (uuid, path, usable)

    missing = [f'{name} ({identifier})' for identifier, name in expected.items() if identifier not in profiles]
    if missing:
        raise ValueError(f'Missing usable provisioning profiles for team {team}: {", ".join(missing)}')
    identities = developer_ids.intersection(*(usable for _, _, usable in profiles.values()))
    if len(identities) != 1:
        raise ValueError('The profiles must authorize exactly one common Developer ID Application identity')
    for uuid, path, _ in profiles.values():
        shutil.copyfile(path, output / (uuid + '.provisionprofile'))
    return identities.pop()


if __name__ == '__main__':
    try:
        keychain, output, team, app, *names = sys.argv[1:]
        print(select_signing_inputs(keychain, Path(output), team, app, names))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
