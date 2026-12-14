#!/usr/bin/env python3
"""Inspect and edit Firstmate preferences, or print the startup configuration cue.

Usage:
    fm-configuration.py show
    fm-configuration.py set NAME --expect LOCAL_VERSION < new-value
    fm-configuration.py language
    fm-configuration.py startup [--invite]

`show` reports each distributed preference and language as JSON rows.
`set` consumes one complete value in the format of its configuration file.
Pass the local_version observed by show to refuse a stale edit.
`startup --invite` records the one-time invitation in the active home state.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys


BIN = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(BIN))
from fm_config_defaults import NAME, managed_preferences, preference_version, read_file, write_preference

LANGUAGE_TAG = re.compile(
    r'([a-zA-Z]{2,3})(?:[-_]([a-zA-Z]{4}))?(?:[-_]([a-zA-Z]{2}|[0-9]{3}))?'
)
LOCALE_SUFFIX = re.compile(r'(?:\.[a-zA-Z0-9_-]+)?(?:@[a-zA-Z0-9_=;-]+)?')
LOCAL_SETTINGS = {'language', 'lane-capacity'}


def location(env, fallback):
    return Path(os.environ.get(env) or fallback)


def read_language(config):
    local = read_file(config / 'language')
    return resolve_language(None if local is None else local[0])


def language_tag(value):
    match = LANGUAGE_TAG.fullmatch(value)
    if not match:
        raise ValueError('language must be a language tag such as en, es-MX or zh-Hant-TW')
    language, script, region = match.groups()
    return '-'.join(part for part in
                    (language.lower(), script and script.title(), region and region.upper()) if part)


def locale_language(locale):
    tag = re.split(r'[.@]', locale, maxsplit=1)[0]
    if not LOCALE_SUFFIX.fullmatch(locale[len(tag):]):
        return None
    try:
        return language_tag(tag)
    except ValueError:
        return None


def system_language():
    for name in ('LC_ALL', 'LC_MESSAGES', 'LANG'):
        value = os.environ.get(name)
        if value:
            return locale_language(value)
    if sys.platform == 'darwin':
        # GUI-started applications may have no POSIX locale environment.
        try:
            result = subprocess.run(['/usr/bin/defaults', 'read', '-g', 'AppleLocale'],
                                    capture_output=True, text=True, timeout=1, check=True)
            return locale_language(result.stdout.strip())
        except (OSError, UnicodeError, subprocess.SubprocessError):
            pass
    return None


def resolve_language(local):
    override = os.environ.get('FM_LANGUAGE')
    if override:
        return language_tag(override.strip()), 'environment'
    if local is not None and local.strip():
        return language_tag(local.decode('utf-8').strip()), 'local'
    configured = system_language()
    return (configured, 'system') if configured else ('en', 'factory')


def factory_settings(factory):
    try:
        return {path.name for path in factory.iterdir() if NAME.fullmatch(path.name)}
    except FileNotFoundError:
        return set()


def shared_settings():
    result = subprocess.run(
        ['bash', '-c', '. "$1" && fm_config_inherit_items',
         'fm-configuration', str(BIN / 'fm-config-inherit-lib.sh')],
        capture_output=True, text=True, timeout=5, check=True)
    return {item.partition('/')[2] for item in result.stdout.splitlines() if item.startswith('config/')}


def rows(config, factory):
    shared = shared_settings()
    distributed = factory_settings(factory)
    journal_error = None
    try:
        managed = managed_preferences(config)
    except OSError as error:
        journal_error = error
    for name in sorted(distributed | LOCAL_SETTINGS):
        path = config / name
        row = dict(name=name, path=str(path), scope='shared' if name in shared else 'machine',
                   origin=None, value=None, local_version=None)
        try:
            local = read_file(path)
            version = preference_version(local)
            row['local_version'] = version
            if name == 'language':
                row['value'], row['origin'] = resolve_language(None if local is None else local[0])
            elif local is None:
                row['origin'] = 'factory'
                if name in distributed:
                    source = read_file(factory / name)
                    if source is None:
                        raise ValueError('distributed setting disappeared during inspection')
                    row['value'] = source[0].decode('utf-8')
            else:
                row['value'] = local[0].decode('utf-8')
                if name in distributed and journal_error is not None:
                    raise ValueError(f'cannot determine factory ownership: {journal_error}')
                row['origin'] = 'factory' if name in distributed and managed.get(name) == version else 'local'
        except (OSError, ValueError) as error:
            row['error'] = str(error)
        if name == 'status-archive' and row['value'] is not None:
            row['enabled'] = row['value'].partition('\n')[0] != 'off'
        yield row


def validate(name, raw):
    value = raw.decode('utf-8')
    if name == 'language' and value.strip():
        language_tag(value.strip())
    elif name.endswith('.json') and not isinstance(json.loads(value), dict):
        raise ValueError(f'{name}: expected a JSON object')
    if '\x00' in value:
        raise ValueError(f'{name}: unexpected NUL character')


def startup(state, config, invite):
    try:
        language, _ = read_language(config)
    except (OSError, ValueError) as error:
        print(f'CONFIGURATION: cannot resolve chat language: {error}', file=sys.stderr)
        language = system_language() or 'en'
    print(f'CHAT LANGUAGE: {language}. Use this for Firstmate chat unless the operator explicitly requests another language.')
    if not invite:
        return
    try:
        with (state / '.configuration-invited').open('x'):
            pass
    except FileExistsError:
        return
    print('FIRST CONFIGURATION: In the first operator-facing reply, offer to show or change '
          "this installation's preferences with the configuration skill.")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('show', help='list effective preferences with origins and scopes')
    edit = commands.add_parser('set', help='save one confirmed local preference from stdin')
    edit.add_argument('name')
    edit.add_argument('--expect', required=True, metavar='LOCAL_VERSION')
    commands.add_parser('language', help='print the resolved chat language tag')
    launch = commands.add_parser('startup', help='emit the startup chat language and optional invitation')
    launch.add_argument('--invite', action='store_true')
    args = parser.parse_args()
    root = location('FM_ROOT_OVERRIDE', BIN.parent)
    home = location('FM_HOME', root)
    config = location('FM_CONFIG_OVERRIDE', home / 'config')
    factory = root / 'defaults/config'
    try:
        if args.command == 'show':
            settings = list(rows(config, factory))
            print(json.dumps(settings, ensure_ascii=True, indent=2))
            return int(any('error' in setting for setting in settings))
        if args.command == 'set':
            if args.name not in factory_settings(factory) | LOCAL_SETTINGS:
                parser.error('setting is outside the distributed configuration preferences')
            raw = sys.stdin.buffer.read()
            validate(args.name, raw)
            write_preference(config, args.name, args.expect, raw)
        elif args.command == 'language':
            print(read_language(config)[0])
        elif args.command == 'startup':
            startup(location('FM_STATE_OVERRIDE', home / 'state'), config, args.invite)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f'fm-configuration: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
