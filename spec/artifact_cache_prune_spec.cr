require "spec"
require "file_utils"
require "../src/garnet-content"

describe Garnet::Content::ArtifactCache do
  it "prunes artifacts not kept, in a directory whose name looks like a glob pattern" do
    root = File.join(Dir.tempdir, "garnet [cache] {#{Random::Secure.hex(6)}}")
    begin
      cache = Garnet::Content::ArtifactCache.new(root)
      keep, drop = "aa" + "1" * 62, "bb" + "2" * 62
      {keep, drop}.each { |key| cache.fetch(key) { |io| io << key } }
      File.write(File.join(root, "stray-file"), "not a bucket")

      cache.prune([keep])

      cache.includes?(keep).should be_true
      cache.includes?(drop).should be_false
      File.exists?(File.join(root, "stray-file")).should be_true
    ensure
      FileUtils.rm_rf(root) if root
    end
  end
end
