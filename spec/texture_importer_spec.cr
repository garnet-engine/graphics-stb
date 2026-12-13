require "spec"
require "../src/garnet-graphics-stb"

private alias G = Garnet::Graphics
private alias Content = Garnet::Content

private def fixture(name : String) : Content::MemorySource
  Content::MemorySource.new(File.read(File.join(__DIR__, "fixtures", name)).to_slice)
end

private def settings(json : String) : JSON::Any
  G::TEXTURE_IMPORTER.validate_settings(JSON.parse(json))
end

private def import(source : Content::Source, json : String) : Content::MemorySource
  output = IO::Memory.new
  G::TEXTURE_IMPORTER.import(source, settings(json), output)
  Content::MemorySource.new(output.to_slice)
end

# Mean absolute difference per channel between two RGBA8 images.
private def mean_error(a : G::Image, b : G::Image) : Float64
  x, y = a.bytes, b.bytes
  x.size.should eq(y.size)
  (0...x.size).sum { |index| (x[index].to_i32 - y[index]).abs } / x.size
end

private def with_basisu(path : String?, &)
  previous = ENV["GARNET_BASISU"]?
  path ? (ENV["GARNET_BASISU"] = path) : ENV.delete("GARNET_BASISU")
  G::TextureCompressor.reset
  yield
ensure
  previous ? (ENV["GARNET_BASISU"] = previous) : ENV.delete("GARNET_BASISU")
  G::TextureCompressor.reset
end

describe G::TextureImporter do
  it "describes its compression, mipmap and color space settings" do
    importer = G::TEXTURE_IMPORTER
    importer.extensions.should contain(".ktx2")
    importer.extensions.should contain(".exr")
    importer.extensions.should contain(".hdr")
    importer.settings_fields.map(&.key).should eq(["mipmaps", "compression", "color_space", "max_size", "normal_map"])
    options = importer.settings_fields[1].options || fail "no compression options"
    options.should contain("bc7")
    options.should contain("astc_6x6")
    expect_raises(ArgumentError, /compression/) { settings(%({"compression":"etc2"})) }
    platforms = settings(%({"compression":"bc7","platforms":{"ios":{"compression":"astc_6x6","max_size":1024}}}))
    Content::Importer.resolve_settings(platforms, ["ios"])["compression"].should eq(JSON::Any.new("astc_6x6"))
    Content::Importer.resolve_settings(platforms, ["ios"])["max_size"].should eq(JSON::Any.new(1024_i64))
  end

  it "finds Basis Universal's basisu 2.x" do
    G::TextureCompressor.available?.should be_true
    version = G::TextureCompressor.version || fail "no basisu version"
    version.split('.').first.to_i.should be >= 2
    G::TextureCompressor.diagnostic.should be_nil
    G::TEXTURE_IMPORTER.cache_salt(settings(%({"compression":"bc7"}))).should eq("basisu-#{version}")
    G::TEXTURE_IMPORTER.cache_salt(settings("{}")).should eq("")
  end

  {"bc7" => G::TextureFormat::BC7, "bc1" => G::TextureFormat::BC1, "bc3" => G::TextureFormat::BC3,
   "astc_4x4" => G::TextureFormat::ASTC4x4, "astc_6x6" => G::TextureFormat::ASTC6x6}.each do |name, format|
    it "imports #{name} textures to KTX2 artifacts that look like their source" do
      source = fixture("smooth.png")
      artifact = import(source, %({"compression":"#{name}","mipmaps":true}))
      G::KTX2.match?(artifact.open(&.getb_to_end)).should be_true
      texture = G::TEXTURE_IMPORTER.load(artifact, settings(%({"compression":"#{name}","mipmaps":true})))
      texture.format.should eq(format)
      {texture.width, texture.height}.should eq({64, 32})
      texture.resource.mip_levels.should eq(G.mip_levels(64, 32))
      texture.resource.info.color_space.should eq(G::ColorSpace::SRGB)
      decoded = artifact.open { |io| G::STBDecoder.new.decode(io) }
      original = source.open { |io| G::STBDecoder.new.decode(io) }
      # Same orientation and colors, within the format's error (BC1 keeps
      # only 1-bit alpha, so compare its opaque left half).
      if format.bc1?
        left = ->(image : G::Image) { G::Image.new(32, 32, Bytes.new(32 * 32 * 4) { |i| image.bytes[(i // 128) * 256 + i % 128] }) }
        mean_error(left.call(decoded), left.call(original)).should be < 4
      else
        mean_error(decoded, original).should be < (format.bc7? || format.astc4x4? ? 2.5 : 4)
      end
    end
  end

  it "keeps linear data linear, in BC5 and in uncompressed textures" do
    artifact = import(fixture("texture.png"), %({"compression":"bc5","color_space":"linear"}))
    data = artifact.open { |io| G::KTX2.read(io) }
    data.format.should eq(G::TextureFormat::BC5)
    data.color_space.should eq(G::ColorSpace::Linear)
    data.levels.size.should eq(1)
    plain = import(fixture("texture.png"), %({"color_space":"linear"}))
    texture = G::TEXTURE_IMPORTER.load(plain, settings(%({"color_space":"linear"})))
    texture.format.should eq(G::TextureFormat::RGBA8)
    texture.resource.info.color_space.should eq(G::ColorSpace::Linear)
  end

  it "imports uncompressed textures as their source bytes" do
    source = fixture("texture.png")
    import(source, "{}").open(&.getb_to_end).should eq(source.open(&.getb_to_end))
  end

  it "falls back to uncompressed imports with a diagnostic when basisu is missing" do
    with_basisu(File.join(Dir.tempdir, "no-such-basisu")) do
      G::TextureCompressor.available?.should be_false
      (G::TextureCompressor.diagnostic || fail "no diagnostic").should contain("brew install basis_universal")
      G::TEXTURE_IMPORTER.cache_salt(settings(%({"compression":"bc7"}))).should eq("uncompressed")
      source = fixture("texture.png")
      artifact = import(source, %({"compression":"bc7"}))
      artifact.open(&.getb_to_end).should eq(source.open(&.getb_to_end))
      G::TEXTURE_IMPORTER.load(artifact, settings(%({"compression":"bc7"}))).format.should eq(G::TextureFormat::RGBA8)
      expect_raises(G::TextureCompressionError, /basis_universal/) do
        G::TextureCompressor.compress(G::Image.new(1, 1, Bytes[1, 2, 3, 4]), G::TextureFormat::BC7)
      end
    end
  end

  {"environment.hdr" => G::RadianceDecoder, "environment.exr" => G::OpenEXRDecoder}.each do |name, decoder|
    it "imports #{name} to a half-float KTX2 with its mip chain" do
      source = fixture(name)
      artifact = import(source, %({"mipmaps":true,"compression":"bc7"}))
      data = artifact.open { |io| G::KTX2.read(io) }
      data.format.should eq(G::TextureFormat::RGBA16F)
      data.color_space.should eq(G::ColorSpace::Linear)
      data.levels.size.should eq(G.mip_levels(37, 21))
      original = source.open { |io| decoder.new.read(io) }
      data.levels[0].should eq(original.levels[0])
      texture = G::TEXTURE_IMPORTER.load(artifact)
      texture.format.should eq(G::TextureFormat::RGBA16F)
      texture.resource.info.format.should eq(G::ColorFormat::RGBA16F)
    end
  end

  it "imports KTX2 sources unchanged" do
    data = G::TextureData.new(G::TextureFormat::RGBA8, 1, 1, [Bytes[1, 2, 3, 4]])
    io = IO::Memory.new
    G::KTX2.write(io, data)
    import(Content::MemorySource.new(io.to_slice), %({"compression":"bc7"})).open(&.getb_to_end).should eq(io.to_slice)
  end

  it "downscales oversized textures to max_size at import and runtime without altering source" do
    source = fixture("smooth.png") # 64x32
    original_bytes = source.open(&.getb_to_end)

    artifact = import(source, %({"max_size":32}))
    tex = G::TEXTURE_IMPORTER.load(artifact, settings(%({"max_size":32})))
    {tex.width, tex.height}.should eq({32, 16})
    source.open(&.getb_to_end).should eq(original_bytes)

    # Runtime load on the original untouched source also respects max_size
    runtime_tex = G::TEXTURE_IMPORTER.load(source, settings(%({"max_size":16})))
    {runtime_tex.width, runtime_tex.height}.should eq({16, 8})

    # Normal map with mipmaps produces a linear KTX2 with renormalized mip chain
    norm_artifact = import(source, %({"max_size":32,"normal_map":true,"mipmaps":true}))
    norm_data = norm_artifact.open { |io| G::KTX2.read(io) }
    {norm_data.width, norm_data.height}.should eq({32, 16})
    norm_data.color_space.should eq(G::ColorSpace::Linear)
    norm_data.levels.size.should eq(G.mip_levels(32, 16))
  end
end

describe G::STBDecoder do
  it "decodes precomputed textures by their content, whatever their name" do
    data = G::TextureData.new(G::TextureFormat::RGBA8, 2, 1, [Bytes[255, 0, 0, 255, 0, 0, 255, 128]], color_space: G::ColorSpace::Linear)
    io = IO::Memory.new
    G::KTX2.write(io, data)
    source = Content::MemorySource.new(io.to_slice)
    texture = G::Texture.load(source, G::STBDecoder.new)
    texture.resource.layout.should eq(G::TextureLayout.new(G::TextureFormat::RGBA8, 1))
    texture.resource.info.color_space.should eq(G::ColorSpace::Linear)
    image = source.open { |input| G::STBDecoder.new.decode(input) }
    image.bytes.should eq(Bytes[255, 0, 0, 255, 0, 0, 255, 128])
    (source.open { |input| G::STBDecoder.new.texture_data(input) } || fail "no texture data").levels.should eq(data.levels)
    G::Texture.load(fixture("environment.hdr")).format.should eq(G::TextureFormat::RGBA16F)
    G::Texture.load(fixture("texture.png")).resource.layout.should be_nil
  end
end

describe G::TextureCompressor do
  it "gives every concurrent first import the same encoder version" do
    with_basisu(ENV["GARNET_BASISU"]?) do
      versions = Channel((String | Exception)?).new(8)
      8.times do
        spawn do
          versions.send(G::TextureCompressor.version)
        rescue error
          versions.send(error)
        end
      end
      results = Array.new(8) { versions.receive }
      results.each { |result| raise result if result.is_a?(Exception) }
      version = G::TextureCompressor.version || fail "expected a working basisu"
      results.should eq([version] * 8)
    end
  end

  {% if flag?(:execution_context) %}
    it "can probe and encode from a cold isolated scene-loading worker" do
      with_basisu(ENV["GARNET_BASISU"]?) do
        Fiber::ExecutionContext::Isolated.new("texture-import") do
          artifact = import(fixture("smooth.png"), %({"compression":"bc7"}))
          data = artifact.open { |io| G::KTX2.read(io) }
          data.format.should eq(G::TextureFormat::BC7)
        end.wait
        G::TextureCompressor.available?.should be_true
      end
    end
  {% end %}
end
