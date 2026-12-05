require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

alias PakContent = Garnet::Content

private def with_temp_dir(prefix = "garnet-pak-", &)
  dir = File.join(Dir.tempdir, "#{prefix}#{Random::Secure.hex(8)}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Garnet::Content::Pak do
  it "packs, reads, seeks, verifies, and unpacks archives with LZ4 and uncompressed entries" do
    with_temp_dir do |dir|
      src_dir = File.join(dir, "src")
      Dir.mkdir_p(File.join(src_dir, "data"))
      Dir.mkdir_p(File.join(src_dir, "textures"))
      Dir.mkdir_p(File.join(src_dir, ".hidden"))

      json_body = %({"tiles":[#{(["\"grass\""] * 80).join(",")}]})
      png_body = Bytes.new(512) { |i| (i & 0xFF).to_u8 }
      File.write(File.join(src_dir, "data", "level.json"), json_body)
      File.write(File.join(src_dir, "data", "level.json.garnet.json"), %({"guid":"x","kind":"json"}))
      File.write(File.join(src_dir, "textures", "hero.png"), png_body)
      File.write(File.join(src_dir, ".hidden", "secret.txt"), "skip me")

      manifest = PakContent::Manifest.new([
        PakContent::Asset.new("level", "data/level.json", ["hero"]),
        PakContent::Asset.new("hero", "textures/hero.png"),
      ]).with_digests(src_dir)

      pak_path = File.join(dir, "assets.pak")
      written = PakContent::Pak.pack(src_dir, pak_path, compression: PakContent::Pak::Compression::LZ4, manifest: manifest)
      written.map(&.path).should eq(["data/level.json", "manifest.json", "textures/hero.png"])

      # Test both mmap and file-seek modes
      [true, false].each do |use_mmap|
        PakContent::Pak.open(pak_path, mmap: use_mmap) do |pak|
          pak.size.should eq(3)
          pak.includes?("data/level.json").should be_true
          pak.includes?(".hidden/secret.txt").should be_false
          pak.includes?("data/level.json.garnet.json").should be_false

          level_entry = pak.entry("data/level.json")
          level_entry.compressed?.should be_true
          level_entry.stored_size.should be < level_entry.original_size

          # .png skips LZ4 by default so it streams uncompressed via seekable slice reader
          hero_entry = pak.entry("textures/hero.png")
          hero_entry.compressed?.should be_false
          hero_entry.stored_size.should eq(512_u64)

          pak.read_bytes("data/level.json").should eq(json_body.to_slice)
          pak.read_bytes("textures/hero.png").should eq(png_body)

          # Seekable IO on uncompressed entry
          pak.open("textures/hero.png") do |io|
            io.pos.should eq(0)
            io.seek(100)
            io.pos.should eq(100)
            slice = Bytes.new(4)
            io.read_fully(slice)
            slice.should eq(Bytes[100, 101, 102, 103])
            io.seek(-2, IO::Seek::Current)
            io.read_byte.should eq(102_u8)
            io.seek(-3, IO::Seek::End)
            tail = Bytes.new(3)
            io.read_fully(tail)
            tail.should eq(Bytes[253, 254, 255])
            io.rewind
            io.pos.should eq(0)
            expect_raises(IO::Error) { io.write(Bytes[1]) }
            expect_raises(IO::Error) { io.seek(-1) }
          end

          embedded = pak.manifest?
          embedded.should_not be_nil
          embedded.try(&.assets.map(&.id)).should eq(["level", "hero"])

          pak.verify!
        end
      end

      # Unpack and verify extracted files match byte-for-byte
      unpacked = File.join(dir, "unpacked")
      PakContent::Pak.open(pak_path, &.unpack(unpacked))
      File.read(File.join(unpacked, "data", "level.json")).should eq(json_body)
      File.read(File.join(unpacked, "textures", "hero.png")).to_slice.should eq(png_body)
    end
  end

  it "supports in-memory archives, Manifest resolution, and Loader decoding" do
    io = IO::Memory.new
    writer = PakContent::Pak::Writer.new(io, compression: PakContent::Pak::Compression::LZ4)
    writer.add("world/mesh.txt", ("mesh-data " * 20).to_slice)
    writer.add("world/root.txt", "root-data".to_slice)
    writer.finish

    pak = PakContent::Pak.from_bytes(io.to_slice)
    begin
      manifest = PakContent::Manifest.new([
        PakContent::Asset.new("root", "world/root.txt", ["mesh"]),
        PakContent::Asset.new("mesh", "world/mesh.txt"),
      ]).with_digests(pak)

      loader = PakContent::Loader.new(manifest, pak, capacity: 2)
      begin
        req = loader.request(["root"]) do |sources|
          sources["mesh"].open(&.gets_to_end) + "|" + sources["root"].open(&.gets_to_end)
        end
        req.wait.should eq(("mesh-data " * 20) + "|root-data")
      ensure
        loader.close
      end
    ensure
      pak.close
    end
  end

  it "detects corrupted archive payloads on verify! and raises ClosedError after close" do
    io = IO::Memory.new
    writer = PakContent::Pak::Writer.new(io, compression: PakContent::Pak::Compression::None)
    entry = writer.add("hello.txt", "hello world".to_slice)
    writer.finish

    raw = io.to_slice.dup
    # Flip a byte inside the payload
    raw[entry.offset.to_i32] ^= 0xFF_u8

    pak = PakContent::Pak.from_bytes(raw)
    expect_raises(PakContent::ChangedSource) { pak.verify! }
    expect_raises(PakContent::ChangedSource) { pak.read_bytes("hello.txt", verify: true) }

    reader = pak.source("hello.txt").open
    pak.close
    pak.closed?.should be_true
    expect_raises(PakContent::ClosedError) { reader.read(Bytes.new(4)) }
    expect_raises(PakContent::ClosedError) { pak.source("hello.txt") }
    reader.close
  end

  it "rejects unsafe paths, duplicate paths, and invalid headers" do
    io = IO::Memory.new
    writer = PakContent::Pak::Writer.new(io)
    writer.add("a.txt", "one".to_slice)
    expect_raises(ArgumentError) { writer.add("a.txt", "two".to_slice) }
    expect_raises(ArgumentError) { writer.add("../escape.txt", "bad".to_slice) }
    expect_raises(ArgumentError) { writer.add("/abs.txt", "bad".to_slice) }
    expect_raises(ArgumentError) { writer.add("a\\b.txt", "bad".to_slice) }
    writer.finish

    expect_raises(PakContent::Error) { PakContent::Pak.from_bytes("NOPE".to_slice) }
    expect_raises(PakContent::Error) { PakContent::Pak.from_bytes(Bytes.new(40, 0_u8)) }
  end
end
