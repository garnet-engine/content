require "file_utils"
require "./lz4"

module Garnet::Content
  # Single-file binary asset archive (`.pak`) with seekable entry slices and
  # optional per-entry LZ4 block compression.
  #
  # Format (version 1, little-endian):
  # - 32-byte header: `"GPAK"` magic, version (`UInt32`), flags (`UInt32`),
  #   entry count (`UInt32`), index offset (`UInt64`), index size (`UInt64`).
  # - 16-byte aligned entry payloads.
  # - Lexicographically sorted index table storing virtual path, compression,
  #   payload offset, stored size, original size, and 32-byte raw SHA-256 digest.
  #
  # Uncompressed entries open as seekable slice readers without copying the
  # full entry into RAM; on macOS and Linux, `Pak.open(..., mmap: true)` maps
  # the archive read-only so slice reads avoid file seeks.
  class Pak
    MAGIC       = "GPAK".to_slice
    VERSION     =  1_u32
    HEADER_SIZE = 32_u64
    ALIGNMENT   = 16_u64

    # Extensions whose formats are already entropy-coded; LZ4 is skipped by
    # default unless `force_compression: true` is passed to `Writer#add`.
    INCOMPRESSIBLE_EXTENSIONS = Set{
      ".png", ".jpg", ".jpeg", ".webp", ".ktx2", ".avif", ".gif",
      ".ogg", ".opus", ".mp3", ".flac", ".aac", ".m4a",
      ".mp4", ".webm", ".mkv",
      ".zip", ".gz", ".bz2", ".xz", ".zst", ".br", ".lz4", ".woff2",
    }

    # Compression algorithm recorded per entry in the archive index.
    enum Compression : UInt8
      None = 0
      LZ4  = 1
    end

    # Metadata for one archived file in a `Pak`.
    record Entry,
      path : String,
      offset : UInt64,
      stored_size : UInt64,
      original_size : UInt64,
      compression : Compression,
      sha256 : String do
      # Reports whether this entry is stored compressed.
      def compressed? : Bool
        !compression.none?
      end
    end

    # Normalizes and validates a virtual archive path.
    # Rejects absolute paths, drive prefixes, backslashes, NUL bytes, and `.` / `..` segments.
    def self.normalize_path(path : String) : String
      if path.empty? || path.includes?('\\') || path.includes?(':') || path.includes?('\0')
        raise ArgumentError.new("Invalid archive path: #{path}")
      end
      parts = path.split('/')
      if parts.any? { |part| part.empty? || part == "." || part == ".." }
        raise ArgumentError.new("Archive path must be normalized and relative: #{path}")
      end
      path
    end

    # Packs every file under *directory* into a new `.pak` archive at *output*.
    #
    # When *manifest* is provided, it is serialized as `"manifest.json"` at the
    # root of the archive (unless a file with that path was already packed).
    def self.pack(directory : Path | String, output : Path | String, *,
                  compression : Compression = Compression::LZ4,
                  manifest : Manifest? = nil,
                  exclude_dotfiles : Bool = true,
                  exclude_sidecars : Bool = true) : Array(Entry)
      Writer.open(output, compression: compression) do |writer|
        writer.add_directory(directory, exclude_dotfiles: exclude_dotfiles, exclude_sidecars: exclude_sidecars)
        if manifest && !writer.includes?("manifest.json")
          writer.add_manifest(manifest)
        end
      end
    end

    # Opens a `.pak` archive from *path*.
    #
    # On POSIX platforms (macOS and Linux), `mmap: true` maps the archive
    # read-only for lock-free/seek-free slice reads.
    def self.open(path : Path | String, *, mmap : Bool = true, verify_on_open : Bool = false) : self
      file = File.open(path.to_s, "rb")
      begin
        size = file.info.size.to_u64
        mapped = Bytes.empty
        is_mapped = false
        {% if (flag?(:darwin) || flag?(:linux)) && !flag?(:wasm32) %}
          if mmap && size > 0
            ptr = LibC.mmap(Pointer(Void).null, LibC::SizeT.new(size), LibC::PROT_READ, LibC::MAP_PRIVATE, file.fd, LibC::OffT.new(0))
            if ptr != LibC::MAP_FAILED
              mapped = Bytes.new(ptr.as(UInt8*), size.to_i32)
              is_mapped = true
            end
          end
        {% end %}
        if is_mapped
          # Once mapped, the file descriptor is no longer needed for reads.
          file.close
          new(mapped, nil, size, mapped: true, verify_on_open: verify_on_open, path: File.expand_path(path.to_s))
        else
          new(Bytes.empty, file, size, mapped: false, verify_on_open: verify_on_open, path: File.expand_path(path.to_s))
        end
      rescue error
        file.close unless file.closed?
        raise error
      end
    end

    # Opens a `.pak` archive, yields it, and ensures it is closed.
    def self.open(path : Path | String, *, mmap : Bool = true, verify_on_open : Bool = false, &)
      pak = open(path, mmap: mmap, verify_on_open: verify_on_open)
      begin
        yield pak
      ensure
        pak.close
      end
    end

    # Opens a `.pak` archive directly from an in-memory byte buffer.
    def self.from_bytes(bytes : Bytes, *, verify_on_open : Bool = false) : self
      copy = MemorySource.retained_copy(bytes)
      new(copy, nil, copy.size.to_u64, mapped: false, verify_on_open: verify_on_open, path: nil)
    end

    @lock = Thread::Mutex.new
    @bytes : Bytes
    @file : File?
    @file_size : UInt64
    @mapped : Bool
    @verify_on_open : Bool
    @closed = false
    @entries : Array(Entry)
    @by_path : Hash(String, Entry)
    getter path : String?

    private def initialize(@bytes : Bytes, @file : File?, @file_size : UInt64, *,
                           @mapped : Bool, @verify_on_open : Bool, @path : String?)
      @entries = [] of Entry
      @by_path = {} of String => Entry
      begin
        parse_header_and_index
      rescue error
        release_storage
        raise error
      end
    end

    def finalize
      release_storage
    end

    # Reports whether the archive is backed by a read-only memory mapping.
    def mapped? : Bool
      @mapped && !@closed
    end

    # Reports whether `#close` has been called.
    def closed? : Bool
      @lock.synchronize { @closed }
    end

    # Releases the backing file handle or memory mapping. Repeated calls are no-ops.
    def close : Nil
      @lock.synchronize do
        return if @closed
        @closed = true
        release_storage
      end
    end

    # Returns all entries in sorted virtual-path order.
    def entries : Array(Entry)
      @entries.dup
    end

    # Returns the number of entries in the archive.
    def size : Int32
      @entries.size
    end

    # Returns the entry at *path*, or `nil` if absent.
    def entry?(path : String) : Entry?
      @by_path[path]?
    end

    # Returns the entry at *path*, raising `KeyError` if absent.
    def entry(path : String) : Entry
      @by_path.fetch(path) { raise KeyError.new("Missing archive entry: #{path}") }
    end

    # Reports whether the archive contains an entry at *path*.
    def includes?(path : String) : Bool
      @by_path.has_key?(path)
    end

    # Lists virtual paths starting with *prefix* (or all paths when empty).
    def list(prefix : String = "") : Array(String)
      return @entries.map(&.path) if prefix.empty?
      normalized = prefix.ends_with?('/') ? prefix : "#{prefix}/"
      @entries.compact_map do |entry|
        entry.path if entry.path == prefix || entry.path.starts_with?(normalized)
      end
    end

    # Returns a `PakSource` for *path*, raising `File::NotFoundError` if absent.
    def source(path : String, *, verify : Bool = @verify_on_open) : PakSource
      source?(path, verify: verify) || raise File::NotFoundError.new("Missing archive entry: #{path}", file: path)
    end

    # Returns a `PakSource` for *path*, or `nil` if absent.
    def source?(path : String, *, verify : Bool = @verify_on_open) : PakSource?
      raise ClosedError.new("Archive is closed") if closed?
      found = @by_path[path]? || return nil
      PakSource.new(self, found, verify: verify)
    end

    # Opens *path* and yields a seekable read-only `IO`, closing it on exit.
    def open(path : String, *, verify : Bool = @verify_on_open, &)
      source(path, verify: verify).open { |io| yield io }
    end

    # Reads the full uncompressed bytes of *path*.
    def read_bytes(path : String, *, verify : Bool = @verify_on_open) : Bytes
      entry = @by_path[path]? || raise File::NotFoundError.new("Missing archive entry: #{path}", file: path)
      read_entry_bytes(entry, verify: verify)
    end

    # Reads and parses an embedded `Manifest` (default `"manifest.json"`), or returns `nil`.
    def manifest?(path : String = "manifest.json") : Manifest?
      found = source?(path) || return nil
      found.open { |io| Manifest.from_json(io) }
    end

    # Verifies the SHA-256 digest of every entry in the archive.
    # Raises `ChangedSource` if any entry is corrupted or fails decompression.
    def verify! : Nil
      raise ClosedError.new("Archive is closed") if closed?
      @entries.each do |entry|
        verify_entry!(entry)
      end
    end

    # Extracts every entry in the archive into *destination*.
    def unpack(destination : Path | String, *, verify : Bool = true) : Array(Entry)
      raise ClosedError.new("Archive is closed") if closed?
      root = File.expand_path(destination.to_s)
      Dir.mkdir_p(root)
      @entries.each do |entry|
        target = File.join(root, entry.path)
        FileUtils.mkdir_p(File.dirname(target))
        source = PakSource.new(self, entry, verify: verify)
        source.open do |io|
          File.open(target, "wb") { |out_io| IO.copy(io, out_io) }
        end
      end
      @entries.dup
    end

    # :nodoc:
    protected def read_at(offset : UInt64, dest : Bytes) : Int32
      return 0 if dest.empty?
      @lock.synchronize do
        raise ClosedError.new("Archive is closed") if @closed
        if offset >= @file_size
          return 0
        end
        available = (@file_size - offset).to_i64
        count = {dest.size.to_i64, available}.min.to_i32
        if file = @file
          file.seek(offset.to_i64)
          read_total = 0
          while read_total < count
            n = file.read(dest[read_total, count - read_total])
            break if n == 0
            read_total += n
          end
          read_total
        else
          dest[0, count].copy_from(@bytes[offset.to_i32, count])
          count
        end
      end
    end

    # :nodoc:
    protected def open_entry(entry : Entry, *, verify : Bool) : IO
      raise ClosedError.new("Archive is closed") if closed?
      if entry.compression.none? && !verify
        EntryReader.new(self, entry.offset, entry.stored_size)
      elsif entry.compression.none?
        verify_entry!(entry)
        EntryReader.new(self, entry.offset, entry.stored_size)
      else
        bytes = read_entry_bytes(entry, verify: verify)
        MemorySource.new(bytes).open
      end
    end

    private def read_entry_bytes(entry : Entry, *, verify : Bool) : Bytes
      raise ClosedError.new("Archive is closed") if closed?
      if entry.stored_size > Int32::MAX.to_u64 || entry.original_size > Int32::MAX.to_u64
        raise Error.new("Archive entry too large to read into memory: #{entry.path}")
      end
      raw = Bytes.new(entry.stored_size.to_i32)
      read_exact(entry.offset, raw)
      data = case entry.compression
             in .none?
               raw
             in .lz4?
               LZ4.decompress(raw, entry.original_size.to_i32)
             end
      if verify
        actual = Content.sha256(IO::Memory.new(data))
        unless actual == entry.sha256
          raise ChangedSource.new("Archive entry digest mismatch: #{entry.path}")
        end
      end
      data
    end

    private def verify_entry!(entry : Entry) : Nil
      if entry.compression.none?
        reader = EntryReader.new(self, entry.offset, entry.stored_size)
        begin
          actual = Content.sha256(reader)
          unless actual == entry.sha256
            raise ChangedSource.new("Archive entry digest mismatch: #{entry.path}")
          end
        ensure
          reader.close
        end
      else
        read_entry_bytes(entry, verify: true)
      end
    end

    private def read_exact(offset : UInt64, dest : Bytes) : Nil
      got = read_at(offset, dest)
      raise Error.new("Unexpected end of archive at offset #{offset}") unless got == dest.size
    end

    private def parse_header_and_index : Nil
      raise Error.new("Truncated .pak header") if @file_size < HEADER_SIZE
      header = Bytes.new(HEADER_SIZE.to_i32)
      read_exact(0_u64, header)
      raise Error.new("Invalid .pak magic") unless header[0, 4] == MAGIC

      io = IO::Memory.new(header)
      io.seek(4)
      version = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      raise Error.new("Unsupported .pak version: #{version}") unless version == VERSION
      flags = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      raise Error.new("Unsupported .pak flags: #{flags}") unless flags == 0_u32
      entry_count = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      index_offset = io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      index_size = io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)

      if index_offset < HEADER_SIZE || index_offset > @file_size || index_size > @file_size - index_offset
        raise Error.new("Invalid .pak index bounds")
      end
      if index_size > Int32::MAX.to_u64
        raise Error.new("Index table exceeds maximum size")
      end

      index_bytes = Bytes.new(index_size.to_i32)
      read_exact(index_offset, index_bytes)
      index_io = IO::Memory.new(index_bytes)

      entry_count.times do
        entry = parse_index_entry(index_io, index_bytes.size, index_offset)
        @entries << entry
        @by_path[entry.path] = entry
      end

      unless index_io.pos == index_bytes.size
        raise Error.new("Trailing bytes in .pak index")
      end
    end

    private def parse_index_entry(index_io : IO::Memory, index_len : Int32, index_offset : UInt64) : Entry
      raise Error.new("Truncated .pak index entry") if index_io.pos + 2 > index_len
      path_len = index_io.read_bytes(UInt16, IO::ByteFormat::LittleEndian).to_i32
      # Fixed fields after path: compression(1) + reserved(1) + offset(8) + stored(8) + orig(8) + sha256(32) = 58
      raise Error.new("Truncated .pak index entry") if index_io.pos + path_len + 58 > index_len
      path_slice = Bytes.new(path_len)
      index_io.read_fully(path_slice)
      path = Pak.normalize_path(String.new(path_slice))
      comp_byte = index_io.read_byte || raise Error.new("Truncated .pak index entry")
      compression = Compression.from_value?(comp_byte) || raise Error.new("Unsupported compression #{comp_byte} for #{path}")
      reserved = index_io.read_byte || raise Error.new("Truncated .pak index entry")
      raise Error.new("Unsupported entry flags for #{path}") unless reserved == 0_u8
      offset = index_io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      stored_size = index_io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      original_size = index_io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      digest_bytes = Bytes.new(32)
      index_io.read_fully(digest_bytes)

      validate_entry_bounds(path, compression, offset, stored_size, original_size, index_offset)
      Entry.new(path, offset, stored_size, original_size, compression, digest_bytes.hexstring)
    end

    private def validate_entry_bounds(path : String, compression : Compression, offset : UInt64,
                                      stored_size : UInt64, original_size : UInt64, index_offset : UInt64) : Nil
      if offset < HEADER_SIZE || offset > index_offset || stored_size > index_offset - offset
        raise Error.new("Archive entry payload out of bounds: #{path}")
      end
      if compression.none? && stored_size != original_size
        raise Error.new("Uncompressed archive entry size mismatch: #{path}")
      end
      raise Error.new("Duplicate archive entry: #{path}") if @by_path.has_key?(path)
    end

    private def release_storage : Nil
      if file = @file
        file.close unless file.closed?
        @file = nil
      end
      {% if (flag?(:darwin) || flag?(:linux)) && !flag?(:wasm32) %}
        if @mapped && @bytes.size > 0
          LibC.munmap(@bytes.to_unsafe.as(Void*), LibC::SizeT.new(@bytes.size))
          @bytes = Bytes.empty
          @mapped = false
        end
      {% end %}
    end

    # Seekable, read-only `IO` over one uncompressed slice inside a `Pak`.
    private class EntryReader < IO
      @position = 0_u64
      @closed = false

      def initialize(@pak : Pak, @base : UInt64, @length : UInt64)
      end

      def read(slice : Bytes) : Int32
        check
        remaining = @length - @position
        return 0 if remaining == 0 || slice.empty?
        count = {slice.size.to_u64, remaining}.min.to_i32
        got = @pak.read_at(@base + @position, slice[0, count])
        @position += got.to_u64
        got
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("Archive reader is read-only")
      end

      def pos : Int64
        check
        @position.to_i64
      end

      def seek(offset, whence : IO::Seek = IO::Seek::Set)
        check
        base = case whence
               when .set?     then 0_i64
               when .current? then @position.to_i64
               when .end?     then @length.to_i64
               else                raise IO::Error.new("Invalid seek origin")
               end
        target = base + offset.to_i64
        raise IO::Error.new("Seek outside archive entry") unless 0 <= target && target.to_u64 <= @length
        @position = target.to_u64
        self
      end

      def rewind
        seek(0)
      end

      def close
        @closed = true
      end

      def closed? : Bool
        @closed
      end

      private def check : Nil
        raise IO::Error.new("Archive reader is closed") if @closed
        raise ClosedError.new("Archive is closed") if @pak.closed?
      end
    end

    # Writes a `.pak` archive sequentially to a seekable `IO` (such as a `File` or `IO::Memory`).
    class Writer
      @entries = [] of Entry
      @paths = Set(String).new
      @finished = false
      @offset = HEADER_SIZE

      # Opens *path* for writing, yields a `Writer`, finishes the archive, and
      # returns the written entries. On failure the partial file is removed.
      def self.open(path : Path | String, *, compression : Compression = Compression::LZ4, &) : Array(Entry)
        target = File.expand_path(path.to_s)
        FileUtils.mkdir_p(File.dirname(target))
        temp = "#{target}.tmp-#{Process.pid}"
        entries = [] of Entry
        File.open(temp, "wb") do |file|
          writer = new(file, compression: compression)
          yield writer
          entries = writer.finish
        end
        File.rename(temp, target)
        entries
      rescue error
        File.delete?(temp) if temp
        raise error
      end

      def initialize(@io : IO, *, @compression : Compression = Compression::LZ4)
        # Reserve space for the 32-byte header (rewritten on #finish).
        @io.write(Bytes.new(HEADER_SIZE.to_i32, 0_u8))
      end

      # Reports whether an entry with virtual *path* has already been added.
      def includes?(path : String) : Bool
        @paths.includes?(path)
      end

      # Adds *bytes* under virtual *path*.
      def add(path : String, bytes : Bytes, *, compression : Compression? = nil, force_compression : Bool = false) : Entry
        raise Error.new("Archive writer is already finished") if @finished
        normalized = Pak.normalize_path(path)
        raise ArgumentError.new("Archive path exceeds 65535 bytes: #{normalized}") if normalized.bytesize > UInt16::MAX
        raise ArgumentError.new("Duplicate archive path: #{normalized}") if @paths.includes?(normalized)

        digest_hex = Content.sha256(IO::Memory.new(bytes))
        requested = compression || @compression
        chosen = Compression::None
        payload = bytes

        if requested.lz4? && bytes.size > 0
          ext = File.extname(normalized).downcase
          if force_compression || !INCOMPRESSIBLE_EXTENSIONS.includes?(ext)
            compressed = LZ4.compress(bytes)
            if compressed.size < bytes.size
              chosen = Compression::LZ4
              payload = compressed
            end
          end
        end

        pad_to_alignment
        entry_offset = @offset
        @io.write(payload) unless payload.empty?
        @offset += payload.size.to_u64

        entry = Entry.new(
          path: normalized,
          offset: entry_offset,
          stored_size: payload.size.to_u64,
          original_size: bytes.size.to_u64,
          compression: chosen,
          sha256: digest_hex
        )
        @entries << entry
        @paths << normalized
        entry
      end

      # Adds the contents of *file_path* under virtual *path*.
      def add_file(path : String, file_path : Path | String, *, compression : Compression? = nil, force_compression : Bool = false) : Entry
        bytes = File.open(file_path.to_s, "rb", &.getb_to_end)
        add(path, bytes, compression: compression, force_compression: force_compression)
      end

      # Adds the contents of *source* under virtual *path*.
      def add_source(path : String, source : Source, *, compression : Compression? = nil, force_compression : Bool = false) : Entry
        bytes = source.open(&.getb_to_end)
        add(path, bytes, compression: compression, force_compression: force_compression)
      end

      # Serializes *manifest* as JSON under *path* (default `"manifest.json"`).
      def add_manifest(manifest : Manifest, path : String = "manifest.json") : Entry
        add(path, manifest.to_json.to_slice)
      end

      # Recursively adds all files in *directory* in deterministic sorted order.
      def add_directory(directory : Path | String, *, prefix : String = "",
                        exclude_dotfiles : Bool = true, exclude_sidecars : Bool = true,
                        compression : Compression? = nil) : Array(Entry)
        root = File.realpath(directory.to_s)
        raise ArgumentError.new("Not a directory: #{directory}") unless Dir.exists?(root)
        added = [] of Entry
        walk(root, "", prefix, exclude_dotfiles, exclude_sidecars, compression, added)
        added
      end

      # Writes the sorted index table and updates the header. Returns the entries.
      def finish : Array(Entry)
        return @entries.dup if @finished
        @finished = true

        sorted = @entries.sort_by(&.path)
        @entries = sorted

        index_offset = @offset
        index_io = IO::Memory.new
        sorted.each do |entry|
          path_bytes = entry.path.to_slice
          index_io.write_bytes(path_bytes.size.to_u16, IO::ByteFormat::LittleEndian)
          index_io.write(path_bytes)
          index_io.write_byte(entry.compression.value)
          index_io.write_byte(0_u8)
          index_io.write_bytes(entry.offset, IO::ByteFormat::LittleEndian)
          index_io.write_bytes(entry.stored_size, IO::ByteFormat::LittleEndian)
          index_io.write_bytes(entry.original_size, IO::ByteFormat::LittleEndian)
          index_io.write(entry.sha256.hexbytes)
        end
        index_bytes = index_io.to_slice
        @io.write(index_bytes)
        @offset += index_bytes.size.to_u64

        @io.seek(0)
        @io.write(MAGIC)
        @io.write_bytes(VERSION, IO::ByteFormat::LittleEndian)
        @io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
        @io.write_bytes(sorted.size.to_u32, IO::ByteFormat::LittleEndian)
        @io.write_bytes(index_offset, IO::ByteFormat::LittleEndian)
        @io.write_bytes(index_bytes.size.to_u64, IO::ByteFormat::LittleEndian)
        @io.flush
        sorted.dup
      end

      private def pad_to_alignment : Nil
        rem = @offset % ALIGNMENT
        return if rem == 0
        pad = (ALIGNMENT - rem).to_i32
        @io.write(Bytes.new(pad, 0_u8))
        @offset += pad.to_u64
      end

      private def walk(root : String, relative : String, prefix : String,
                       exclude_dotfiles : Bool, exclude_sidecars : Bool,
                       compression : Compression?, added : Array(Entry)) : Nil
        dir = relative.empty? ? root : File.join(root, relative)
        Dir.children(dir).sort.each do |name|
          next if exclude_dotfiles && name.starts_with?('.')
          child_rel = relative.empty? ? name : "#{relative}/#{name}"
          child_full = File.join(root, child_rel)
          info = File.info?(child_full, follow_symlinks: true)
          next unless info
          if info.directory?
            walk(root, child_rel, prefix, exclude_dotfiles, exclude_sidecars, compression, added)
          elsif info.file?
            next if exclude_sidecars && name.ends_with?(AssetDatabase::SIDECAR)
            virtual_path = prefix.empty? ? child_rel : "#{prefix}/#{child_rel}"
            added << add_file(virtual_path, child_full, compression: compression)
          end
        end
      end
    end
  end

  # Content `Source` backed by one entry inside a `Pak` archive.
  #
  # Exposes the entry's recorded SHA-256 `#revision` without re-hashing on open.
  # Uncompressed entries open as seekable slice readers; LZ4 entries decompress
  # on `#open`.
  class PakSource < Source
    getter entry : Pak::Entry
    getter? verify : Bool

    def initialize(@pak : Pak, @entry : Pak::Entry, *, @verify : Bool = false)
    end

    # Virtual path of this entry inside the archive.
    def path : String
      @entry.path
    end

    # Recorded SHA-256 hex digest of the uncompressed entry.
    def revision : String
      @entry.sha256
    end

    def open : IO
      @pak.open_entry(@entry, verify: @verify)
    end
  end
end
