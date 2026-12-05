require "spec"
require "file_utils"
require "random/secure"
require "../src/garnet-content"

private class NativeWatchImporter < Garnet::Content::Importer
  def kind : String
    "note"
  end

  def extensions : Array(String)
    [".note"]
  end

  def import(source : Garnet::Content::Source, settings : JSON::Any, output : IO) : Nil
    source.open { |io| IO.copy(io, output) }
  end
end

private def with_watch_dir(&)
  dir = File.join(Dir.tempdir, "garnet-watch-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def wait_until(timeout = 3.seconds, & : -> Bool) : Bool
  deadline = Time.instant + timeout
  until yield
    return false if Time.instant > deadline
    sleep 10.milliseconds
  end
  true
end

describe Garnet::Content::NativeWatch do
  it "uses an OS-native backend on desktop platforms and detects file mutations" do
    with_watch_dir do |dir|
      watch = Garnet::Content::NativeWatch.open(dir)
      {% if (flag?(:darwin) && !flag?(:ios)) || (flag?(:linux) && !flag?(:android)) || flag?(:win32) %}
        watch.should_not be_nil
        active = watch.not_nil!
        begin
          active.active?.should be_true
          {% if flag?(:darwin) && !flag?(:ios) %}
            active.backend.should eq("fsevents")
          {% elsif flag?(:linux) && !flag?(:android) %}
            active.backend.should eq("inotify")
          {% elsif flag?(:win32) %}
            active.backend.should eq("win32")
          {% end %}

          # Give FSEvents a brief moment to settle initial creation of the temp dir, then drain
          sleep 20.milliseconds
          active.changed?

          # Create a file inside the watched tree
          file = File.join(dir, "hello.note")
          File.write(file, "v1")
          wait_until { active.changed? }.should be_true

          # Create a nested subdirectory and file inside it
          sub = File.join(dir, "nested")
          Dir.mkdir(sub)
          deep_file = File.join(sub, "deep.note")
          File.write(deep_file, "deep")
          wait_until { active.changed? }.should be_true

          # Modify the file inside the newly created subdirectory
          sleep 20.milliseconds
          active.changed?
          File.write(deep_file, "deep-updated")
          wait_until { active.changed? }.should be_true

          # Modify an existing file
          File.write(file, "v2-updated")
          wait_until { active.changed? }.should be_true

          # Delete a file
          File.delete(file)
          wait_until { active.changed? }.should be_true
        ensure
          active.close
        end
        active.closed?.should be_true
        active.active?.should be_false
      {% end %}
    end
  end
end

describe "Garnet::Content::Watcher native mode" do
  it "skips idle scans when the native watcher reports no events and scans on real edits" do
    with_watch_dir do |dir|
      File.write(File.join(dir, "a.note"), "one")
      database = Garnet::Content::AssetDatabase.new(dir)
      database.register(NativeWatchImporter.new)
      database.scan

      watcher = Garnet::Content::Watcher.new(database, 1.millisecond, native: true)
      begin
        watcher.poll(force: true).should be_empty
        initial_scans = watcher.scan_count

        # Let any initial directory setup events drain
        sleep 30.milliseconds
        watcher.poll(force: true).should be_empty
        baseline = watcher.scan_count

        if watcher.native?
          # Idle polls past interval should NOT trigger full directory scans
          sleep 10.milliseconds
          watcher.poll.should be_empty
          sleep 10.milliseconds
          watcher.poll.should be_empty
          watcher.scan_count.should eq(baseline)
        end

        # Modifying a tracked file wakes the watcher and reports the change
        seen = [] of String
        watcher.on_change { |changes| seen.concat(changes.map(&.path)) }
        File.write(File.join(dir, "a.note"), "two-changed")

        detected = wait_until do
          watcher.poll
          seen.includes?("a.note")
        end
        detected.should be_true
        watcher.scan_count.should be > baseline
        initial_scans.should be >= 1
      ensure
        watcher.close
      end

      watcher.closed?.should be_true
      expect_raises(Garnet::Content::ClosedError) { watcher.poll }
    end
  end

  it "supports explicit polling fallback mode with native: false" do
    with_watch_dir do |dir|
      File.write(File.join(dir, "a.note"), "one")
      database = Garnet::Content::AssetDatabase.new(dir)
      database.register(NativeWatchImporter.new)
      database.scan

      watcher = Garnet::Content::Watcher.new(database, 1.millisecond, native: false)
      begin
        watcher.native?.should be_false
        watcher.backend.should eq("poll")
        watcher.poll(force: true).should be_empty
        before = watcher.scan_count
        sleep 5.milliseconds
        watcher.poll.should be_empty
        watcher.scan_count.should eq(before + 1)
      ensure
        watcher.close
      end
    end
  end
end
