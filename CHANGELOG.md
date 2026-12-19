# KPatch Next Module

## Changelog

### v0.1.4
- Support multi-select KPM import across runtime Load mode, next-boot Install mode, and kernel-patch Embed mode.
- Batch-validate each selected `.kpm` for ELF/`.kpm.info`, module name, version, ABI compatibility, duplicates, and embedded item limit (32).
- Continue processing remaining files when individual `.kpm` files fail and report per-file success/failure results.
- Pass multiple embedded KPMs together in a single `kptools` patch invocation.
