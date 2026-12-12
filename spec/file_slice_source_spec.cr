require "spec"
require "file_utils"
require "../src/garnet-content"

describe Garnet::Content::FileSliceSource do
  it "reads and seeks within a bounded slice of a FileSource without copying the file into memory" do
    root = File.join(Dir.tempdir, "garnet-file-slice-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    begin
      path = File.join(root, "archive.bin")
      File.write(path, "HEADER--PAYLOAD-DATA--TRAILER")
      file_source = Garnet::Content::FileSource.new(path)
      slice = Garnet::Content::FileSliceSource.new(file_source, 8_i64, 12_i64)

      slice.path.should eq(File.expand_path(path))
      slice.open(&.gets_to_end).should eq("PAYLOAD-DATA")

      slice.open do |io|
        io.seek(8, IO::Seek::Set)
        io.pos.should eq(8_i64)
        io.gets_to_end.should eq("DATA")
        io.rewind
        io.pos.should eq(0_i64)
        buf = Bytes.new(7)
        io.read_fully(buf)
        String.new(buf).should eq("PAYLOAD")
      end

      expect_raises(ArgumentError) { Garnet::Content::FileSliceSource.new(file_source, -1_i64, 4_i64) }
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "copies MemorySource bytes directly via copy_into" do
    source = Garnet::Content::MemorySource.new("abcdef".to_slice)
    source.bytesize.should eq(6)
    dest = Bytes.new(6)
    source.copy_into(dest).should be_true
    String.new(dest).should eq("abcdef")
    source.copy_into(Bytes.new(4)).should be_false
  end
end
