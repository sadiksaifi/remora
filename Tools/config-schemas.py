# /// script
# requires-python = ">=3.11"
# dependencies = ["jsonschema==4.26.0"]
# ///
"""Check Remora's config schemas and stamp the copies that ship with a release."""

import argparse
import json
from pathlib import Path
import re

from jsonschema import Draft7Validator

ROOT = Path(__file__).resolve().parents[1]
SITE = "https://remora.peblon.com/schema-store"
ID = "65c8c3a6-eef3-4b5c-8c1e-4f37eb235944"


def validate_examples(schemas):
    connections = Draft7Validator(schemas["connections"])
    settings = Draft7Validator(schemas["settings"])
    rdp = {"id": ID, "kind": "rdp", "host": "work.example.net"}
    vnc = {"id": ID, "kind": "vnc", "host": "mac.local"}
    for profile in (
        rdp,
        {**rdp, "domain": "OFFICE", "resolution": {"width": 1920, "height": 1080}},
        {**rdp, "resolution": "fitToWindow"},
        vnc,
        {**vnc, "vncMode": "apple", "username": "alex"},
    ):
        connections.validate({"connections": [profile]})

    for profile in (
        {**rdp, "vncMode": "standard"},
        {**rdp, "resolution": {"width": 1919, "height": 1080}},
        {**rdp, "resolution": {"width": 1920}},
        {**vnc, "domain": "OFFICE"},
        {**vnc, "resolution": "fitToWindow"},
        {**vnc, "password": "example"},
    ):
        if connections.is_valid({"connections": [profile]}):
            raise ValueError(f"Schema accepted an invalid profile: {profile}")

    settings.validate({})
    settings.validate({"keyPressSize": 1.5, "saveLocation": "/Users/alex/Movies"})
    settings.validate({"updates": {"checkAutomatically": True}})
    for preferences in (
        {"keyPressSize": 3},
        {"saveLocation": "Movies"},
        {"showKeyPresses": None},
        {"updates": {"checkAutomatically": "true"}},
    ):
        if settings.is_valid(preferences):
            raise ValueError(f"Schema accepted invalid settings: {preferences}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release", nargs=2, metavar=("VERSION", "OUTPUT_DIRECTORY"))
    args = parser.parse_args()
    schemas = {
        name: json.loads((ROOT / "schemas" / f"{name}.json").read_text())
        for name in ("connections", "settings")
    }
    for schema in schemas.values():
        Draft7Validator.check_schema(schema)
    validate_examples(schemas)

    if args.release:
        version, output = args.release
        if not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", version):
            parser.error("expected a stable release version such as 1.2.3")
        directory = Path(output)
        directory.mkdir(parents=True, exist_ok=True)
        for name, schema in schemas.items():
            schema["$id"] = f"{SITE}/v{version}/{name}.json"
            Draft7Validator.check_schema(schema)
            (directory / f"{name}.json").write_text(json.dumps(schema, indent=2) + "\n")


if __name__ == "__main__":
    main()
