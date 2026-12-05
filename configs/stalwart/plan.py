# plan.py PLAN: ./plan.nix's operations as stalwart-cli's NDJSON, with the
# values that are not in the store filled in: {"$env": NAME} is an
# environment variable, {"$addresses": {add, file, skip}} the set of the
# addresses in add and in the credential file (spaces or commas between
# them), without skip.
import json
import os
import re
import sys


def fill(value):
    if isinstance(value, dict):
        if "$env" in value:
            return os.environ[value["$env"]]
        if "$addresses" in value:
            spec = value["$addresses"]
            addresses = list(spec["add"])
            if spec["file"]:
                with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], spec["file"])) as f:
                    addresses += re.split(r"[\s,]+", f.read())
            return {a: True for a in addresses if a and a.lower() != spec["skip"].lower()}
        return {k: fill(v) for k, v in value.items()}
    if isinstance(value, list):
        return [fill(v) for v in value]
    return value


for op in json.load(open(sys.argv[1])):
    print(json.dumps(fill(op)))
