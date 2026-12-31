# Security policy

SlimBridge exposes native functionality to web content, so a security problem
in it can matter to every app that uses it. Reports are welcome.

## Reporting a vulnerability

**Do not open a public issue, pull request, or discussion for a
vulnerability.** Report it privately through GitHub:
[Report a vulnerability](https://github.com/ProjectFlora/SlimBridge/security/advisories/new)
(the "Report a vulnerability" button in the repository's Security tab).

Please include:

- The package and version (npm, Swift, Android, Windows, or Linux), and the
  OS and WebView version
- What an attacker controls (for example a page of an origin that is not on
  the allowlist, or an iframe) and what they gain
- The steps or the code to reproduce it

What happens next:

1. The maintainer answers in the advisory, and says whether the report is
   accepted
2. The fix is prepared privately, for every affected platform
3. The fix is released, and the advisory is published with the affected
   versions. Reporters are credited unless they prefer not to be

SlimBridge is maintained by a small project, so there is no guaranteed
response time and no bug bounty.

## Supported versions

Only the latest released version is supported. Security fixes go into a new
release from `main`, and older major and minor versions get no backports.
Within a major version, updating does not break an app (see
[Compatibility from 1.0](CONTRIBUTING.md#compatibility-from-10)).

## Scope

The [threat model](docs/threat-model.md) says what SlimBridge protects, from
whom, and what it leaves to the app.

In scope, for example:

- A page or a frame that calls a method, or receives an app event or call,
  that its origin is not allowed to
- A message that crashes the app, corrupts memory, or takes much more time or
  memory than its size explains
- Data from one side that is executed as code on the other

Not in scope:

- Vulnerabilities in WKWebView, Android WebView, WebView2, or WebKitGTK
  themselves: report them to their vendors
- What an app's own handlers do with a call from an origin the app allowed
- An app that opens a module to any origin on purpose

A problem that is already listed in the threat model or in a public issue can
be discussed there.
