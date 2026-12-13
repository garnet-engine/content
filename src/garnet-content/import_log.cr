require "json"

module Garnet::Content
  # The outcome of an asset's latest import (see `AssetDatabase#import_status`).
  struct ImportStatus
    include JSON::Serializable

    enum State
      Imported
      Failed
    end

    getter state : State
    # The artifact cache key of the import this status records.
    getter key : String
    # Why the import failed.
    getter message : String?
    # The cache key of the newest successful import, which
    # `AssetDatabase#artifact(fallback: true)` uses while a newer import fails.
    getter last_good : String?
    getter time : Time

    def initialize(@state : State, @key : String, @message : String?, @last_good : String?, @time : Time = Time.utc)
    end

    def failed? : Bool
      @state.failed?
    end
  end

  # Import outcomes by asset GUID, kept in `import-log.json` in the
  # artifact cache directory so they outlive the `AssetDatabase` that
  # recorded them: an editor that reopens its database still knows which
  # imports failed and which artifact last imported cleanly. Safe to use
  # from several threads.
  class ImportLog
    FILE = "import-log.json"

    getter path : String
    @statuses = {} of String => ImportStatus
    # File operations in save may suspend and resume on a different
    # worker. Keep the critical section owned by the writing fiber.
    @lock = Mutex.new

    def initialize(directory : String)
      @path = File.join(directory, FILE)
      load
    end

    # The status of the asset with *guid*, if it was ever imported.
    def []?(guid : String) : ImportStatus?
      @lock.synchronize { @statuses[guid]? }
    end

    # Records a successful import of *guid* into artifact *key*.
    def succeeded(guid : String, key : String) : ImportStatus
      update(guid) { ImportStatus.new(:imported, key, nil, key) }
    end

    # Records a failed import of *guid* into artifact *key*, keeping the
    # last good key.
    def failed(guid : String, key : String, message : String) : ImportStatus
      update(guid) { |previous| ImportStatus.new(:failed, key, message, previous.try(&.last_good)) }
    end

    # Forgets *guid*, as when its asset was deleted.
    def forget(guid : String) : Nil
      @lock.synchronize do
        save if @statuses.delete(guid)
      end
    end

    private def update(guid : String, & : ImportStatus? -> ImportStatus) : ImportStatus
      @lock.synchronize do
        previous = @statuses[guid]?
        status = yield previous
        unless previous && previous.state == status.state && previous.key == status.key && previous.message == status.message
          @statuses[guid] = status
          save
        end
        @statuses[guid]
      end
    end

    private def load : Nil
      return unless File.file?(@path)
      @statuses = Hash(String, ImportStatus).from_json(File.read(@path))
    rescue JSON::ParseException | JSON::SerializableError
      # A damaged log only loses history; imports rebuild it.
      @statuses = {} of String => ImportStatus
    end

    private def save : Nil
      Dir.mkdir_p(File.dirname(@path))
      temp = File.tempfile(".import-log-", dir: File.dirname(@path))
      begin
        temp << @statuses.to_json
        temp.close
        File.rename(temp.path, @path)
      ensure
        temp.close unless temp.closed?
        File.delete?(temp.path)
      end
    end
  end
end
