#!/usr/bin/env python3
"""Ad hoc: validate the processor's emitted golden definition file (#55).

Runs the same checks spec/tools/validate_examples.py runs on
spec/examples/method-definitions/valid/: the JSON Schema plus the semantic
checks a schema cannot express.
"""

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "spec" / "tools"))

import validate_examples as ve  # noqa: E402

target = Path(sys.argv[1])
instance = json.loads(target.read_text(encoding="utf-8"))

validators = ve.build_validators()
definition_validator = validators[2]  # message, handshake, method-definition
errors = list(definition_validator.iter_errors(instance))
if errors:
    for error in errors:
        print(f"SCHEMA: {list(error.absolute_path)}: {error.message}")
    sys.exit(1)
print(f"{target.name}: schema OK")

semantic = ve.definition_semantic_errors(instance)
if semantic:
    for message in semantic:
        print(f"SEMANTIC: {message}")
    sys.exit(1)
print(f"{target.name}: semantic checks OK")