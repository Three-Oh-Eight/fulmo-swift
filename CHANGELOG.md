# Changelog

All notable changes to this package are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [0.1.1] - 2026-12-08

### Fixed

- A 401 from the ingest endpoint no longer retries at every flush with the same expired token.
  401 and 403 now keep the batch and back off exponentially (base 2 s, cap 5 minutes, full
  jitter), like 5xx and transport errors; the backoff resets after the next 2xx. When
  `tokenProvider` returns a different token, the batch is retried once immediately.

### Changed

- 403 no longer drops the batch; it is handled like 401 so consented data is never discarded
  because of an authorization problem on the host backend.

## [0.1.0]

- Initial release.
