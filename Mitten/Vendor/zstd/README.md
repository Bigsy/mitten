# zstd decoder

Mitten decodes `Content-Encoding: zstd` bodies with the upstream single-file decoder from Zstandard,
vendored here. The macOS SDK has no zstd decoder.

- Release: Zstandard **1.6.0** (2026-11-23), `https://github.com/facebook/zstd/releases/tag/v1.6.0`.
  It fixes CVE-2026-124851 (streaming decompression of malformed data could expose uninitialized memory),
  which is why it is pinned rather than 1.5.7.
- Release archive: `zstd-1.6.0.tar.gz`, SHA-256
  `2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8` (matches the release's
  `zstd-1.6.0.tar.gz.sha256`).
- Licence: BSD (zstd is dual BSD and GPLv2; Mitten uses it under the BSD licence). The licence text is
  `zstd-LICENSE.txt`, copied unchanged from the archive's `LICENSE`, and ships in the app as
  `Contents/Resources/zstd-LICENSE.txt`. `Scripts/sign-single-app.py` refuses to sign an app without it.

## Files

| File | Source in the archive | SHA-256 |
| --- | --- | --- |
| `zstddeclib.c` | generated, see below | `4cfed1bbf0c884e2974c6a1229f22f9ed9e9181254bae6208e3844c579437b6c` |
| `zstd.h` | `lib/zstd.h` | `cad5fadfeea9087daa99d72e9533810dc2dd7b96c6cf5efc4b4be0b49a307af2` |
| `zstd_errors.h` | `lib/zstd_errors.h` | `66a8c3f71d12ea6e797e4f622f31f3f8f81c41b36f48cad4f5de7d8bfb6aac0a` |
| `zstd-LICENSE.txt` | `LICENSE` | `7055266497633c9025b777c78eb7235af13922117480ed5c674677adc381c9d8` |

`module.modulemap` is Mitten's own: it exposes `zstd.h` to Swift as `CZstd`.

## Regenerating `zstddeclib.c`

The decoder is the output of upstream's `build/single_file_libs/create_single_file_decoder.sh`, which runs
`combine.py` to inline the decoder's sources (no legacy formats, no assembly, no error strings):

```sh
cd zstd-1.6.0/build/single_file_libs
python3 combine.py -r ../../lib -x legacy/zstd_legacy.h -o zstddeclib.c zstddeclib-in.c
```

To update: download the new release archive and its `.sha256`, check the hash, regenerate, copy
`lib/zstd.h`, `lib/zstd_errors.h` and `LICENSE`, and update the table above. `Tests/BodyDecoderTests.swift`
checks every file against these hashes.
