# Garnet Graphics STB decoder

An optional `ImageDecoder` over borrowed Crystal IO, backed by the existing LibSTBImage shard. It adds PNG/JPEG and STB's other supported image formats without coupling byte sources to image decoding or graphics resources to a native library.

```crystal
require "garnet-graphics-stb"
source = Garnet::Content::FileSource.new("atlas.png")
texture = Garnet::Graphics::Texture.load(source, Garnet::Graphics::STBDecoder.new)
```

`Texture.load(source)` (without a decoder) uses a default `STBDecoder` once this shard is required. Requiring it also registers a default `"texture"` importer (`TEXTURE_IMPORTER`, see below and [content](../content/README.md#default-importers)), whose thumbnails are the image shrunk with `Graphics::Thumbnail`, and sets `Graphics::ImageDecoder.default` to an `STBDecoder` for loaders that find images inside other files.

`STBDecoder` also reads precomputed textures by their content, whatever the file is called: KTX2 (block-compressed or half-float levels), OpenEXR and Radiance `.hdr`, through the decoders in `garnet-graphics` (`KTX2Decoder`, `OpenEXRDecoder`, `RadianceDecoder`). `STBDecoder.new(color_space: :linear)` decodes images as linear data.

## Texture import settings and compression

`TEXTURE_IMPORTER` (a `TextureImporter`) handles `STB_EXTENSIONS` plus `.ktx2`, `.hdr` and `.exr`. Its settings, stored in each texture's `.garnet.json` sidecar:

| Setting | Values | Effect |
| --- | --- | --- |
| `compression` | `none` (default), `bc1`, `bc3`, `bc4`, `bc5`, `bc7`, `astc_4x4` … `astc_12x12` | GPU block compression, encoded at import into a KTX2 artifact |
| `mipmaps` | `false` (default), `true` | A full mip chain: baked at import for compressed and HDR textures, generated on load otherwise |
| `color_space` | `srgb` (default), `linear` | `linear` for normal maps, masks and other data |
| `max_size` | `0` (default, unlimited) … `16384` | Non-destructively caps the longest side in imported artifacts and on runtime load (source file stays untouched) |
| `normal_map` | `false` (default), `true` | Forces linear color space and re-normalizes tangent-space XYZ vectors during downscaling and mip generation |

Use BC7 (or BC1 for opaque color, BC5 for two-channel data) on desktop GPUs and ASTC on Apple and mobile GPUs, choosing per platform with the importer settings' `platforms` overrides (see [content](../content/README.md#import-settings)):

```json
{"guid": "…", "kind": "texture", "settings": {"compression": "bc7", "mipmaps": true, "color_space": "srgb",
  "platforms": {"metal": {"compression": "astc_6x6"}, "ios": {"compression": "astc_6x6"}}}}
```

Compressed artifacts load like any texture (`TEXTURE_IMPORTER.load(database.import(id), settings)` or `Texture.load(source)`); renderers upload their blocks natively, or decode them on the CPU when the device lacks the format. `.hdr` and `.exr` sources import to half-float KTX2 (`compression` does not apply), and `.ktx2` sources import unchanged.

Compression runs Basis Universal's `basisu` (2.0 or newer), found on `PATH` or at `GARNET_BASISU`: `brew install basis_universal` on macOS, or build [basis_universal](https://github.com/BinomialLLC/basis_universal) with CMake elsewhere (CI does). `TextureCompressor.available?`, `.version` and `.diagnostic` report on it. Without it, textures with a compression setting import uncompressed and the importer logs the diagnostic (with install instructions) once; their artifacts are keyed by the encoder's availability, so they are imported again, compressed, once `basisu` is installed.

Concurrent imports share the first completed encoder probe. Reset the
probe with `TextureCompressor.reset` after changing `PATH` or
`GARNET_BASISU`. Isolated scene-loading workers can run the encoder
directly. Each invocation removes its temporary diagnostic log on exit.

Metadata loading retains no encoded/decoded payload. On preparation, the decoder temporarily buffers encoded content, checks metadata and decoded extent, requests RGBA8 and frees STB's allocation after copying to an owned Image. The renderer drops that Image after upload. IO stays open for its owner to close.

Default budgets: 64 MiB encoded, 256 MiB decoded. Both can be configured. STB images decode to straight-alpha RGBA8 in the decoder's color space; HDR data comes from `.hdr`/`.exr` files (half floats), not STB. Arbitrary embedded color profiles are not preserved.

The native archive is built by the LibSTBImage shard's postinstall hook. In this workspace: `make -C LibSTBImage/src/lib_stb_image/ext`, then `scripts/check-graphics decoder`. On Windows (x64, MSVC) that hook builds `stb_image.lib` with `cl` and `lib`, so run `shards install` or `garnet build` from a Developer Command Prompt with GNU make on `PATH` (`choco install make`); `basisu.exe` builds with CMake and the Visual Studio C++ tools. Tests use the existing card fixture and malformed/budget cases. No native initialization occurs on require; the default importer and decoder registrations are plain Crystal data.
