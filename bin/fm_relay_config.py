"""Resolve the relay-lite configuration in an installation and its checkout."""

import json
import os
from pathlib import Path

from fm_config_defaults import read_file


def local_config(home):
    return Path(os.environ.get('FM_CONFIG_OVERRIDE') or Path(home) / 'config') / 'relay-lite.json'


def read_config(home):
    path = local_config(home)
    if path.is_symlink():
        # A read can honor an existing symlink preference without replacing it.
        try:
            record = read_file(path.resolve(strict=True))
        except RuntimeError as error:
            raise OSError(f'{path}: cannot resolve configuration target') from error
        if record is None:
            raise OSError(f'{path}: configuration target is missing')
    else:
        record = read_file(path)
    if record is None:
        path = Path(__file__).resolve().parent.parent / 'defaults/config' / path.name
        record = read_file(path)
    if record is None:
        return None
    config = json.loads(record[0])
    if not isinstance(config, dict):
        raise ValueError(f'{path}: expected a JSON object')
    return config
