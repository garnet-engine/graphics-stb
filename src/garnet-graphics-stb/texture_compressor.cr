require "log"
require "file_utils"

module Garnet::Graphics
  # Raised when `TextureCompressor` cannot compress a texture: the encoder
  # is missing, fails or writes something unreadable.
  class TextureCompressionError < Error
  end

  # Compresses images to GPU block formats at import time with Basis
  # Universal's `basisu` command-line encoder (version 2.0 or newer).
  #
  # BCn formats are encoded with `basisu -dds` (its BC7 encoder is
  # `bc7e`-derived) and ASTC with `basisu -ldr_WxH`, both as plain blocks
  # (not Basis supercompressed), with an optional mip chain filtered in
  # the image's color space. The result is a `TextureData` ready to write
  # as KTX2.
  #
  # `basisu` is found on `PATH`, or at the path in the `GARNET_BASISU`
  # environment variable. Install it with `brew install basis_universal`
  # (macOS) or build it from https://github.com/BinomialLLC/basis_universal.
  #
  # ```
  # if Graphics::TextureCompressor.available?
  #   data = Graphics::TextureCompressor.compress(image, TextureFormat::BC7, mipmaps: true)
  # else
  #   puts Graphics::TextureCompressor.diagnostic
  # end
  # ```
  module TextureCompressor
    Log = ::Log.for("garnet.texture_compressor")

    # The formats `.compress` produces.
    FORMATS = [TextureFormat::BC1, TextureFormat::BC3, TextureFormat::BC4, TextureFormat::BC5, TextureFormat::BC7] +
              Graphics::ASTC_BLOCKS.map_with_index { |_, index| TextureFormat.from_value(TextureFormat::ASTC4x4.value + index) }

    @@probe_lock = Mutex.new
    @@probed = false
    @@encoder : Tuple(String, String)?

    # The `basisu` executable used, or nil when there is none.
    def self.tool : String?
      encoder.try(&.first)
    end

    # The encoder's version (such as `"2.50.0"`), or nil when it is missing.
    def self.version : String?
      encoder.try(&.last)
    end

    # Whether `basisu` is installed and runs.
    def self.available? : Bool
      !version.nil?
    end

    # Explains how to install the encoder when it is missing; nil when it
    # is available.
    def self.diagnostic : String?
      return if available?
      "Texture compression needs Basis Universal's basisu 2.0 or newer, which was not found " \
      "(looked for #{ENV["GARNET_BASISU"]? || "basisu on PATH"}). Textures with a compression setting " \
      "import uncompressed until it is installed: `brew install basis_universal` on macOS, or build " \
      "https://github.com/BinomialLLC/basis_universal and put basisu on PATH (or set GARNET_BASISU)."
    end

    # Looks for the encoder again, after `PATH` or `GARNET_BASISU` changed.
    def self.reset : Nil
      @@probe_lock.synchronize do
        @@probed = false
        @@encoder = nil
      end
    end

    # Compresses *image* to *format*, with a full mip chain when *mipmaps*.
    # The texture keeps the image's color space, except BC4 and BC5, which
    # store linear channels. Raises `TextureCompressionError` when the
    # encoder is missing or fails, and `ArgumentError` for formats it does
    # not produce.
    def self.compress(image : Image, format : TextureFormat, *, mipmaps : Bool = false) : TextureData
      raise ArgumentError.new("basisu does not produce #{format}") unless FORMATS.includes?(format)
      executable = tool || raise TextureCompressionError.new(diagnostic || "basisu is unavailable")
      linear = image.color_space.linear? || format.bc4? || format.bc5?
      directory = File.tempname("garnet-basisu")
      Dir.mkdir(directory)
      begin
        input = File.join(directory, "source.tga")
        File.write(input, tga(image))
        output = File.join(directory, format.astc? ? "out.ktx2" : "out.dds")
        run(executable, arguments(format, input, output, linear, mipmaps))
        data = read_output(output, image, format)
        TextureData.new(format, data.width, data.height, data.levels,
          color_space: linear ? ColorSpace::Linear : ColorSpace::SRGB, alpha_mode: image.alpha_mode)
      ensure
        FileUtils.rm_rf(directory)
      end
    end

    private def self.read_output(path : String, image : Image, format : TextureFormat) : TextureData
      data = File.open(path) { |io| format.astc? ? KTX2.read(io) : DDS.read(io) }
      unless data.format == format && data.width == image.width && data.height == image.height
        raise TextureCompressionError.new("basisu wrote #{data.format} #{data.width}x#{data.height}, expected #{format} #{image.width}x#{image.height}")
      end
      data
    rescue error : IO::Error
      raise TextureCompressionError.new("basisu output unreadable: #{error.message}", cause: error)
    end

    private def self.arguments(format : TextureFormat, input : String, output : String, linear : Bool, mipmaps : Bool) : Array(String)
      arguments = if format.astc?
                    ["-ldr_#{format.block_width}x#{format.block_height}", "-ktx2_no_zstandard"]
                  else
                    ["-dds", "-dds_format", format.to_s]
                  end
      arguments << "-mipmap" if mipmaps
      arguments << "-linear" if linear
      arguments + ["-output_file", output, input]
    end

    # An IO::Memory redirect starts two pipe readers on other fibers. A
    # Windows isolated worker cannot service their completion events.
    private def self.capture(executable : String, arguments : Array(String))
      log = File.tempfile("garnet-basisu-", ".log")
      status = Process.run(executable, arguments, output: log, error: log)
      log.rewind
      {status, log.gets_to_end}
    ensure
      if log
        log.close
        log.delete
      end
    end

    private def self.run(executable : String, arguments : Array(String)) : Nil
      status, log = capture(executable, arguments)
      return if status.success?
      raise TextureCompressionError.new("basisu failed (#{status.exit_code}): #{log.lines.last(5).join(" ")}")
    rescue error : File::Error | IO::Error
      raise TextureCompressionError.new("Could not run #{executable}: #{error.message}", cause: error)
    end

    # An uncompressed 32-bit TGA of *image*, top-left origin.
    private def self.tga(image : Image) : Bytes
      width, height = image.width, image.height
      raise ArgumentError.new("TGA images are at most 65535 texels across") unless width <= 0xFFFF && height <= 0xFFFF
      output = Bytes.new(18 + width * height * 4)
      output[2] = 2_u8 # uncompressed true color
      IO::ByteFormat::LittleEndian.encode(width.to_u16, output[12, 2])
      IO::ByteFormat::LittleEndian.encode(height.to_u16, output[14, 2])
      output[16] = 32_u8
      output[17] = 0x28_u8 # 8 alpha bits, top-left origin
      pixels = image.bytes
      height.times do |y|
        width.times do |x|
          source = y * image.row_stride + x * 4
          target = 18 + (y * width + x) * 4
          output[target] = pixels[source + 2]
          output[target + 1] = pixels[source + 1]
          output[target + 2] = pixels[source]
          output[target + 3] = pixels[source + 3]
        end
      end
      output
    end

    # Do not let a simultaneous import cache an uncompressed result while
    # the first caller is still waiting for the version command.
    private def self.encoder : Tuple(String, String)?
      @@probe_lock.synchronize do
        unless @@probed
          @@encoder = probe
          @@probed = true
        end
        @@encoder
      end
    end

    private def self.probe : Tuple(String, String)?
      candidate = ENV["GARNET_BASISU"]? || Process.find_executable("basisu")
      return unless candidate
      status, log = capture(candidate, ["-version"])
      match = log.match(/v(\d+)\.(\d+)\.?(\d+)?/)
      if status.success? && match && match[1].to_i >= 2
        {candidate, "#{match[1]}.#{match[2]}.#{match[3]? || 0}"}
      else
        Log.warn { "Ignoring #{candidate}: texture compression needs basisu 2.0 or newer (#{log.lines.first?})" }
        nil
      end
    rescue error : File::Error | IO::Error
      Log.warn { "Could not run #{candidate}: #{error.message}" }
      nil
    end
  end
end
