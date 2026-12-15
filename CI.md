# Package validation

Shared read-only package CI is pinned to an immutable workflow revision.
PRs check source-only mode and Debug on Linux. Integration pushes and manual
runs check source-only, Debug and ReleaseSafe on Linux, Windows and macOS.
Candidate SDK compatibility needs a reviewed branch with exact SDK and
transitive dependency pins, plus coordinated engine and registry tests.
Version-specific migration and publication workflows are retired.
Follow the engine RELEASING.md for explicitly authorized publication;
standalone CI does not authorize a release. No existing tags or pins change.

The engine integration suite pins this package by commit. Coordinate changes to those pins with the engine maintainers.
