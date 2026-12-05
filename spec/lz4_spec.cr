require "spec"
require "../src/garnet-content"

describe Garnet::Content::LZ4 do
  it "round-trips empty, tiny, repetitive, and multi-block inputs" do
    samples = [
      Bytes.empty,
      "a".to_slice,
      "hello world!".to_slice,
      ("Garnet Engine Asset Pack! " * 200).to_slice,
      Bytes.new(4096, 0xAB_u8),                               # pure RLE overlapping match (offset = 1)
      Bytes.new(1024) { |i| (i % 3).to_u8 },                  # short overlapping match (offset = 3)
      Bytes.new(10_000) { |i| ((i * 31 + 17) & 0xFF).to_u8 }, # periodic pattern with long distances
    ]

    samples.each do |sample|
      compressed = Garnet::Content::LZ4.compress(sample)
      decompressed = Garnet::Content::LZ4.decompress(compressed, sample.size)
      decompressed.should eq(sample)
    end
  end

  it "achieves strong compression on repetitive data" do
    input = ("{\"entity\":\"tree\",\"x\":10,\"y\":20,\"scale\":1.0}\n" * 100).to_slice
    compressed = Garnet::Content::LZ4.compress(input)
    compressed.size.should be < (input.size // 4)
    Garnet::Content::LZ4.decompress(compressed, input.size).should eq(input)
  end

  it "round-trips pseudo-random incompressible data with long literal runs (>255 bytes)" do
    state = 0x12345678_u32
    input = Bytes.new(2048) do
      state = state &* 1_664_525_u32 &+ 1_013_904_223_u32
      ((state >> 16) & 0xFF).to_u8
    end
    compressed = Garnet::Content::LZ4.compress(input)
    Garnet::Content::LZ4.decompress(compressed, input.size).should eq(input)
  end

  it "rejects malformed or mismatched LZ4 blocks" do
    valid = Garnet::Content::LZ4.compress(("repeat " * 40).to_slice)
    expect_raises(Garnet::Content::Error) { Garnet::Content::LZ4.decompress(valid, -1) }
    expect_raises(Garnet::Content::Error) { Garnet::Content::LZ4.decompress(valid, 10) }
    expect_raises(Garnet::Content::Error) { Garnet::Content::LZ4.decompress(Bytes.empty, 5) }
    expect_raises(Garnet::Content::Error) { Garnet::Content::LZ4.decompress(Bytes[0x00], 0) }
    # Zero match offset after 4 literals
    expect_raises(Garnet::Content::Error) { Garnet::Content::LZ4.decompress(Bytes[0x40, 1, 2, 3, 4, 0, 0], 10) }
    # Match offset larger than current output
    expect_raises(Garnet::Content::Error) { Garnet::Content::LZ4.decompress(Bytes[0x10, 65, 5, 0], 10) }
    # Truncated literal payload
    expect_raises(Garnet::Content::Error) { Garnet::Content::LZ4.decompress(Bytes[0x50, 1, 2], 5) }
  end
end
