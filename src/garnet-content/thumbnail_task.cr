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
end
