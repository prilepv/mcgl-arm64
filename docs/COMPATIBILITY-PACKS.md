# Signed compatibility packs

The launcher can fetch reviewed, data-only compatibility information independently
of application releases. This reduces application updates when MCGL changes its
obfuscated class names or string keys. New rendering features or changed algorithms
can still require a new application build. Packs are published after review and
testing. Clients without a signed pack must pass the local checks below.

The current engine ABI is `core-17`. Delivery uses the separate `compatibility`
branch of this repository, at `v1/core-17/<official-client-sha256>.pack`.
The original client JAR is downloaded from MCGL and is never included in a pack.

Each pack has an eight-byte `MCGLPK1\n` header, a 64-byte Ed25519 signature,
and a ZIP payload. The pinned publisher public key is
`6bd7980e19d22ca3a68b0af6810fe06df4f6cd4d2f0e2d33291db276860e3c6e`.
Both Swift and Java verify the signature. Java then requires the exact engine ABI,
official input SHA-256, mapping and method-table SHA-256, and class count.
Only `manifest.txt`, `mapping.tsv` and `aliases.tsv` are allowed. Payloads cannot
contain executable updates or arbitrary paths. Compressed and expanded sizes are
bounded. Mapping bijection and existing bytecode guards remain mandatory.

The launcher first looks for a signed data pack in the app's
`PatchTools/client-profiles` directory, then in its cache, then on the
compatibility branch. Bundled packs pass the same signature, size, ABI
and client checks as downloaded packs. This provides a starting reference
for a fresh installation when the official client matches the bundled profile.
Only the official mirrors supply the game files.

The launcher caches verified downloads for offline use. Updates are
prepared in temporary directories before installation. If an update cannot be
prepared or fetched, the launcher offers an explicit saved-client launch only
when the recorded hashes of all required libraries and launch files still match.
An existing recognized core-16 installation can be adopted after a linkage audit.
The server may reject an older client; this fallback does not bypass that requirement.
User settings are excluded from the receipt so normal settings changes remain valid.

## Publisher workflow

1. Obtain the official manifest and verify the JAR against it. Review the mapping
   and every method alias against the supported implementation; never generate
   approval aliases solely to make a guard pass.
2. Compile `CreateCompatibilityPack.java`, `MCGLCompatibilityPack.java` and
   `MCGLBytecodeFingerprint.java` with the existing ASM dependency. Create the
   payload with `CreateCompatibilityPack CLIENT_SHA MAPPING.tsv ALIASES.tsv NEW.zip`.
3. Compile `SignCompatibilityPack.swift` with CryptoKit. Use
   `sign PRIVATE_KEY NEW.zip NEW.pack`. Keep the private key outside all repositories,
   application bundles and release archives. Back it up privately. Key rotation
   requires an application update.
4. Run `tools/verify-compatibility-pack.sh` with explicit local inputs, the rendering
   tests, and a real gameplay check. Publish only the signed pack under the matching
   ABI and client hash on the data branch. Test a clean download and cached reuse.

Signing is an authorization step, not evidence that a mapping is correct. Gameplay
testing remains necessary, particularly when upstream changes rendering behavior.

## Local fallback

The installer retains the original JAR after staging a client with a bundled
profile or authenticated pack. If a later client has no available signed pack,
the launcher can infer a staging mapping from that reference. It rejects
conflicts, checks an exact round trip, and accepts new aliases only when the
guarded methods differ by a supported XOR string key change. The regular
patches, name restoration, and linkage audits still have to succeed before
the staged update is installed. Locally generated profiles stay in the
temporary directory and never replace the trusted reference or enter the
downloaded pack cache.

The window patch identifies startup messages by tracing the receiver of
each call. It supports direct applet status calls and calls via a single
forwarding method with optional null checks and console logging. A repeated
target must be unambiguous. The transformed stack is verified before writing.
New renderer commands still require explicit support in the typed bridge.

The fallback needs a previously staged trusted reference. It can decline an
update with incompatible bytecode and cannot verify live server or rendering
behavior. The signed pack workflow still handles those releases.

## Independently updated adapter

Launcher builds starting at 264 can download executable Java patch tools.
Builds 264–272 use `compatibility/adapters/v1/core-17/latest.adapter`.
Builds 273–274 key the URL by the exact library hashes. The interface-based
format uses `adapters/v2/core-17/<channel>/latest.adapter`. The launcher can
still verify the older format against the exact JARs and import its verified
cache. Both formats use a separate
`MCGLAD1\n` envelope. Ed25519 authenticates the entire payload, comprising a
four-byte big-endian JSON length, the JSON manifest, and the tools archive.
The manifest binds the archive SHA-256, revision, minimum launcher build,
Java version, installer protocol, engine ABI, and both packaged rendering-library
bindings. Schema 1 binds exact JAR SHA-256 values. Schema 2 binds SHA-256 values
of the Java 21 bridge interface in each JAR. The fingerprint covers the public
and protected types, fields and methods of the binding and patch bridge,
including JVM descriptors and linkage flags. Method bodies, private members,
and renderer implementation classes outside the bridge do not affect it.
The existing publisher public key is pinned in the launcher.

The bundled bootstrap validates archive paths, entry types, required tools,
and expanded size before any downloaded class executes. Extraction and every
preparation attempt use disposable directories. The application bundle supplies
Java, ASM and the rendering libraries. Only a fully prepared and audited client
can be installed. The module is confirmed after client installation and its
receipt are complete. Failure retries the last verified tools, then bundled
tools. Failed revisions are skipped for the affected official-client hash.
Cached signatures are rechecked before offline use. The current and previous
confirmed signed archives are retained for rollback.

Build a module from a prepared application with
`bash tools/build-compatibility-adapter.sh PRIVATE_KEY APP REVISION MINIMUM_BUILD /absolute/NEW.adapter`.
Keep its immutable revision file beside `latest.adapter` on the compatibility
branch under `adapters/v2/core-17/<channel>/`. The script reports the channel.
Use a revision greater than the last published revision when moving to schema 2.
For older launchers, pass `--legacy` to the same script and publish in the
existing schema 1 channel. A renderer rebuild with the same bridge interface
can reuse the existing schema 2 envelope and cache. Keep the rendering and
linkage checks for both backends when rebuilding or changing that interface.
Validate it with `CompatibilityAdapterTest.swift` and the fixture-based
`CompatibilityAdapterInstallTest.swift` before publication. This channel can
update patch code, while new graphics-library APIs still require an application
release. Module signing authorizes executable code, so publisher keys retain
the same private storage requirements as application signing tools.
