module Garnet::Content
  # OS-native non-blocking directory tree change detector used by `Watcher`.
  #
  # Backends:
  # - macOS: CoreServices `FSEvents` (zero per-file FDs, recursive subtree watch)
  # - Linux: `inotify` (non-blocking watch descriptors on directories)
  # - Windows: `FindFirstChangeNotificationW` (recursive subtree watch handle)
  # - Other / mobile / wasm32: graceful fallback reporting `active? == false`
  class NativeWatch
    {% if flag?(:darwin) && !flag?(:ios) %}
      @[Link(framework: "CoreServices")]
      lib LibFSEvents
        K_CF_STRING_ENCODING_UTF8         =         0x08000100_u32
        K_FS_EVENT_STREAM_EVENT_SINCE_NOW = 0xFFFFFFFFFFFFFFFF_u64
        K_FS_EVENT_STREAM_NO_DEFER        =         0x00000002_u32
        K_FS_EVENT_STREAM_FILE_EVENTS     =         0x00000010_u32

        alias CFAllocatorRef = Void*
        alias CFArrayRef = Void*
        alias CFStringRef = Void*
        alias CFTypeRef = Void*
        alias FSEventStreamRef = Void*
        alias DispatchQueueT = Void*

        struct FSEventStreamContext
          version : LibC::Long
          info : Void*
          retain : Void*
          release : Void*
          copy_description : Void*
        end

        alias FSEventStreamCallback = (FSEventStreamRef, Void*, LibC::SizeT, Void*, UInt32*, UInt64*) -> Void

        fun cf_string_create = CFStringCreateWithCString(alloc : CFAllocatorRef, c_str : LibC::Char*, encoding : UInt32) : CFStringRef
        fun cf_array_create = CFArrayCreate(alloc : CFAllocatorRef, values : Void**, num_values : LibC::Long, callbacks : Void*) : CFArrayRef
        fun cf_release = CFRelease(cf : CFTypeRef) : Void

        fun dispatch_queue_create(label : LibC::Char*, attr : Void*) : DispatchQueueT
        fun dispatch_release(obj : DispatchQueueT) : Void

        fun fs_event_stream_create = FSEventStreamCreate(
          allocator : CFAllocatorRef,
          callback : FSEventStreamCallback,
          context : FSEventStreamContext*,
          paths_to_watch : CFArrayRef,
          since_when : UInt64,
          latency : Float64,
          flags : UInt32,
        ) : FSEventStreamRef

        fun fs_event_stream_set_dispatch_queue = FSEventStreamSetDispatchQueue(stream : FSEventStreamRef, q : DispatchQueueT) : Void
        fun fs_event_stream_start = FSEventStreamStart(stream : FSEventStreamRef) : UInt8
        fun fs_event_stream_stop = FSEventStreamStop(stream : FSEventStreamRef) : Void
        fun fs_event_stream_invalidate = FSEventStreamInvalidate(stream : FSEventStreamRef) : Void
        fun fs_event_stream_release = FSEventStreamRelease(stream : FSEventStreamRef) : Void
      end
    {% elsif flag?(:linux) && !flag?(:android) %}
      lib LibInotify
        IN_MODIFY      = 0x00000002_u32
        IN_ATTRIB      = 0x00000004_u32
        IN_CLOSE_WRITE = 0x00000008_u32
        IN_MOVED_FROM  = 0x00000040_u32
        IN_MOVED_TO    = 0x00000080_u32
        IN_CREATE      = 0x00000100_u32
        IN_DELETE      = 0x00000200_u32
        IN_DELETE_SELF = 0x00000400_u32
        IN_MOVE_SELF   = 0x00000800_u32
        WATCH_MASK     = IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO |
                         IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF

        fun inotify_init : LibC::Int
        fun inotify_add_watch(fd : LibC::Int, pathname : LibC::Char*, mask : UInt32) : LibC::Int
        fun inotify_rm_watch(fd : LibC::Int, wd : LibC::Int) : LibC::Int
      end
    {% elsif flag?(:win32) %}
      lib LibWin32Watch
        FILE_NOTIFY_CHANGE_FILE_NAME  = 0x00000001_u32
        FILE_NOTIFY_CHANGE_DIR_NAME   = 0x00000002_u32
        FILE_NOTIFY_CHANGE_SIZE       = 0x00000008_u32
        FILE_NOTIFY_CHANGE_LAST_WRITE = 0x00000010_u32
        WATCH_FILTER                  = FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME |
                                        FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE
        WAIT_OBJECT_0 = 0x00000000_u32

        fun find_first_change_notification = FindFirstChangeNotificationW(
          path : LibC::LPWSTR,
          watch_subtree : LibC::BOOL,
          notify_filter : LibC::DWORD,
        ) : LibC::HANDLE

        fun find_next_change_notification = FindNextChangeNotification(handle : LibC::HANDLE) : LibC::BOOL
        fun find_close_change_notification = FindCloseChangeNotification(handle : LibC::HANDLE) : LibC::BOOL
        fun wait_for_single_object = WaitForSingleObject(handle : LibC::HANDLE, milliseconds : LibC::DWORD) : LibC::DWORD
      end
    {% end %}

    # Opens a native watcher for *root*, or returns `nil` if the OS has no
    # native backend or watch setup failed.
    def self.open(root : Path | String) : self?
      resolved = File.realpath(root.to_s)
      return nil unless Dir.exists?(resolved)
      watch = new(resolved)
      watch.active? ? watch : nil
    rescue
      nil
    end

    getter root : String
    @closed = false

    {% if flag?(:darwin) && !flag?(:ios) %}
      @stream : LibFSEvents::FSEventStreamRef = Pointer(Void).null
      @queue : LibFSEvents::DispatchQueueT = Pointer(Void).null
      @dirty : Pointer(Atomic(Int32)) = Pointer(Atomic(Int32)).null
      @active = false

      def initialize(@root : String)
        dirty = LibC.malloc(LibC::SizeT.new(sizeof(Atomic(Int32)))).as(Pointer(Atomic(Int32)))
        return if dirty.null?
        dirty.value = Atomic(Int32).new(0)

        cf_path = LibFSEvents.cf_string_create(Pointer(Void).null, @root.to_unsafe, LibFSEvents::K_CF_STRING_ENCODING_UTF8)
        if cf_path.null?
          LibC.free(dirty.as(Void*))
          return
        end

        values = StaticArray(Void*, 1).new(cf_path)
        cf_paths = LibFSEvents.cf_array_create(Pointer(Void).null, values.to_unsafe, LibC::Long.new(1), Pointer(Void).null)
        if cf_paths.null?
          LibFSEvents.cf_release(cf_path)
          LibC.free(dirty.as(Void*))
          return
        end

        context = LibFSEvents::FSEventStreamContext.new(
          version: LibC::Long.new(0),
          info: dirty.as(Void*),
          retain: Pointer(Void).null,
          release: Pointer(Void).null,
          copy_description: Pointer(Void).null
        )

        callback = LibFSEvents::FSEventStreamCallback.new do |_stream, info, _num_events, _event_paths, _event_flags, _event_ids|
          unless info.null?
            info.as(Pointer(Atomic(Int32))).value.set(1, :release)
          end
        end

        flags = LibFSEvents::K_FS_EVENT_STREAM_NO_DEFER | LibFSEvents::K_FS_EVENT_STREAM_FILE_EVENTS
        stream = LibFSEvents.fs_event_stream_create(
          Pointer(Void).null,
          callback,
          pointerof(context),
          cf_paths,
          LibFSEvents::K_FS_EVENT_STREAM_EVENT_SINCE_NOW,
          0.0,
          flags
        )
        LibFSEvents.cf_release(cf_paths)
        LibFSEvents.cf_release(cf_path)
        if stream.null?
          LibC.free(dirty.as(Void*))
          return
        end

        queue = LibFSEvents.dispatch_queue_create("dev.garnet.content.watcher", Pointer(Void).null)
        if queue.null?
          LibFSEvents.fs_event_stream_release(stream)
          LibC.free(dirty.as(Void*))
          return
        end

        LibFSEvents.fs_event_stream_set_dispatch_queue(stream, queue)
        if LibFSEvents.fs_event_stream_start(stream) == 0_u8
          LibFSEvents.fs_event_stream_invalidate(stream)
          LibFSEvents.fs_event_stream_release(stream)
          LibFSEvents.dispatch_release(queue)
          LibC.free(dirty.as(Void*))
          return
        end

        @dirty = dirty
        @stream = stream
        @queue = queue
        @active = true
      end

      def backend : String
        "fsevents"
      end

      def active? : Bool
        @active && !@closed
      end

      def changed? : Bool
        return true unless active?
        @dirty.value.swap(0, :acquire_release) != 0
      end

      def refresh : Nil
        # FSEvents watches the entire subtree recursively; no per-directory re-registration needed.
      end

      def close : Nil
        return if @closed
        @closed = true
        if @active
          @active = false
          LibFSEvents.fs_event_stream_stop(@stream)
          LibFSEvents.fs_event_stream_invalidate(@stream)
          LibFSEvents.fs_event_stream_release(@stream)
          LibFSEvents.dispatch_release(@queue)
          LibC.free(@dirty.as(Void*))
          @stream = Pointer(Void).null
          @queue = Pointer(Void).null
          @dirty = Pointer(Atomic(Int32)).null
        end
      end
    {% elsif flag?(:linux) && !flag?(:android) %}
      @fd : LibC::Int = -1
      @watched = Set(String).new
      @active = false

      def initialize(@root : String)
        fd = LibInotify.inotify_init
        return if fd < 0
        if LibC.fcntl(fd, LibC::F_SETFL, LibC::O_NONBLOCK) < 0 ||
           LibC.fcntl(fd, LibC::F_SETFD, LibC::FD_CLOEXEC) < 0
          LibC.close(fd)
          return
        end
        @fd = fd
        @active = true
        refresh
        unless @watched.includes?(@root)
          close
        end
      end

      def backend : String
        "inotify"
      end

      def active? : Bool
        @active && !@closed && @fd >= 0
      end

      def changed? : Bool
        return true unless active?
        buf = uninitialized UInt8[4096]
        saw_event = false
        loop do
          bytes = LibC.read(@fd, buf.to_unsafe.as(Void*), LibC::SizeT.new(buf.size))
          if bytes > 0
            saw_event = true
          else
            break
          end
        end
        refresh if saw_event
        saw_event
      end

      def refresh : Nil
        return unless active?
        pending = [@root]
        until pending.empty?
          dir = pending.pop
          if !@watched.includes?(dir)
            wd = LibInotify.inotify_add_watch(@fd, dir.to_unsafe, LibInotify::WATCH_MASK)
            @watched << dir if wd >= 0
          end
          begin
            Dir.each_child(dir) do |name|
              next if name.starts_with?('.')
              child = File.join(dir, name)
              info = File.info?(child, follow_symlinks: false)
              pending << child if info && info.directory?
            end
          rescue File::Error
          end
        end
      end

      def close : Nil
        return if @closed
        @closed = true
        @active = false
        if @fd >= 0
          LibC.close(@fd)
          @fd = -1
        end
        @watched.clear
      end
    {% elsif flag?(:win32) %}
      @handle : LibC::HANDLE = LibC::INVALID_HANDLE_VALUE
      @active = false

      def initialize(@root : String)
        utf16 = @root.to_utf16
        wide = Slice(UInt16).new(utf16.size + 1, 0_u16)
        wide[0, utf16.size].copy_from(utf16)
        handle = LibWin32Watch.find_first_change_notification(wide.to_unsafe, 1, LibWin32Watch::WATCH_FILTER)
        return if handle == LibC::INVALID_HANDLE_VALUE || handle.null?
        @handle = handle
        @active = true
      end

      def backend : String
        "win32"
      end

      def active? : Bool
        @active && !@closed
      end

      def changed? : Bool
        return true unless active?
        saw_event = false
        while LibWin32Watch.wait_for_single_object(@handle, 0_u32) == LibWin32Watch::WAIT_OBJECT_0
          saw_event = true
          if LibWin32Watch.find_next_change_notification(@handle) == 0
            @active = false
            break
          end
        end
        saw_event
      end

      def refresh : Nil
        # Subtree watch covers newly created subdirectories automatically.
      end

      def close : Nil
        return if @closed
        @closed = true
        if @active
          @active = false
          LibWin32Watch.find_close_change_notification(@handle)
          @handle = LibC::INVALID_HANDLE_VALUE
        end
      end
    {% else %}
      def initialize(@root : String)
      end

      def backend : String
        "poll"
      end

      def active? : Bool
        false
      end

      def changed? : Bool
        true
      end

      def refresh : Nil
      end

      def close : Nil
        @closed = true
      end
    {% end %}

    def finalize
      close
    end

    def closed? : Bool
      @closed
    end
  end
end
