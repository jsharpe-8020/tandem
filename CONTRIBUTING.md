# Contributing to Tandem

Thank you for contributing to Tandem. Please read `CODE_OF_CONDUCT.md` before participating.

## Development & Verification

Tandem is a zero-dependency Swift macOS Computer Use MCP server.

```bash
make build        # swift build -c release
make test         # swift run -c release tandem-tests
make bench-quick  # quick offline benchmark check (--no-model)
```

## Pull Request Guidelines

- Keep changes focused, small, and backed by passing `make test` output.
- Preserve safety guarantees (AX-first reads, Chrome focus isolation, foreground lock, HID abort safety).
- Never commit secrets, local screenshots, or personal user data.
- Report security issues privately to `hello@8020lab.com`.
