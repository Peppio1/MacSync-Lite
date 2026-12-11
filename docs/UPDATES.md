# Independent update signing

Sparkle 2.10.0, pinned official binary and SDK hashes. No shared production trust with MacSync-Public. The app enters an idle-only update session after a local verified snapshot/settings backup and suspends normal jobs until restart. Discovery is informational; Sparkle validates signed feed and archive before extraction. No automatic download or installation without confirmation.

## Owner setup (once)
1. On a trusted Mac run `swift Packaging/generate-lite-key.swift` from the repository root. This creates ~/MacSync-Lite-Signing with mode 0700, private-key.txt mode 0600. It prints only the public key. If already created, do not overwrite or regenerate casually.
2. Keep the private key securely backed up offline. Never put it in Git, chat, logs or artifacts. In GitHub create environment macsync-lite-release and its secret MACSYNC_LITE_SPARKLE_PRIVATE_KEY containing the exact private-key.txt text.
3. Commit ONLY public-key.txt contents as Packaging/SparklePublicKey.txt. Production key setup is already complete; do not regenerate it. The historical HTTP 403 was resolved and the stable publication pipeline succeeded.
4. Production packaging requires the pinned public key. If missing, CI builds a LAB-only app with disposable public key and production trust false. Never publish that artifact. Once the public key is committed, run the focused validation pipeline and prepare signing of the exact resulting archive.
5. The final signed release must contain ZIP, DMG, signed appcast.xml, archive signature, checksums and provenance. Never use MacSync original private key or feed.

The early unsigned 0.1.0 artifact was internal only. The public releases use independent Sparkle signing. The prior unsigned publication workflow is disabled.

## Current verified release

v0.1.5 Build 6 is published (2026-12-11). [Publication workflow](https://github.com/Peppio1/MacSync-Lite/actions/runs/48775655022) verified signature, seven assets and the public appcast. Feed: https://github.com/Peppio1/MacSync-Lite/releases/latest/download/appcast.xml. See [WORKFLOWS.md](WORKFLOWS.md) for authorization. Do not change the key, feed, tag or published assets for documentation-only updates.
