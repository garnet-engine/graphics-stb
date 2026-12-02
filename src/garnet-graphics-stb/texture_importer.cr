require "log"
require "./texture_compressor"

module Garnet::Graphics
  # The "texture" importer: images STB reads (`STB_EXTENSIONS`) and
  # precomputed textures (`.ktx2`, `.hdr`, `.exr`).
  #
  # Its settings:
  #
  # * `compression` (default `"none"`): `"bc1"` (opaque color, 4 bpp),
  #   `"bc3"` (color and alpha, 8 bpp), `"bc4"` (one channel), `"bc5"` (two
  #   channels), `"bc7"` (high-quality color and alpha, 8 bpp) for desktop
  #   GPUs, or `"astc_4x4"` to `"astc_12x12"` (8 down to 0.89 bpp) for Apple
  #   and mobile GPUs. A compressed image imports to a KTX2 artifact, its
  #   blocks encoded by `TextureCompressor` (Basis Universal's `basisu`).
  #   Choose per platform with the `"platforms"` overrides, for example
  #   `{"compression": "bc7", "platforms": {"ios": {"compression": "astc_6x6"}}}`.
  # * `mipmaps` (default false): a full mip chain, generated at import for
  #   compressed and HDR textures and when the texture loads otherwise.
  # * `color_space` (default `"srgb"`): `"linear"` for data such as normal
  #   maps and masks, which are then sampled and filtered without sRGB
  #   decoding.
  #
  # `.hdr` and `.exr` sources import to half-float KTX2 artifacts (their
  # `compression` is ignored: HDR block formats are not produced) and
  # `.ktx2` sources import as they are.
  #
  # When `basisu` is missing or fails, a compressed texture imports
  # uncompressed (its source bytes, like `"none"`) and the importer logs
  # `TextureCompressor.diagnostic` once; `#cache_salt` keys those artifacts
  # apart, so they are imported again, compressed, once `basisu` works.
  class TextureImporter < Content::Importer
    Log = ::Log.for("garnet.texture_importer")

    # The `compression` setting's choices and their formats.
    COMPRESSIONS = {
      "none"       => nil,
      "bc1"        => TextureFormat::BC1,
      "bc3"        => TextureFormat::BC3,
      "bc4"        => TextureFormat::BC4,
      "bc5"        => TextureFormat::BC5,
      "bc7"        => TextureFormat::BC7,
      "astc_4x4"   => TextureFormat::ASTC4x4,
      "astc_5x4"   => TextureFormat::ASTC5x4,
      "astc_5x5"   => TextureFormat::ASTC5x5,
      "astc_6x5"   => TextureFormat::ASTC6x5,
      "astc_6x6"   => TextureFormat::ASTC6x6,
      "astc_8x5"   => TextureFormat::ASTC8x5,
      "astc_8x6"   => TextureFormat::ASTC8x6,
      "astc_8x8"   => TextureFormat::ASTC8x8,
      "astc_10x5"  => TextureFormat::ASTC10x5,
      "astc_10x6"  => TextureFormat::ASTC10x6,
      "astc_10x8"  => TextureFormat::ASTC10x8,
      "astc_10x10" => TextureFormat::ASTC10x10,
      "astc_12x10" => TextureFormat::ASTC12x10,
      "astc_12x12" => TextureFormat::ASTC12x12,
    } of String => TextureFormat?

    @warned = false

    def kind : String
      "texture"
    end

    def extensions : Array(String)
      STB_EXTENSIONS + PRECOMPUTED_EXTENSIONS
    end

    def version : Int32
      2
    end

    def settings_fields : Array(Content::SettingField)
      [
        Content::SettingField.new("mipmaps", :boolean, JSON::Any.new(false), label: "Mipmaps"),
        Content::SettingField.new("compression", :choice, JSON::Any.new("none"), label: "Compression",
          options: COMPRESSIONS.keys),
        Content::SettingField.new("color_space", :choice, JSON::Any.new("srgb"), label: "Color space",
          options: ["srgb", "linear"]),
      ]
    end

    # The encoder version when *settings* ask for compression, so artifacts
    # made with a different encoder (or none) are imported again.
    def cache_salt(settings : JSON::Any) : String
      return "" unless compression(settings)
      TextureCompressor.version.try { |version| "basisu-#{version}" } || "uncompressed"
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      encoded = source.open(&.getb_to_end)
      if precomputed = Graphics.texture_decoder?(encoded[0, {encoded.size, 12}.min])
        data = precomputed.read(IO::Memory.new(encoded, writeable: false))
        if precomputed.is_a?(KTX2Decoder)
          output.write(encoded)
        else
          data = data.with_mip_chain(Graphics.mip_levels(data.width, data.height)) if mipmaps?(settings)
          KTX2.write(output, data)
        end
        return
      end
      if format = compression(settings)
        if data = compress(encoded, format, settings)
          return KTX2.write(output, data)
        end
      end
      STBDecoder.new(color_space: color_space(settings)).info(IO::Memory.new(encoded, writeable: false))
      output.write(encoded)
    end

    # Loads an artifact (or source) as a texture with *settings*: compressed
    # and HDR artifacts with their stored levels, other images decoded on
    # upload in the `color_space` setting with a chain when `mipmaps` is set.
    def load(source : Content::Source, settings : JSON::Any = default_settings) : Texture
      Texture.load(source, STBDecoder.new(color_space: color_space(settings)), mipmaps: mipmaps?(settings))
    end

    def thumbnail(source : Content::Source, settings : JSON::Any) : Bytes?
      Thumbnail.encode(source.open { |io| STBDecoder.new(color_space: color_space(settings)).decode(io) })
    end

    private def compress(encoded : Bytes, format : TextureFormat, settings : JSON::Any) : TextureData?
      unless TextureCompressor.available?
        warn_once(TextureCompressor.diagnostic || "basisu is unavailable")
        return
      end
      image = STBDecoder.new(color_space: color_space(settings)).decode(IO::Memory.new(encoded, writeable: false))
      TextureCompressor.compress(image, format, mipmaps: mipmaps?(settings))
    rescue error : TextureCompressionError
      Log.warn { "#{error.message}; importing the texture uncompressed" }
      nil
    end

    private def warn_once(message : String) : Nil
      return if @warned
      @warned = true
      Log.warn { message }
    end

    private def compression(settings : JSON::Any) : TextureFormat?
      settings["compression"]?.try(&.as_s?).try { |name| COMPRESSIONS[name]? }
    end

    private def mipmaps?(settings : JSON::Any) : Bool
      settings["mipmaps"]?.try(&.as_bool?) || false
    end

    private def color_space(settings : JSON::Any) : ColorSpace
      settings["color_space"]?.try(&.as_s?) == "linear" ? ColorSpace::Linear : ColorSpace::SRGB
    end
  end

  # The default "texture" importer (see `TextureImporter`), registered when
  # this shard is required.
  TEXTURE_IMPORTER = TextureImporter.new
end
