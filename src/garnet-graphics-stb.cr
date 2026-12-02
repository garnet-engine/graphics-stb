require "garnet-graphics"
require "lib_stb_image"

module Garnet::Graphics
  # Decodes encoded image data to an RGBA8 image using stb_image.
  #
  # Both `#info` and `#decode` read the remaining bytes of their borrowed
  # stream. Each enforces the encoded and decoded size limits.
  #
  # Precomputed textures are recognized by their first bytes and handed to
  # their decoder whatever the file is called: KTX2 (`KTX2Decoder`), OpenEXR
  # (`OpenEXRDecoder`) and Radiance `.hdr` (`RadianceDecoder`). So a texture
  # importer's compressed artifact loads through the same decoder as the
  # PNG it came from.
  class STBDecoder < ImageDecoder
    # The color space of the images STB decodes (precomputed textures carry
    # their own).
    getter color_space : ColorSpace

    # Sets per-image limits in bytes (64 MiB encoded and 256 MiB decoded by default).
    # Raises `ArgumentError` for a nonpositive limit and `IO::Error` when a read exceeds a limit.
    # *color_space* is how decoded images are interpreted: sRGB color by
    # default, or linear data (normal maps, masks).
    def initialize(@max_encoded_bytes = 64 * 1024 * 1024, @max_decoded_bytes = 256 * 1024 * 1024, *,
                   @color_space : ColorSpace = ColorSpace::SRGB)
      raise ArgumentError.new("Decoder budgets must be positive") unless @max_encoded_bytes > 0 && @max_decoded_bytes > 0
    end

    def info(io : IO) : ImageInfo
      describe(io)[0]
    end

    def describe(io : IO) : Tuple(ImageInfo, TextureLayout?)
      encoded = read_encoded(io)
      if precomputed = Graphics.texture_decoder?(encoded[0, {encoded.size, 12}.min])
        return precomputed.describe(IO::Memory.new(encoded, writeable: false))
      end
      {inspect_bytes(encoded), nil}
    end

    def texture_data(io : IO) : TextureData?
      encoded = read_encoded(io)
      Graphics.texture_decoder?(encoded[0, {encoded.size, 12}.min]).try(&.read(IO::Memory.new(encoded, writeable: false)))
    end

    def decode(io : IO) : Image
      encoded = read_encoded(io)
      if precomputed = Graphics.texture_decoder?(encoded[0, {encoded.size, 12}.min])
        return precomputed.decode(IO::Memory.new(encoded, writeable: false))
      end
      info = inspect_bytes(encoded)
      data = LibSTBImage.load_from_memory(encoded, encoded.size, out width, out height, out channels, 4)
      raise IO::Error.new("STB could not decode image") if data.null?
      begin
        raise IO::Error.new("Decoded dimensions differ from metadata") unless width == info.width && height == info.height
        Image.new(width, height, data.to_slice(info.row_stride * height), color_space: info.color_space)
      ensure
        LibSTBImage.image_free(data.as(Void*))
      end
    end

    private def inspect_bytes(bytes : Bytes) : ImageInfo
      if LibSTBImage.info_from_memory(bytes, bytes.size, out width, out height, out channels) == 0
        raise IO::Error.new("STB could not identify image")
      end
      info = ImageInfo.new(width, height, nil, @color_space)
      raise IO::Error.new("Decoded image exceeds budget") if info.row_stride.to_i64 * height > @max_decoded_bytes
      info
    end

    private def read_encoded(io : IO) : Bytes
      buffer = Bytes.new(16 * 1024)
      output = IO::Memory.new
      while (count = io.read(buffer)) > 0
        raise IO::Error.new("Encoded image exceeds budget") if output.size.to_i64 + count > @max_encoded_bytes
        output.write(buffer[0, count])
      end
      output.to_slice
    end
  end

  struct Texture
    # Reads image metadata from *source* with a default `STBDecoder`.
    #
    # Equivalent to `Texture.load(source, STBDecoder.new, mipmaps: mipmaps)`;
    # pass a decoder explicitly to change its byte budgets.
    def self.load(source : Content::Source, *, mipmaps : Bool = false) : Texture
      load(source, STBDecoder.new, mipmaps: mipmaps)
    end
  end

  # The image file extensions STB reads.
  STB_EXTENSIONS = [".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif", ".psd", ".pnm", ".ppm", ".pgm"]

  # The extensions of precomputed textures `STBDecoder` hands to their own
  # decoders.
  PRECOMPUTED_EXTENSIONS = [".ktx2", ".hdr", ".exr"]
end

require "./garnet-graphics-stb/texture_compressor"
require "./garnet-graphics-stb/texture_importer"

Garnet::Content::Importer.register(Garnet::Graphics::TEXTURE_IMPORTER)
Garnet::Graphics::ImageDecoder.default = Garnet::Graphics::STBDecoder.new unless Garnet::Graphics::ImageDecoder.default?
