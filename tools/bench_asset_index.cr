# Measures how long opening a large project's asset database takes with and
# without the persistent index (`AssetDatabase#index_path`).
#
# ```sh
# crystal run --release tools/bench_asset_index.cr -- 10000
# ```
#
# It generates *count* small assets in folders of 100 (every tenth one
# names another by path, so dependency resolution has work to do), then
# times:
#
# * the first scan, which writes every sidecar;
# * opening the project without an index, which parses every sidecar,
#   hashes every file and runs the dependency hook;
# * opening it with the index;
# * a rescan in the same process with nothing changed;
# * opening it with the index after 100 files changed.
require "file_utils"
require "random/secure"
require "../src/garnet-content"

# Text notes; lines starting with "@" name other assets.
class BenchImporter < Garnet::Content::Importer
  def kind : String
    "bench_note"
  end

  def extensions : Array(String)
    [".note"]
  end

  def settings_fields : Array(Garnet::Content::SettingField)
    [Garnet::Content::SettingField.new("mode", :choice, JSON::Any.new("plain"), options: ["plain", "loud"])]
  end

  def dependencies(source : Garnet::Content::Source, settings : JSON::Any) : Array(String)
    source.open(&.gets_to_end).lines.select(&.starts_with?('@')).map(&.lchop('@').strip)
  end
end

count = (ARGV[0]? || "10000").to_i
root = File.join(Dir.tempdir, "garnet-index-bench-#{Random::Secure.hex(4)}")

def open_database(root : String, *, index : Bool) : Garnet::Content::AssetDatabase
  database = Garnet::Content::AssetDatabase.new(root, cache: File.join(root, ".garnet", "artifacts"), persist_index: index)
  database.register(BenchImporter.new)
  database
end

def measure(label : String, &) : Nil
  started = Time.instant
  yield
  elapsed = Time.instant - started
  puts "#{label.ljust(44)} #{elapsed.total_milliseconds.round(1).to_s.rjust(9)} ms"
end

begin
  count.times do |number|
    folder = File.join(root, "f#{number // 100}")
    Dir.mkdir_p(folder) if number % 100 == 0
    text = "note #{number}\n#{"x" * 200}\n"
    text += "@f#{(number + 1) // 100}/n#{number + 1}.note\n" if number % 10 == 0 && number + 1 < count
    File.write(File.join(folder, "n#{number}.note"), text)
  end
  puts "#{count} assets in #{root}"

  measure("first scan (writes sidecars and the index)") { open_database(root, index: true).scan }
  measure("open without an index") { open_database(root, index: false).scan }
  measure("open with the index") { open_database(root, index: true).scan }
  database = open_database(root, index: true)
  database.scan
  measure("rescan in the same process, nothing changed") { database.scan }
  100.times { |number| File.write(File.join(root, "f#{number}", "n#{number * 100 + 1}.note"), "changed #{number}") }
  measure("open with the index, 100 files changed") { open_database(root, index: true).scan }
  index = database.index_path || raise "no index"
  puts "index size: #{(File.size(index) / 1024).round} KiB"
ensure
  FileUtils.rm_r(root) if root && Dir.exists?(root)
end
