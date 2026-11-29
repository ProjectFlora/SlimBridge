# spec

The bridge protocol specification: the single source of truth that every
implementation (the [`js/`](../js/) package and each platform adapter)
follows.

| Path | Contents |
| --- | --- |
| [`protocol.md`](protocol.md) | The protocol v1 specification: message kinds, IDs, naming, errors, size limits, and malformed-message handling |
| [`schema/`](schema/) | JSON Schemas (draft 2020-12) for every message kind; [`message.schema.json`](schema/message.schema.json) validates any message |
| [`examples/valid/`](examples/valid/) | Example messages that must validate |
| [`examples/invalid/`](examples/invalid/) | Example messages that must not validate |
| [`tools/`](tools/) | Dev-only tools for checking the spec |

## Checking the examples

[`tools/validate_examples.py`](tools/validate_examples.py) checks that every
valid example validates, that every invalid example does not, and that every
JSON example in `protocol.md` is one of the valid example files. It needs
Python 3.9 or later and the packages in
[`tools/requirements.txt`](tools/requirements.txt) (dev-only; SlimBridge itself
has no runtime dependencies):

```sh
python -m venv .venv
.venv/bin/python -m pip install -r spec/tools/requirements.txt   # Windows: .venv\Scripts\python.exe
.venv/bin/python spec/tools/validate_examples.py
```

It exits with status 1 and lists the failures if any check fails.
