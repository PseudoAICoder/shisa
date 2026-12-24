import configparser
import sys
from pathlib import Path


FIELDS = {
    'identity': ('apple_team_id', 'app_bundle_id_prefix'),
    'debug_profiles': ('daemon', 'file_system_extension'),
    'release_profiles': ('app', 'daemon', 'file_system_extension'),
    'keychains': ('debug_application', 'release_application', 'release_installer'),
    'official_updates': ('debug_feed_url', 'debug_feed_key', 'release_feed_url', 'release_feed_key'),
}


def read_signing_config(path: Path) -> list[str]:
    config = configparser.ConfigParser(interpolation=None)
    with path.open(encoding='utf-8') as stream:
        config.read_file(stream)

    if config.defaults():
        raise ValueError('The [DEFAULT] section cannot supply signing values')
    for section in config.sections():
        if section not in FIELDS:
            raise ValueError(f'Unknown section [{section}]')
        for field in config[section]:
            if field not in FIELDS[section]:
                raise ValueError(f'Unknown setting [{section}] {field}')

    values = []
    for section, fields in FIELDS.items():
        for field in fields:
            if not config.has_option(section, field) or not config[section][field].strip():
                raise ValueError(f'Missing required setting [{section}] {field}')
            value = config[section][field].strip()
            if any(ord(character) < 32 or ord(character) == 127 for character in value):
                raise ValueError(f'Setting [{section}] {field} must be on one line')
            if section == 'keychains':
                if value == 'login':
                    value = str(Path.home() / 'Library/Keychains/login.keychain-db')
                elif value.startswith(('/', '~/')):
                    value = str(Path(value).expanduser())
                else:
                    raise ValueError(f'Setting [{section}] {field} must be login or a full keychain path')
            values.append(value)
    return values


if __name__ == '__main__':
    path = Path(sys.argv[1])
    try:
        print(*read_signing_config(path), sep='\n')
    except (OSError, ValueError, configparser.Error) as error:
        sys.exit(f'{path}: {error}')
