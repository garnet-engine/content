require "file_utils"
require "../src/garnet-content"

unless ARGV.size == 3
  STDERR.puts "Usage: stage_assets ASSET_DIRECTORY SOURCE_MANIFEST RESOURCES_DIRECTORY"
  exit 2
end

root, input, resources = ARGV
destination = File.join(resources, "assets")
manifest = File.open(input) { |io| Garnet::Content::Manifest.from_json(io) }.with_digests(root)
sources = manifest.resolve(root, manifest.assets.map(&.id))
Dir.mkdir(destination)
manifest.assets.each do |asset|
  path = File.join(destination, asset.path)
  FileUtils.mkdir_p(File.dirname(path))
  sources[asset.id].open do |source|
    File.open(path, "wb") { |output| IO.copy(source, output) }
  end
end
File.open(File.join(resources, "manifest.json"), "w") { |io| manifest.to_json(io) }
