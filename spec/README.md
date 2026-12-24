# spec

The bridge protocol specification: the single source of truth that every
implementation (the [`js/`](../js/) package and each platform adapter)
follows.

| Path | Contents |
| --- | --- |
| [`protocol.md`](protocol.md) | The protocol v1 specification: message kinds, IDs, naming, errors, size limits, malformed-message handling, and the handshake and protocol versioning |
| [`method-definitions.md`](method-definitions.md) | The method definition format: the description of a native module (methods, params, results, events, error codes) that the native tools emit and the TypeScript generator reads — file layout, type expressions, optional and nullable members, the type mapping, and format versioning |
| [`schema/`](schema/) | JSON Schemas (draft 2020-12): [`message.schema.json`](schema/message.schema.json) validates any message, [`handshake.schema.json`](schema/handshake.schema.json) validates handshake messages, and [`method-definition.schema.json`](schema/method-definition.schema.json) validates method definition files |
| [`examples/valid/`](examples/valid/) | Example messages that must validate |
| [`examples/invalid/`](examples/invalid/) | Example messages that must not validate |
| [`examples/handshake/valid/`](examples/handshake/valid/) | Handshake messages that must validate against both schemas |
| [`examples/handshake/invalid/`](examples/handshake/invalid/) | Well-formed messages that must not validate as handshake messages |
| [`examples/method-definitions/valid/`](examples/method-definitions/valid/) | Method definition files that must validate |
| [`examples/method-definitions/invalid/`](examples/method-definitions/invalid/) | Method definition files that must not validate |
| [`tools/`](tools/) | Dev-only tools for checking the spec |

## Checking the examples

[`tools/validate_examples.py`](tools/validate_examples.py) checks that every
valid example validates, that every invalid example does not, that the
handshake examples pass or fail `handshake.schema.json` as their folder says,
that the method definition examples pass or fail
`method-definition.schema.json` and its semantic checks (resolving `$ref`s,
`required` names in `properties`, full name lengths, the nullable shape) as
their folder says, and that every JSON example in `protocol.md` and in
`method-definitions.md` is one of the valid example files of its document. It
needs
Python 3.9 or later and the packages in
[`tools/requirements.txt`](tools/requirements.txt) (dev-only; SlimBridge itself
has no runtime dependencies):

```sh
python -m venv .venv
.venv/bin/python -m pip install -r spec/tools/requirements.txt   # Windows: .venv\Scripts\python.exe
.venv/bin/python spec/tools/validate_examples.py
```

It exits with status 1 and lists the failures if any check fails.
