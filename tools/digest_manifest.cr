require "../src/garnet-content"

unless ARGV.size == 2
  STDERR.puts "Usage: digest_manifest PACKAGE_DIRECTORY SOURCE_MANIFEST"
  exit 2
end

manifest = File.open(ARGV[1]) { |input| Garnet::Content::Manifest.from_json(input) }
manifest.with_digests(ARGV[0]).to_json(STDOUT)
STDOUT.puts
