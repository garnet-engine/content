require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

# Filesystem operations can suspend a writer while a reader on the same
# scheduler is checking whether a scene artifact is safe to use.
private class YieldingImportLog < Garnet::Content::ImportLog
  getter saving = Channel(Nil).new

  private def save : Nil
    @saving.send(nil)
    Fiber.yield
    super
  end
end

describe Garnet::Content::ImportLog do
  it "lets a suspended writer finish when another fiber reads the last good artifact" do
    directory = File.join(Dir.tempdir, "garnet-import-#{Random::Secure.hex(6)}")
    log = YieldingImportLog.new(directory)
    done = Channel(Nil).new(1)
    spawn do
      log.succeeded("harbor", "mesh")
      done.send(nil)
    end
    log.saving.receive
    log["harbor"]?.try(&.last_good).should eq("mesh")
    done.receive
    Garnet::Content::ImportLog.new(directory)["harbor"]?.try(&.last_good).should eq("mesh")
  ensure
    FileUtils.rm_rf(directory) if directory
  end
end
