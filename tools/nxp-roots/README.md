# NXP's root certificates for SE050 attestation

`se050_attestation.py` trusts only the PEM files in this folder (plus, on the test city only, a root passed with
`--allow-test-root`). It is **empty on purpose** until the real SE050 arrives: then NXP's own root (and intermediate,
if NXP publishes them separately) for the SE050 attestation chain are added here, taken from NXP's own publication,
with their SHA-256 fingerprints recorded below and checked against NXP's documentation by two people.

| file | subject | SHA-256 fingerprint | source |
|---|---|---|---|
| (none yet) | | | |
