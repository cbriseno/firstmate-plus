"""Read the creation owner's immutable classification for review notices."""
import json
import os
from pathlib import Path
import re


def disposable_task(home, task):
    if not isinstance(task, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,127}', task):
        return False
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data')
    try:
        from fm_delivery import creation_value, read_text
        receipt = json.loads(read_text(data, task + '/creation.json', 4096))
        creation_value(receipt, task)
        return receipt.get('disposable') is True
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return False
