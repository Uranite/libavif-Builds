# libavif Builds

Prebuilt, PGO-optimized `avifenc`, `avifdec` and `avifgainmaputil` binaries of
[libavif](https://github.com/AOMediaCodec/libavif), published as GitHub
Releases.

## Downloads

Pick the variant that matches your CPU. If you are unsure, use
`x86-64-v3+znver2` on x86-64.

| Platform | Architecture | Variant |
| --- | --- | --- |
| Windows | x86-64 | `icelake-server + znver5`, `znver2`, `x86-64-v3 + znver2` |
| Windows | arm64 | `armv8.7-a+crypto+sm4+sha3+fp16+sve+sve2 + oryon-1` |
| Linux | x86-64 | `icelake-server + znver5`, `znver2`, `x86-64-v3 + znver2` |
| macOS | arm64 | `armv8.5-a+simd+crypto + apple-m3` |

On x86-64, try `icelake-server+znver5` (AVX-512), then `znver2` (AVX2), then
`x86-64-v3+znver2` (any AVX2 CPU). A build that crashes with an illegal
instruction means the CPU lacks the required features.

Not every variant listed above is guaranteed to be present in a given release.
Which builds are published depends on the GitHub Actions runner the workflow is
assigned to: if that runner's CPU doesn't support a variant's required features,
that variant is skipped and no file is uploaded. For example, a runner without
`icelake-server` support produces no `icelake-server` build for that run. Check
the release assets for what is actually available.

## Patches

A small patch set in `patches/` is applied to upstream libavif before building:

- libaom is built from its latest `main` branch instead of the pinned release.
- SVT-AV1 is built from the [SVT-AV1-Tritium](https://github.com/Uranite/svt-av1-tritium) fork instead of upstream SVT-AV1.
- Several SVT encoder options are disabled by default (`qp_scale_compress_strength`,
  `ac_bias`, `sharp_tx`, `noise_norm_strength`, `light_rdoq`, `auto_tiling`), and
  `tune 3` is used for single-image encodes.

## Credits

Thanks to studies and contributions from afed, Emre, Ironclad, Itachi Uchiha,
Khaoklong, Miss Ashenlight, Soda, SwareJonge, Trix, Yiss, and other people in
the community for discovering the method to build the fastest binary.

## License

libavif is BSD 2-Clause. The dependencies are libaom (BSD 2-Clause), dav1d
(BSD 2-Clause) and SVT-AV1 (BSD 3-Clause Clear).