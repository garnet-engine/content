require "json"

module Garnet::Content
  class AssetDatabase
    # The persistent index format `#scan` reads and writes (see `#index_path`).
    #
    # It records every tracked asset as the last scan saw it: GUID, path,
    # kind, logical ID, labels, settings, source revision, the references its
    # importer reported and the stamp (modification times and sizes) of the
    # file and its sidecar. The first scan of a new database reads it, so an
    # asset whose stamp still matches is taken from the index instead of
    # parsing its sidecar, hashing its file and running its importer's
    # dependency hook. Each kind's importer version is recorded too: when an
    # importer changes version, or is registered or removed, that kind's
    # entries are read again. A missing, unreadable or foreign index is
    # ignored, and the scan rewrites it.
    INDEX_FORMAT = 1

    @index_read = false

    # Reads the persistent index once, before the first scan, into the
    # entries that scan may reuse.
    private def read_index : Nil
      return if @index_read
      @index_read = true
      path = @index_path || return
      return unless File.file?(path)
      data = JSON.parse(File.read(path))
      return unless data["format"]?.try(&.as_i?) == INDEX_FORMAT
      recorded = data["importers"]?.try(&.as_h?) || return
      indexed = {} of String => Entry
      data["entries"]?.try(&.as_a?).try &.each do |row|
        entry = index_entry(row) || next
        next unless recorded[entry.kind]?.try(&.as_s?) == importer_signature(entry.kind)
        indexed[entry.path] = entry
      end
      @indexed = indexed
    rescue JSON::ParseException | IO::Error | TypeCastError | IndexError | KeyError
      @indexed = nil
    end

    # Writes the persistent index when the scan changed anything it holds.
    # Best effort: a read-only project still scans, without an index.
    private def write_index : Nil
      return unless @index_dirty
      path = @index_path || return
      @index_dirty = false
      Dir.mkdir_p(File.dirname(path))
      kinds = @entries.each_value.map(&.kind).to_set
      temp = File.tempfile(".asset-index-", dir: File.dirname(path))
      begin
        JSON.build(temp) do |json|
          json.object do
            json.field("format", INDEX_FORMAT)
            json.field("importers") do
              json.object { kinds.each { |kind| json.field(kind, importer_signature(kind)) } }
            end
            json.field("entries") do
              json.array { @entries.each_value { |entry| index_row(entry, json) } }
            end
          end
        end
        temp.close
        File.rename(temp.path, path)
      ensure
        temp.close unless temp.closed?
        File.delete?(temp.path)
      end
    rescue IO::Error | File::Error
      @index_dirty = true
    end

    # What the index records about *kind*'s importer.
    private def importer_signature(kind : String) : String
      @importers[kind]?.try { |importer| "v#{importer.version}" } || "-"
    end

    private def index_row(entry : Entry, json : JSON::Builder) : Nil
      json.array do
        json.string(entry.guid)
        json.string(entry.path)
        json.string(entry.kind)
        entry.id ? json.string(entry.id) : json.null
        json.string(entry.revision)
        entry.settings.to_json(json)
        json.array { entry.raw_dependencies.each { |reference| json.string(reference) } }
        json.array { entry.stamp.each { |part| json.number(part) } }
        json.array { entry.labels.each { |label| json.string(label) } }
      end
    end

    private def index_entry(row : JSON::Any) : Entry?
      fields = row.as_a? || return
      return unless fields.size == 9
      stamp = fields[7].as_a.map(&.as_i64)
      return unless stamp.size == 6
      Entry.new(fields[0].as_s, fields[1].as_s, fields[2].as_s, fields[3].as_s?, fields[4].as_s, fields[5],
        fields[6].as_a.map(&.as_s), {stamp[0], stamp[1].to_i32, stamp[2], stamp[3], stamp[4].to_i32, stamp[5]},
        fields[8].as_a.map(&.as_s))
    end
  end
end
