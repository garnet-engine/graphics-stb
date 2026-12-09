require "spec"
require "../src/garnet-graphics-stb"
require "file/tempfile"

describe Garnet::Graphics::STBDecoder do
  it "decodes an image file through IO and retains only source metadata in its descriptor" do
    file = File.tempfile("garnet_stb_card", ".png")
    begin
      file.write(PNG)
      file.close
      source = Garnet::Content::FileSource.new(file.path)
      decoder = Garnet::Graphics::STBDecoder.new
      texture = Garnet::Graphics::Texture.load(source, decoder)
      texture.width.should be > 0
      texture.resource.source.same?(source).should be_true
      source.open do |io|
        image = decoder.decode(io)
        image.width.should eq(texture.width)
        image.pixels.size.should eq(image.width * image.height * 4)
        io.closed?.should be_false
      end
    ensure
      file.delete
    end
  end

  it "rejects malformed input and enforces the encoded byte budget" do
    decoder = Garnet::Graphics::STBDecoder.new(max_encoded_bytes: 4)
    expect_raises(IO::Error) { decoder.info(IO::Memory.new(Bytes[1, 2, 3])) }
    expect_raises(IO::Error) { decoder.decode(IO::Memory.new(Bytes.new(5))) }
  end
end

# A 2x1 RGBA PNG.
private PNG = Bytes[137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 2, 0, 0, 0, 1, 8, 6, 0, 0, 0, 244, 34, 127, 138, 0, 0, 0, 15, 73, 68, 65, 84, 120, 156, 99, 248, 207, 192, 240, 31, 8, 27, 0, 16, 121, 3, 126, 125, 99, 206, 215, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]

describe "Garnet::Graphics::Texture.load" do
  it "loads encoded images from a source with the default STB decoder" do
    texture = Garnet::Graphics::Texture.load(Garnet::Content::MemorySource.new(PNG))
    {texture.width, texture.height}.should eq({2, 1})
    texture.resource.decoder.should be_a(Garnet::Graphics::STBDecoder)
    expect_raises(IO::Error) { Garnet::Graphics::Texture.load(Garnet::Content::MemorySource.new(Bytes[1, 2, 3])) }
    Garnet::Graphics::Texture.load(Garnet::Content::MemorySource.new(PNG), mipmaps: true).resource.mip_levels.should eq(2)
  end

  it "registers a default texture importer" do
    importer = Garnet::Content::Importer.default?("texture").should_not be_nil
    importer.extensions.should contain(".png")
    importer.import(Garnet::Content::MemorySource.new(PNG), importer.default_settings, IO::Memory.new)
  end

  it "builds mip chains from the mipmaps import setting and makes thumbnails" do
    importer = Garnet::Graphics::TEXTURE_IMPORTER
    importer.default_settings.should eq(JSON.parse(%({"mipmaps":false,"compression":"none","color_space":"srgb","max_size":0,"normal_map":false})))
    source = Garnet::Content::MemorySource.new(PNG)
    importer.load(source).resource.mip_levels.should eq(1)
    importer.load(source, JSON.parse(%({"mipmaps":true}))).resource.mip_levels.should eq(2)
    expect_raises(ArgumentError) { importer.validate_settings(JSON.parse(%({"mipmaps":"yes"}))) }
    bytes = importer.thumbnail(source, importer.default_settings) || fail "No thumbnail"
    thumbnail = Garnet::Graphics::Thumbnail.decode(bytes) || fail "Not a thumbnail"
    {thumbnail.width, thumbnail.height}.should eq({2, 1})
  end
end
