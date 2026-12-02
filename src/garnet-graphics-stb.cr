require "garnet-graphics"
require "lib_stb_image"

module Garnet::Graphics
  # Decodes encoded image data to an RGBA8 image using stb_image.
  #
  # Both `#info` and `#decode` read the remaining bytes of their borrowed
  # stream. Each enforces the encoded and decoded size limits.
  class STBDecoder < ImageDecoder
    # Sets per-image limits in bytes (64 MiB encoded and 256 MiB decoded by default).
    # Raises `ArgumentError` for a nonpositive limit and `IO::Error` when a read exceeds a limit.
    def initialize(@max_encoded_bytes = 64 * 1024 * 1024, @max_decoded_bytes = 256 * 1024 * 1024)
      raise ArgumentError.new("Decoder budgets must be positive") unless @max_encoded_bytes > 0 && @max_decoded_bytes > 0
    end

    def info(io : IO) : ImageInfo
      inspect_bytes(read_encoded(io))
    end

    def decode(io : IO) : Image
      encoded = read_encoded(io)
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
      info = ImageInfo.new(width, height)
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

  # The file extensions `STBDecoder` reads, as registered for the "texture" kind.
  STB_EXTENSIONS = [".png", ".jpg", ".jpeg", ".bmp", ".tga", ".gif", ".psd", ".pnm", ".ppm", ".pgm"]
end

module Garnet::Graphics
  # The "texture" importer for `STB_EXTENSIONS`: its `mipmaps` setting
  # builds a mip chain when the texture loads, and its thumbnail is the
  # image shrunk to `Thumbnail::SIZE`.
  TEXTURE_IMPORTER = Content::LoaderImporter(Texture).new("texture", STB_EXTENSIONS,
    settings_fields: [Content::SettingField.new("mipmaps", :boolean, JSON::Any.new(false), label: "Mipmaps")],
    thumbnail: ->(source : Content::Source, _settings : JSON::Any) {
      Thumbnail.encode(source.open { |io| STBDecoder.new.decode(io) }).as(Bytes?)
    }) do |source, settings|
    Texture.load(source, mipmaps: settings["mipmaps"]?.try(&.as_bool?) || false)
  end
end

Garnet::Content::Importer.register(Garnet::Graphics::TEXTURE_IMPORTER)
Garnet::Graphics::ImageDecoder.default = Garnet::Graphics::STBDecoder.new unless Garnet::Graphics::ImageDecoder.default?
