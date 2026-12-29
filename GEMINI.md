# Buddies

Follow [AGENTS.md](AGENTS.md), especially [Native mobile builds](AGENTS.md#native-mobile-builds).

Every native build and Swift test goes through the shared queue. Run
`mobile/scripts/build-ios.sh --status` from the repo root, then use that script directly
with `--filter SuiteName`, `--test`, `--sim` or the required build mode. Leave `--rc` to the
integrator on the clean integrated commit. Never wrap the script in agent-build or
bypass it with raw SwiftPM or Xcode commands, including retries.
