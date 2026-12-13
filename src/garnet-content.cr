{% if flag?(:ios) %}
  lib LibGarnetCommonCrypto
    struct SHA256Context
      count : UInt32[2]
      hash : UInt32[8]
      buffer : UInt32[16]
    end

    fun sha256_init = CC_SHA256_Init(context : SHA256Context*) : LibC::Int
    fun sha256_update = CC_SHA256_Update(context : SHA256Context*, bytes : UInt8*, size : UInt32) : LibC::Int
    fun sha256_final = CC_SHA256_Final(output : UInt8*, context : SHA256Context*) : LibC::Int
  end
{% elsif flag?(:wasm32) || flag?(:android) %}
  # Stdlib digests need OpenSSL, which the web and Android builds do not link.
  require "./garnet-content/sha256"
{% else %}
  require "digest/sha256"
{% end %}

{% if flag?(:wasm32) %}
  lib LibGC
    fun malloc_atomic_ignore_off_page = GC_malloc_atomic_ignore_off_page(size : SizeT) : Void*
  end
{% end %}

# Base class for every error raised by Garnet shards.
#
# Each shard raises its own `Error` subclass (for example
# `Garnet::Physics::Error`), so `rescue Garnet::Error` catches any engine
# failure. `ArgumentError` stays reserved for invalid arguments. Shards that
# do not depend on one another each reopen this class with this same
# declaration, so whichever loads first defines it.
class Garnet::Error < Exception
end

module Garnet::Content
  # Base class for errors raised by `garnet-content`.
  #
  # Failures of the byte-level `IO` implementations (seeking, writing to a
  # read-only reader) still raise `IO::Error`.
  class Error < Garnet::Error
  end

  # Raised when a loader, resident set or lease is used after `#close`.
  class ClosedError < Error
  end

  # Reports that a source no longer matches its recorded revision.
  class ChangedSource < Error
  end

  # Returns the lowercase hexadecimal SHA-256 digest of the rest of *io*.
  def self.sha256(io : IO) : String
    {% if flag?(:ios) %}
      digest = uninitialized LibGarnetCommonCrypto::SHA256Context
      raise IO::Error.new("Could not initialize SHA-256") unless LibGarnetCommonCrypto.sha256_init(pointerof(digest)) == 1
    {% elsif flag?(:wasm32) || flag?(:android) %}
      digest = SHA256.new
    {% else %}
      digest = Digest::SHA256.new
    {% end %}
    buffer = Bytes.new(64 * 1024)
    while (count = io.read(buffer)) > 0
      {% if flag?(:ios) %}
        unless LibGarnetCommonCrypto.sha256_update(pointerof(digest), buffer.to_unsafe, count.to_u32) == 1
          raise IO::Error.new("Could not update SHA-256")
        end
      {% else %}
        digest.update(buffer[0, count])
      {% end %}
    end
    {% if flag?(:ios) %}
      digest_bytes = Bytes.new(32)
      unless LibGarnetCommonCrypto.sha256_final(digest_bytes.to_unsafe, pointerof(digest)) == 1
        raise IO::Error.new("Could not finalize SHA-256")
      end
      digest_bytes.hexstring
    {% else %}
      digest.final.hexstring
    {% end %}
  end

  # Returns the SHA-256 digest of *text*.
  def self.sha256(text : String) : String
    sha256(IO::Memory.new(text))
  end

  # Each open returns a separately owned cursor at offset zero. Implementations
  # must reproduce one revision, or fail; callers close returned readers.
  abstract class Source
    # Opens a new reader at byte zero. The caller owns and closes the reader.
    abstract def open : IO

    # Yields a fresh reader and closes it when the block exits.
    #
    # ```
    # source = Garnet::Content::MemorySource.new("hello".to_slice)
    # source.open { |io| io.gets_to_end } # => "hello"
    # ```
    def open(&)
      # `.as(IO)` keeps the block variable virtual. Without it, Crystal 1.19
      # crashes in codegen ("trying to downcast IO+ <- MemorySource::Reader")
      # when building for wasm32 with the Boehm GC.
      io = open.as(IO)
      begin
        yield io
      ensure
        io.close
      end
    end
  end

  # Copies the supplied bytes and serves independent read-only cursors.
  class MemorySource < Source
    @bytes : Bytes

    def initialize(bytes : Bytes)
      @bytes = MemorySource.retained_copy(bytes)
    end

    # On wasm32 ordinary numbers in scanned objects are plausible heap
    # addresses, and one landing anywhere inside a multi-megabyte image or mesh
    # buffer kept it alive. A source always holds its buffer's base pointer and
    # no slice into it escapes, so the copy only honours pointers into its
    # first block there.
    protected def self.retained_copy(bytes : Bytes) : Bytes
      {% if flag?(:wasm32) %}
        copy = LibGC.malloc_atomic_ignore_off_page(LibC::SizeT.new(bytes.size)).as(UInt8*)
        copy.copy_from(bytes.to_unsafe, bytes.size)
        Bytes.new(copy, bytes.size)
      {% else %}
        bytes.dup
      {% end %}
    end

    def bytesize : Int32
      @bytes.size
    end

    # Copies the full retained payload into *destination* without allocating an
    # intermediate `Reader`. Returns `false` if *destination* size differs.
    def copy_into(destination : Bytes) : Bool
      return false unless destination.size == @bytes.size
      destination.copy_from(@bytes) unless @bytes.empty?
      true
    end

    def open : IO
      Reader.new(@bytes)
    end

    # No backing slice escapes, even by downcasting the returned reader.
    private class Reader < IO
      @position = 0
      @closed = false

      def initialize(@bytes : Bytes)
      end

      def read(slice : Bytes) : Int32
        check
        count = {slice.size, @bytes.size - @position}.min
        slice[0, count].copy_from(@bytes[@position, count])
        @position += count
        count
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("Content reader is read-only")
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
               when .end?     then @bytes.size.to_i64
               else                raise IO::Error.new("Invalid seek origin")
               end
        position = base + offset
        raise IO::Error.new("Seek outside content") unless 0 <= position <= @bytes.size
        @position = position.to_i32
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

      private def check
        raise IO::Error.new("Content reader is closed") if @closed
      end
    end
  end

  # Records a SHA-256 digest and stat stamp of the file at construction.
  #
  # Verification on `#open` is controlled by `Verify`:
  # - `Verify::Stat` (default): checks modification time (nanosecond precision)
  #   and file size on the opened descriptor, skipping full-file SHA-256
  #   re-hashing when unchanged and falling back to SHA-256 comparison if the
  #   stat metadata changed.
  # - `Verify::Hash`: always re-hashes the entire file on every `#open`.
  # - `Verify::None`: skips open-time verification.
  class FileSource < Source
    enum Verify
      None
      Stat
      Hash
    end

    getter path : String
    getter revision : String
    getter verify : Verify
    @stamp : {Int64, Int32, Int64}

    def initialize(path : String, *, @verify : Verify = Verify::Stat, revision : String? = nil)
      @path = File.expand_path(path)
      if revision
        info = File.info(@path)
        @stamp = FileSource.stamp(info)
        @revision = revision
      else
        @revision, @stamp = File.open(@path, "rb") do |io|
          info = io.info
          {checksum(io), FileSource.stamp(info)}
        end
      end
    end

    def open : IO
      io = File.open(path, "rb")
      begin
        case @verify
        in .none?
          io
        in .stat?
          current = FileSource.stamp(io.info)
          unless current == @stamp
            raise ChangedSource.new("Content changed: #{path}") unless checksum(io) == revision
            @stamp = current
            io.rewind
          end
          io
        in .hash?
          raise ChangedSource.new("Content changed: #{path}") unless checksum(io) == revision
          io.rewind
          io
        end
      rescue error
        io.close
        raise error
      end
    end

    protected def self.stamp(info : File::Info) : {Int64, Int32, Int64}
      modified = info.modification_time
      {modified.to_unix, modified.nanosecond, info.size}
    end

    private def checksum(io : IO) : String
      Content.sha256(io)
    end
  end

  # A read-only byte range inside a `FileSource` (for example, an embedded
  # image buffer view inside a `.glb` archive). Retains only the file metadata
  # and range bounds instead of copying multi-megabyte payloads into RAM.
  class FileSliceSource < Source
    getter file : FileSource
    getter offset : Int64
    getter length : Int64

    def initialize(@file : FileSource, @offset : Int64, @length : Int64)
      raise ArgumentError.new("Invalid file slice range") if @offset < 0 || @length < 0
    end

    def path : String
      @file.path
    end

    def open : IO
      io = @file.open
      begin
        io.seek(@offset, IO::Seek::Set)
        Reader.new(io, @offset, @length)
      rescue error
        io.close
        raise error
      end
    end

    private class Reader < IO
      @position = 0_i64
      @closed = false

      def initialize(@io : IO, @base : Int64, @length : Int64)
      end

      def read(slice : Bytes) : Int32
        check
        remaining = @length - @position
        return 0 if remaining <= 0
        limit = slice.size.to_i64 < remaining ? slice.size : remaining.to_i32
        count = @io.read(slice[0, limit])
        @position += count
        count
      end

      def write(slice : Bytes) : Nil
        raise IO::Error.new("Content reader is read-only")
      end

      def pos : Int64
        check
        @position
      end

      def seek(offset, whence : IO::Seek = IO::Seek::Set)
        check
        base = case whence
               when .set?     then 0_i64
               when .current? then @position
               when .end?     then @length
               else                raise IO::Error.new("Invalid seek origin")
               end
        position = base + offset
        raise IO::Error.new("Seek outside content") unless 0 <= position <= @length
        @io.seek(@base + position, IO::Seek::Set)
        @position = position
        self
      end

      def rewind
        seek(0)
      end

      def close
        return if @closed
        @closed = true
        @io.close
      end

      def closed? : Bool
        @closed
      end

      private def check
        raise IO::Error.new("Content reader is closed") if @closed
      end
    end
  end
end

require "./garnet-content/lz4"
require "./garnet-content/pak"
require "./garnet-content/vfs"
require "./garnet-content/manifest"
require "./garnet-content/loader"
require "./garnet-content/resident_set"
require "./garnet-content/importer"
require "./garnet-content/asset_database"
require "./garnet-content/native_watcher"
require "./garnet-content/watcher"
