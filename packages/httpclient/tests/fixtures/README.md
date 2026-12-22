# TLS client IP address fixtures

The three fixtures use the public test key and certificate authority
from [the HTTP client fixtures](../../source/fixtures/README.md). Each bundle
contains the leaf, intermediate, root and private test key. The passphrase
is `test-only`. Never deploy these fixtures.

Each leaf has exactly one subject alternative name. The first two
identify loopback addresses. The third puts the same IPv4 text in a DNS
entry so the client must reject it for that address.

Use a 397-day validity period for the macOS SSL policy. Regenerate all three
before the leaves expire on 22 January 2028. The key and certificate bags
use the same test-only encoding as the [native registry fixture](../../../../tests/fixtures/registry/README.md)
so the loaders on all three platforms can read them.

Check the remaining validity from the repository root before a release.
Each command exits with a failure if the leaf expires within 30 days.

```bash
set -eo pipefail
for file in packages/httpclient/tests/fixtures/*.p12; do
  printf '%s\n' "$file"
  openssl pkcs12 -in "$file" -clcerts -nokeys -passin pass:test-only |
    openssl x509 -noout -enddate -checkend 2592000
done
```

To renew the fixtures, run this in Bash from the repository root with OpenSSL.

```bash
set -eo pipefail
pki=packages/httpclient/source/fixtures
out=packages/httpclient/tests/fixtures
mkdir -p "$out"
tmp=$(mktemp -d)
trap 'rm -f "$tmp/leaf.cnf" "$tmp/leaf.csr" "$tmp/leaf.pem" "$tmp/chain.pem"; rmdir "$tmp"' EXIT
cat "$pki/localhost-test-intermediate-cert.pem" "$pki/test-root-cert.pem" > "$tmp/chain.pem"
identity() {
  sed "s/^subjectAltName = .*/subjectAltName = $2/" "$pki/leaf.cnf" > "$tmp/leaf.cnf"
  openssl req -new -key "$pki/localhost-test-leaf-key.pem" \
    -config "$tmp/leaf.cnf" -out "$tmp/leaf.csr"
  openssl x509 -req -in "$tmp/leaf.csr" -CA "$pki/localhost-test-intermediate-cert.pem" \
    -CAkey "$pki/localhost-test-intermediate-key.pem" -set_serial "$3" -days 397 -sha256 \
    -extfile "$tmp/leaf.cnf" -extensions leaf_extensions -out "$tmp/leaf.pem"
  openssl pkcs12 -export -inkey "$pki/localhost-test-leaf-key.pem" -in "$tmp/leaf.pem" \
    -certfile "$tmp/chain.pem" -name "$1" -passout pass:test-only \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha256 -out "$out/$1.p12"
}
identity ipv4 IP:127.0.0.1 0x7201
identity ipv6 IP:::1 0x7202
identity numeric-dns DNS:127.0.0.1 0x7203
```
