# Contributing rules

These apply to every contributor, human or agent.

## Tests

No tautological tests. Every test must be able to fail on a real bug.

Do not add tests that:

- assert a mock or fake returns what it was set up to return;
- restate a constant or the implementation;
- check what the type checker or the Nix evaluator already enforces;
- only check that code runs, without asserting its behavior.

Tests that cover real behavior stay, even when they look simple.
