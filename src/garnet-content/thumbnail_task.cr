module Garnet::Content
  # Makes one asset's thumbnail without touching its `AssetDatabase`, so a
  # background job can run it (see `AssetDatabase#thumbnail_task`). The
  # bytes are cached in the artifact cache under `#key`, which changes with
  # the source, its settings and the importer's version; `#run` reuses
  # them. Whoever decodes the bytes can cache the result by `#key` too.
  struct ThumbnailTask
    # The asset's GUID, and the cache key of this thumbnail.
    getter guid : String, key : String

    def initialize(@guid : String, @key : String, @path : String, @settings : JSON::Any,
                   @importer : Importer, @cache : ArtifactCache)
    end

    # Whether the thumbnail is already cached.
    def cached? : Bool
      @cache.includes?(@key)
    end

    # The thumbnail bytes, made by the importer on a cache miss, or nil
    # when the importer makes none.
    def run : Bytes?
      unless cached?
        bytes = @importer.thumbnail(FileSource.new(@path), @settings) || return
        @cache.fetch(@key, &.write(bytes))
      end
      File.open(@cache.path(@key), "rb", &.getb_to_end)
    end
  end

  # Imports one asset without touching its `AssetDatabase`, so a background
  # job can run it (see `AssetDatabase#import_task`). The outcome goes to
  # the database's `ImportLog`.
  struct ImportTask
    # The asset's GUID, and the artifact cache key the import writes.
    getter guid : String, key : String

    def initialize(@guid : String, @key : String, @path : String, @revision : String, @settings : JSON::Any,
                   @importer : Importer, @cache : ArtifactCache, @log : ImportLog)
    end

    # Imports again, replacing the cached artifact only once the import
    # succeeds. Raises the import's error, or `ChangedSource` when the source
    # changed since the database last scanned it.
    def run : FileSource
      import { @cache.replace(@key) { |io| @importer.import(source, @settings, io) } }
    end

    # The cached artifact, importing it on a cache miss.
    def fetch : FileSource
      import { @cache.fetch(@key) { |io| @importer.import(source, @settings, io) } }
    end

    private def source : FileSource
      found = FileSource.new(@path)
      raise ChangedSource.new("Content changed since the last scan: #{@path}") unless found.revision == @revision
      found
    end

    private def import(& : -> FileSource) : FileSource
      artifact = begin
        yield
      rescue error : ChangedSource
        raise error
      rescue error
        @log.failed(@guid, @key, error.message || error.class.name)
        raise error
      end
      @log.succeeded(@guid, @key)
      artifact
    end
  end
end
