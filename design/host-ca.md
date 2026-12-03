---
slug: host-ca
title: Host CA roots in every machine
status: implemented
created: 2026-12-03
authors: [progrium]
depends: [prototype]
areas: [sandbox, cache, pack]
branch: [main]
---

# Proposal: Host CA roots in every machine

## Abstract

Every machine h9x starts trusts the CA roots its host trusts, added to the root's own bundle. With `SSL_CERT_FILE` set, its certificates are the host's roots, as now. Without it, h9x reads the host's trust store: the macOS keychains, the Windows `ROOT` store, or the Linux system bundle. Either way the guest's bundle is the root's own with the host's roots added, never the host's alone, so a host bundle holding only a TLS-intercepting proxy's root no longer takes the public roots away.

## Background

[spec/cli.md](../spec/cli.md) says `SSL_CERT_FILE` is copied into the cache, passed into machines as `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, and `GIT_SSL_CAINFO`, and mounted read-only over the root's `/etc/ssl/certs`. Without `SSL_CERT_FILE`, a machine sees only its root's bundle.
That has two problems. A host behind a TLS-intercepting proxy whose root is in the system trust store, as corporate machines usually are, has to export it and set `SSL_CERT_FILE` before any guest can reach the network, though every native program on the host already trusts it. And a bundle set in `SSL_CERT_FILE` replaces the root's: one that holds only the proxy's root works while every connection goes through the proxy, but breaks any that doesn't, such as a host in `NO_PROXY`.

## Proposal

h9x reads the host's CA roots once per process, when it reads the rest of the host's settings. They are the certificates in `SSL_CERT_FILE` when it's set and not empty, or else the host's trust store as Zig's `std.crypto.Certificate.Bundle.rescan` reads it: on macOS the system keychains (`SystemRootCertificates.keychain` and `/Library/Keychains/System.keychain`), on Windows the `ROOT` system store, and on Linux the first system bundle it finds (`/etc/ssl/certs/ca-certificates.crt` and its equivalents). A trust store that can't be read gives no host roots, and isn't an error. An `SSL_CERT_FILE` that can't be read is still exit 1, as now.
Each machine's bundle is the bundle its root's layers have, the `etc/ssl/certs/ca-certificates.crt` and `etc/ssl/certs/ca-bundle.crt` in every directory mounted at `#L`, with the host's roots added. Each certificate appears once, compared by its DER bytes. Text between certificates is dropped.
The bundle is written to the cache at `ca/KEY/`, under the names `ca.pem`, `ca-certificates.crt`, and `ca-bundle.crt`, where KEY is a hash of what it was made from, so a machine with the same root and host roots reuses it. It's mounted and passed as `SSL_CERT_FILE` is now: read-only at `/h9x/ca` and over `/etc/ssl/certs`, with `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`, and `GIT_SSL_CAINFO` set to `/h9x/ca/ca.pem`.
A root's bundle that is a symlink is not read. With no host roots, nothing is mounted or set, and the machine sees its root's bundle as it is.
This is always on. There's no flag to turn it off.

## Rationale

**Always on, not a flag.** Passing `SSL_CERT_FILE` into machines is already unconditional, and the merged bundle only adds roots to the root's own, so nothing that worked stops working. A flag would leave the common case, a proxy's root in the host's trust store, failing until someone finds it. The guest trusting what the host trusts is what a native build on the same host does.
**Reading the trust store in-process.** Zig's std already reads all three platforms' stores for h9x's own downloads, with no `security` or `certutil` subprocess and no new dependency. Its reader skips expired roots and ones it can't parse, and keeps one root per subject, so a few roots the host trusts may be missing from a guest; that's the same set h9x's downloads trust.
**Merging on the host, per machine.** The root's bundle could instead be extended in the guest, by a script run before the program, but machines run arbitrary programs with no common entry point, and the bind over `/etc/ssl/certs` hides the root's file. Reading the bundle from the layers on the host is cheap, and the result is cached by what it was made from.
**Merging every layer's bundle.** A build layer that installs roots of its own adds to the root's. Taking the top layer's bundle alone would need h9's union order; taking all of them only adds roots.
**`SSL_CERT_FILE` still wins over the trust store.** It's how a host says which roots to use, and a host whose trust store holds roots the guest shouldn't see can set it.

## Compatibility

CLI: `SSL_CERT_FILE`'s meaning widens from "the guest's bundle" to "the host roots added to the guest's bundle". With it unset, machines now get the host's trust store's roots, mounted as above.
Cache: `ca/` holds merged bundles, one per root and set of host roots, instead of one copy of `SSL_CERT_FILE`. They're small, and `prune` doesn't track them, as before.
Packs and executables: the runner does the same at each start, so a pack run on a host behind a proxy trusts the proxy's root.
Builds: as before, the bundle is a bind and never lands in a layer, and it isn't part of any layer's key. A build step that copies `/etc/ssl/certs` into a layer copies the host's roots with it, as it did with `SSL_CERT_FILE` set.
The library: `Host.options` takes an `Io`, since it reads the root's bundle.

## Security

A guest now trusts certificates its host trusts, which it didn't without `SSL_CERT_FILE`. That's no wider than what a program run natively on the host trusts, and policy decides what the guest can connect to, not this.
h9x reads files from the root's layers on the host, and a layer an untrusted build wrote is among them. The bundle is opened without following a symlink at its name, and on Linux with path resolution kept beneath the layer, so a layer can't point it at another host file. Only certificate blocks are copied from what's read.

## Done criteria

- [x] `test "the host's trust store reads as PEM"`: on Linux, the system bundle's roots come back as PEM.
- [x] `test "a machine's CA bundle is its root's with the host's roots added"`: the bundle holds the root's roots, then a build layer's, then the host's, each once, under all three names; the same inputs give the same directory; a root with no bundle gets the host's roots alone; and no host roots means no bundle.
- [x] `test "Merge keeps each certificate once and drops other text"`.
- [x] `test "a root's bundle that's a symlink isn't read"`.
- [x] `test "Host.options adds the proxy and CA"` still passes.
- [x] Behind a TLS-intercepting proxy whose root is in the host's system bundle, with `SSL_CERT_FILE` unset, `h9x shell` on an example reaches both an intercepted HTTPS site and one the proxy passes through, and the guest's bundle holds the root's roots and the proxy's.
- [x] With `SSL_CERT_FILE` holding only the proxy's root, the guest's bundle holds the root's roots and the proxy's, and a site the proxy passes through still verifies.
- [x] spec/cli.md, spec/cache.md, and spec/pack.md describe it.

## Implementation

1. `Host.init` reads the host's roots, from `SSL_CERT_FILE` or `Bundle.rescan`, as PEM, and writes them alone to the cache as the fallback bundle.
2. `Host.options` takes an `Io`, reads the root's bundles from its `#L` layers, merges the host's roots in, and mounts the result, falling back to the host's roots alone if it can't be written.
3. Tests, then the spec.
