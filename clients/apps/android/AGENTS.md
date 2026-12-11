# Comma Android agent rules

## Scrolling

Use the `:scroll` module. Extend it when it lacks a needed surface.
Keep `:app:checkScrollUsage` enabled for Android lint.

## Design

- Use the shared design foundation for colours, type, motion and springs
  (see `docs/DESIGN.md`). Do not add colour or font resources outside it.
- Physical motion (offset, scale, rotation, size) uses springs; fades, colour
  changes and streaming text use durations and curves (`docs/DESIGN.md` §6.1).

## Source hygiene

- Do not name internal projects, private repositories, local paths or other
  apps' decompiled internals in code, comments, resources or README.
- Keep the upstream copyright headers in files derived from third-party code
  and list them in `NOTICE`.
- Licensed icons must be registered in `IconSources`.

## Signing and releases

Keep signing credentials outside Git. Keep tests, lint, and development builds independent of signing and service credentials.
Each environment's version codes must strictly increase: raise `versionCode` in `version.properties` before a production distribution, and never lower or reuse one. Use the original commit and version code for a retry. Never replace a published APK or reset the staging version counter.
