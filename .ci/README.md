Checks are selected through `.ci/ccid.toml` and run by the pinned shared ccid runner on a trusted worker.

The default selection is `eval,native`. Native Linux success does not certify a foreign architecture, a separately selected image or hardware gate, or publication. Use `list` to inspect available native Nix checks, and select existing results or affected checks before scheduling more work.

Additional coverage limits:

- ARM is never emulated: `eval` evaluates every declared system, including `aarch64-linux`, without building it. No ARM derivation is built or run in CI.

The `verify` job runs on Forgejo own compute (label `linux`) by manual dispatch. `native` builds the x86_64 checks, `eval` evaluates all declared systems without building, and `list` shows the inventory. Nothing runs on the GitHub or GitLab copies.
