module Garnet::Content
  # Pure-Crystal LZ4 block codec (standard LZ4 block format, zero native dependencies).
  #
  # Used by `Pak` archives so compressed archives work identically on desktop,
  # mobile (iOS, Android), and WebAssembly without external C libraries.
  module LZ4
    private MIN_MATCH     =  4
    private HASH_LOG      = 14
    private HASH_SIZE     = 1 << HASH_LOG
    private MAX_DISTANCE  =            65_535
    private MFLIMIT       =                12
    private LAST_LITERALS =                 5
    private HASH_PRIME    = 2_654_435_761_u32

    # Compresses *input* into a raw LZ4 block.
    def self.compress(input : Bytes) : Bytes
      size = input.size
      return Bytes.empty if size == 0

      # Worst-case expansion is size + size/255 + 16.
      output = IO::Memory.new(size + (size // 255) + 16)
      if size < MFLIMIT + 1
        write_literals(output, input, 0, size)
        return output.to_slice.dup
      end

      table = Slice(Int32).new(HASH_SIZE, -1)
      src = input.to_unsafe
      limit = size - MFLIMIT
      match_limit = size - LAST_LITERALS

      anchor = 0
      # Seed first position in hash table and start scanning at pos = 1.
      table[hash4(src, 0)] = 0
      pos = 1

      while pos <= limit
        pos, match_pos = find_match(src, table, pos, limit)
        break if match_pos < 0

        # Extend match backwards while within anchor and distance limits.
        while pos > anchor && match_pos > 0 && src[pos - 1] == src[match_pos - 1]
          pos -= 1
          match_pos -= 1
        end

        # Extend match forwards up to match_limit.
        offset = pos - match_pos
        match_end = extend_match(src, match_pos + MIN_MATCH, pos + MIN_MATCH, match_limit)
        write_sequence(output, input, anchor, pos - anchor, offset, match_end - pos - MIN_MATCH)

        pos = match_end
        anchor = pos
        break if pos > limit
        table[hash4(src, pos - 2)] = pos - 2
      end

      # Emit trailing literals (at least LAST_LITERALS bytes).
      write_literals(output, input, anchor, size - anchor)
      output.to_slice.dup
    end

    # Decompresses an LZ4 block into a newly allocated buffer of *uncompressed_size* bytes.
    # Raises `Content::Error` if the block is malformed or does not produce exactly
    # *uncompressed_size* bytes.
    def self.decompress(input : Bytes, uncompressed_size : Int32) : Bytes
      return Bytes.empty if empty_decompress?(input, uncompressed_size)

      output = Bytes.new(uncompressed_size)
      src = input.to_unsafe
      dst = output.to_unsafe
      src_pos = 0
      src_size = input.size
      dst_pos = 0

      while src_pos < src_size
        src_pos, dst_pos, done = decode_sequence(src, src_pos, src_size, dst, dst_pos, uncompressed_size)
        break if done
      end

      unless dst_pos == uncompressed_size
        raise Error.new("LZ4 decompressed size mismatch: expected #{uncompressed_size}, got #{dst_pos}")
      end

      output
    end

    private def self.empty_decompress?(input : Bytes, uncompressed_size : Int32) : Bool
      raise Error.new("Invalid LZ4 uncompressed size: #{uncompressed_size}") if uncompressed_size < 0
      if uncompressed_size == 0
        raise Error.new("Unexpected trailing bytes in empty LZ4 block") unless input.empty?
        return true
      end
      raise Error.new("Empty LZ4 block for non-empty output") if input.empty?
      false
    end

    private def self.decode_sequence(src : Pointer(UInt8), src_pos : Int32, src_size : Int32,
                                     dst : Pointer(UInt8), dst_pos : Int32, uncompressed_size : Int32) : {Int32, Int32, Bool}
      token = src[src_pos]
      src_pos += 1

      lit_len, src_pos = read_ext_length(src, src_pos, src_size, (token >> 4).to_i32, uncompressed_size - dst_pos, "literal")
      raise Error.new("Truncated LZ4 literals") if lit_len > src_size - src_pos
      raise Error.new("LZ4 literal output overflow") if lit_len > uncompressed_size - dst_pos
      if lit_len > 0
        (dst + dst_pos).copy_from(src + src_pos, lit_len)
        src_pos += lit_len
        dst_pos += lit_len
      end

      return {src_pos, dst_pos, true} if src_pos == src_size

      offset, src_pos = read_match_offset(src, src_pos, src_size, dst_pos)
      match_extra, src_pos = read_ext_length(src, src_pos, src_size, (token & 0x0F).to_i32, uncompressed_size - dst_pos - MIN_MATCH, "match")
      match_len = match_extra + MIN_MATCH
      raise Error.new("LZ4 match output overflow") if match_len > uncompressed_size - dst_pos

      copy_match(dst, dst_pos, offset, match_len)
      {src_pos, dst_pos + match_len, false}
    end

    private def self.read_match_offset(src : Pointer(UInt8), src_pos : Int32, src_size : Int32, dst_pos : Int32) : {Int32, Int32}
      raise Error.new("Truncated LZ4 match offset") if src_size - src_pos < 2
      offset = src[src_pos].to_i32 | (src[src_pos + 1].to_i32 << 8)
      raise Error.new("Invalid LZ4 match offset: #{offset}") if offset == 0 || offset > dst_pos
      {offset, src_pos + 2}
    end

    private def self.find_match(src : Pointer(UInt8), table : Slice(Int32), pos : Int32, limit : Int32) : {Int32, Int32}
      step = 1
      search_match_nb = 1 << 6
      while pos <= limit
        h = hash4(src, pos)
        candidate = table[h]
        table[h] = pos
        if candidate >= 0 && (pos - candidate) <= MAX_DISTANCE && match4?(src, candidate, pos)
          return {pos, candidate}
        end
        pos += step
        step = search_match_nb >> 6
        search_match_nb += 1
      end
      {pos, -1}
    end

    private def self.extend_match(src : Pointer(UInt8), ref_pos : Int32, match_pos : Int32, match_limit : Int32) : Int32
      while match_pos < match_limit && src[match_pos] == src[ref_pos]
        match_pos += 1
        ref_pos += 1
      end
      match_pos
    end

    private def self.read_ext_length(src : Pointer(UInt8), src_pos : Int32, src_size : Int32,
                                     base : Int32, remaining : Int32, label : String) : {Int32, Int32}
      length = base
      return {length, src_pos} unless base == 15
      loop do
        raise Error.new("Truncated LZ4 #{label} length") if src_pos >= src_size
        extra = src[src_pos]
        src_pos += 1
        length += extra.to_i32
        raise Error.new("LZ4 #{label} length overflow") if length > remaining
        break if extra < 255
      end
      {length, src_pos}
    end

    private def self.copy_match(dst : Pointer(UInt8), dst_pos : Int32, offset : Int32, match_len : Int32) : Nil
      ref_pos = dst_pos - offset
      if offset >= match_len
        (dst + dst_pos).copy_from(dst + ref_pos, match_len)
      else
        match_len.times do |index|
          dst[dst_pos + index] = dst[ref_pos + index]
        end
      end
    end

    private def self.hash4(ptr : Pointer(UInt8), index : Int32) : Int32
      v = ptr[index].to_u32 |
          (ptr[index + 1].to_u32 << 8) |
          (ptr[index + 2].to_u32 << 16) |
          (ptr[index + 3].to_u32 << 24)
      ((v &* HASH_PRIME) >> (32 - HASH_LOG)).to_i32
    end

    private def self.match4?(ptr : Pointer(UInt8), a : Int32, b : Int32) : Bool
      ptr[a] == ptr[b] &&
        ptr[a + 1] == ptr[b + 1] &&
        ptr[a + 2] == ptr[b + 2] &&
        ptr[a + 3] == ptr[b + 3]
    end

    private def self.write_length(io : IO, length : Int32) : Nil
      remaining = length
      while remaining >= 255
        io.write_byte(255_u8)
        remaining -= 255
      end
      io.write_byte(remaining.to_u8)
    end

    private def self.write_literals(io : IO, input : Bytes, start : Int32, length : Int32) : Nil
      lit_token = length < 15 ? length : 15
      io.write_byte((lit_token << 4).to_u8)
      write_length(io, length - 15) if length >= 15
      io.write(input[start, length]) if length > 0
    end

    private def self.write_sequence(io : IO, input : Bytes, lit_start : Int32, lit_len : Int32,
                                    offset : Int32, match_len : Int32) : Nil
      lit_token = lit_len < 15 ? lit_len : 15
      match_token = match_len < 15 ? match_len : 15
      io.write_byte(((lit_token << 4) | match_token).to_u8)
      write_length(io, lit_len - 15) if lit_len >= 15
      io.write(input[lit_start, lit_len]) if lit_len > 0
      io.write_byte((offset & 0xFF).to_u8)
      io.write_byte(((offset >> 8) & 0xFF).to_u8)
      write_length(io, match_len - 15) if match_len >= 15
    end
  end
end
