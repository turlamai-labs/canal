# Security policy

## Reporting

Report vulnerabilities privately via GitHub security advisories
("Report a vulnerability" on this repository's Security tab). Please
include reproduction steps and affected commits.

## Trust design notes

- **Signed update feed.** Update notifications are only trusted when the
  Ed25519 signature on `update-manifest.json` verifies against the public
  key embedded in `shared/engine/updater.rkt`; the private key never
  ships. A failed verification degrades to "no news", never to a
  less-verified claim.
- **Local by design.** The engine talks to the network only for the update
  check (HTTPS enforced). Bus traffic stays on the interfaces you connect.
- **Synthetic data only.** No real-vehicle captures, no identifiable
  project material in the repository or its tests.
