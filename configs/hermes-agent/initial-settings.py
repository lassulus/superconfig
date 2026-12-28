"""Usage: HERMES_HOME=... hermes-initial-settings <settings.json>"""
import json
import os
import sys
from pathlib import Path

from ruamel.yaml import YAML

home = Path(os.environ["HERMES_HOME"])
stamp = home / ".initial-settings"
if stamp.exists():
    sys.exit()

# same dialect as hermes-config-merge, which rewrites the file on each deploy
yaml = YAML(typ="safe", pure=True)
yaml.version = (1, 1)
yaml.default_flow_style = False
yaml.sort_base_mapping_type_on_output = False


def add_missing(config, initial):
    for key, value in initial.items():
        if isinstance(value, dict) and isinstance(config.get(key), dict):
            add_missing(config[key], value)
        else:
            config.setdefault(key, value)


path = home / "config.yaml"
config = yaml.load(path.read_text()) or {}
add_missing(config, json.loads(Path(sys.argv[1]).read_text()))
# activation creates config.yaml as root: replace it, so the bot owns it
new = home / "config.yaml.new"
with new.open("w") as f:
    yaml.dump(config, f)
new.chmod(0o640)
new.replace(path)
stamp.touch()
